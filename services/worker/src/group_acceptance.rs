//! Operator qualification of the reservation API in a fresh private journal. No executor is constructed.
use crate::gpu_topology::requirements::Requirements;
#[cfg(target_os = "linux")]
use crate::{
    broker::{
        ApprovedGpuGroup, ApprovedProfile, Broker, BrokerConfig, BrokerError, GroupAcquire,
        ProbeChallenge, ProbeFuture, ProbeObservation, ResourceProbe, VerifiedPeer,
    },
    gpu_inventory,
};
use std::path::Path;
#[cfg(target_os = "linux")]
use std::{collections::BTreeSet, time::Duration};
#[cfg(target_os = "linux")]
struct ReservationProbe<'a> {
    tool: &'a Path,
    members: BTreeSet<String>,
}
#[cfg(any(target_os = "linux", test))]
fn healthy(bytes: &[u8], device: &str) -> bool {
    let Ok(text) = std::str::from_utf8(bytes) else {
        return false;
    };
    let mut lines = text.lines();
    let Some(line) = lines.next() else {
        return false;
    };
    if lines.next().is_some() {
        return false;
    }
    let fields: Vec<_> = line.split(',').map(str::trim).collect();
    // Unknown MIG or recovery status cannot establish that this physical card is reusable.
    fields == [device, "None", "Disabled"]
}
#[cfg(target_os = "linux")]
impl ResourceProbe for ReservationProbe<'_> {
    fn inspect<'a>(&'a self, c: &'a ProbeChallenge) -> ProbeFuture<'a> {
        Box::pin(async move {
            if !self.members.contains(&c.device_id) {
                return Err(BrokerError::EvidenceRequired);
            }
            let id = format!("--id={}", c.device_id);
            let health = [
                id.as_str(),
                "--query-gpu=uuid,gpu_recovery_action,mig.mode.current",
                "--format=csv,noheader,nounits",
            ];
            let before = gpu_inventory::fixed_query(self.tool, &health, Duration::from_secs(1))
                .await
                .map_err(|_| BrokerError::EvidenceRequired)?;
            if !healthy(&before, &c.device_id) {
                return Err(BrokerError::EvidenceRequired);
            }
            let processes = gpu_inventory::fixed_query(
                self.tool,
                &[
                    &id,
                    "--query-compute-apps=pid",
                    "--format=csv,noheader,nounits",
                ],
                Duration::from_secs(1),
            )
            .await
            .map_err(|_| BrokerError::EvidenceRequired)?;
            if !processes.iter().all(u8::is_ascii_whitespace) {
                return Err(BrokerError::EvidenceRequired);
            }
            let after = gpu_inventory::fixed_query(self.tool, &health, Duration::from_secs(1))
                .await
                .map_err(|_| BrokerError::EvidenceRequired)?;
            if before != after || !healthy(&after, &c.device_id) {
                return Err(BrokerError::EvidenceRequired);
            }
            let evidence_digest = orange_protocol::request_digest(
                "worker.local.group.verification-probe.v1",
                &(
                    &c.device_id,
                    c.broker_epoch,
                    c.slot_generation,
                    &c.nonce,
                    &before,
                    &processes,
                    &after,
                ),
            )
            .map_err(|_| BrokerError::Invalid)?;
            // This private acceptance process only reserves. Its schema rejects every member start.
            Ok(ProbeObservation {
                device_id: c.device_id.clone(),
                challenge_nonce: c.nonce.clone(),
                prior_grant_id: c.prior_grant.as_ref().map(|g| g.grant_id.clone()),
                all_managed_tasks_joined: true,
                all_managed_processes_exited: true,
                device_probe_available: true,
                device_healthy: true,
                evidence_digest,
            })
        })
    }
}
/// A caller-supplied path is exclusively a verification evidence directory, never a production broker address.
pub async fn verify(
    directory: &Path,
    request: &Requirements,
) -> Result<(serde_json::Value, bool), Box<dyn std::error::Error>> {
    let initial = request.assess().await?;
    let Some(fit) = initial.local_reservation() else {
        return Ok((
            serde_json::json!({"assessment":initial,"broker_exercised":false,"models_launched":0}),
            false,
        ));
    };
    #[cfg(not(target_os = "linux"))]
    {
        let _ = (directory, fit);
        Ok((
            serde_json::json!({"reason":"unsupported_cleanup_adapter","broker_exercised":false,"models_launched":0}),
            false,
        ))
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
        let dir = directory.canonicalize()?;
        let meta = std::fs::symlink_metadata(directory)?;
        let uid = rustix::process::geteuid().as_raw();
        if dir != directory
            || !meta.is_dir()
            || meta.uid() != uid
            || meta.mode() & 0o077 != 0
            || std::fs::read_dir(&dir)?.next().is_some()
        {
            return Err("expected a new, empty, owner-private absolute evidence directory".into());
        }
        let _guard = std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(dir.join("group-verification-owner"))?;
        let owner = format!("unix-uid-{uid}");
        let devices: Vec<String> = fit.devices.iter().map(|d| d.to_string()).collect();
        let profile = "local-reservation-check";
        let cfg = BrokerConfig {
            owner_identity: owner.clone(),
            devices: devices.clone(),
            approved_profiles: vec![ApprovedProfile {
                id: profile.into(),
                model_sha256: fit.model.into(),
                execution_digest: fit.execution.into(),
            }],
        };
        let mut broker = Broker::open_with_gpu_groups(
            &dir.join("broker.sqlite"),
            cfg,
            vec![ApprovedGpuGroup {
                profile_id: profile.into(),
                requirements_sha256: fit.digest.into(),
            }],
        )?;
        let peer = VerifiedPeer::from_verified_os_identity(
            owner,
            format!("self-{uid}-{}-{}", std::process::id(), uuid::Uuid::new_v4()),
            uuid::Uuid::new_v4().to_string(),
            uuid::Uuid::new_v4().simple().to_string(),
        )?;
        let supervisor = broker.register_supervisor(peer)?;
        let tool = gpu_inventory::system_tools()
            .into_iter()
            .find(|p| p.is_file())
            .ok_or(BrokerError::EvidenceRequired)?;
        let probe = ReservationProbe {
            tool: &tool,
            members: devices.iter().cloned().collect(),
        };
        for d in &devices {
            broker.reconcile(d, &probe).await?;
        }
        let observed = request.assess().await?;
        let key = uuid::Uuid::new_v4().to_string();
        let GroupAcquire::Reserved { reservation } =
            broker.reserve_local_gpu_group(&supervisor, &key, profile, &observed)?
        else {
            return Err("group was not reserved".into());
        };
        let repeated = broker.reserve_local_gpu_group(&supervisor, &key, profile, &observed)?;
        if repeated
            != (GroupAcquire::Reserved {
                reservation: reservation.clone(),
            })
        {
            return Err("group receipt changed".into());
        }
        broker.begin_local_group_drain(&supervisor, &reservation.group_id)?;
        broker
            .reconcile_gpu_group(&reservation.group_id, &probe)
            .await?;
        for d in &devices {
            if broker.slot(d)?.state != "idle" {
                return Err("group reclamation incomplete".into());
            }
        }
        Ok((
            serde_json::json!({"assessment":observed,"broker_exercised":true,"member_count":devices.len(),"request_id":key,"reservation_id":reservation.group_id,
            "same_receipt":true,"all_members_reconciled":true,"models_launched":0}),
            true,
        ))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn missing_recovery_health_and_partitioned_devices_are_not_clean_evidence() {
        let id = "GPU-49000000-0000-4000-8000-000000000001";
        assert!(healthy(format!("{id}, None, Disabled\n").as_bytes(), id));
        for (r, m) in [
            ("Reset", "Disabled"),
            ("None", "Enabled"),
            ("None", "N/A"),
            ("N/A", "Disabled"),
        ] {
            assert!(!healthy(format!("{id}, {r}, {m}").as_bytes(), id));
        }
        assert!(!healthy(
            format!("{id}, None, Disabled\nunrelated").as_bytes(),
            id
        ));
    }
    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn fixed_linux_driver_queries_require_health_on_both_sides_of_an_empty_process_read() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().expect("private fixture");
        let file = root.path().join("nvidia-query-fixture");
        let device = "GPU-49000000-0000-4000-8000-000000000001";
        let script = format!(
            "#!/bin/sh\ncase \"$2\" in\n --query-gpu=uuid,gpu_recovery_action,mig.mode.current) echo '{device}, None, Disabled';;\n --query-compute-apps=pid) if test -f busy; then echo 123; fi;;\n *) exit 1;;\nesac\n"
        );
        std::fs::write(&file, script).expect("fixed driver substitute");
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o700))
            .expect("test-only executable");
        let probe = ReservationProbe {
            tool: &file,
            members: [device.to_owned()].into_iter().collect(),
        };
        let challenge = ProbeChallenge {
            device_id: device.into(),
            broker_epoch: 1,
            slot_generation: 2,
            prior_grant: None,
            nonce: "owned-challenge".into(),
        };
        let clean = probe
            .inspect(&challenge)
            .await
            .expect("empty process table");
        assert!(
            clean.device_healthy
                && clean.device_probe_available
                && clean.challenge_nonce == challenge.nonce
        );
        std::fs::write(root.path().join("busy"), b"one fixture process").expect("occupied device");
        assert!(matches!(
            probe.inspect(&challenge).await,
            Err(BrokerError::EvidenceRequired)
        ));
    }
}
