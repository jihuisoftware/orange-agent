//! A private device task is a reservation made by this machine's owner.
//! Public-worker eligibility and cloud-start credentials never enter this API.
#[cfg(test)]
use super::wire::MODEL;
use super::{
    Config,
    pool_wire::{Availability, VideoMemory},
};
use crate::account_gpu::{self, account_lease};
use crate::broker::{
    AcquireRequest, AcquireResult, ApprovedProfile, Broker, BrokerConfig, BrokerError, Grant,
    Holder, ProbeChallenge, ProbeFuture, ProbeObservation, ResourceProbe, Supervisor, VerifiedPeer,
};
use crate::gpu_inventory::{self, InventoryStatus};
use orange_model_runtime::supervisor::ProcessRecord;
use serde::{Deserialize, Serialize};
use std::{
    fs::File,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    time::Duration,
};
use uuid::Uuid;
type Result<T> = std::result::Result<T, BrokerError>;
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Nvidia {
    pub uuid: String,
    pub min_free_mib: u32,
}

fn read_processes(data: &[u8]) -> Result<Vec<u32>> {
    std::str::from_utf8(data)
        .map_err(|_| BrokerError::EvidenceRequired)?
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(|line| {
            line.trim()
                .parse::<u32>()
                .ok()
                .filter(|p| *p > 0)
                .ok_or(BrokerError::EvidenceRequired)
        })
        .collect()
}
impl Nvidia {
    pub fn validate(&self) -> Result<()> {
        let uuid = self.uuid.strip_prefix("GPU-").ok_or(BrokerError::Invalid)?;
        if !(1024..=1048576).contains(&self.min_free_mib)
            || !Uuid::parse_str(uuid).is_ok_and(|u| !u.is_nil() && u.to_string() == uuid)
        {
            return Err(BrokerError::Invalid);
        }
        Ok(())
    }
    pub(crate) async fn processes(&self) -> Result<Vec<u32>> {
        let exe = gpu_inventory::system_tools()
            .into_iter()
            .find(|p| p.is_file())
            .ok_or(BrokerError::EvidenceRequired)?;
        let rows = gpu_inventory::fixed_query(
            &exe,
            &[
                &format!("--id={}", self.uuid),
                "--query-compute-apps=pid",
                "--format=csv,noheader,nounits",
            ],
            // Cold NVIDIA wake-up can take several seconds, even for an idle GPU.
            // Match the inventory deadline without retrying an inference.
            Duration::from_secs(5),
        )
        .await
        .map_err(|_| BrokerError::EvidenceRequired)?;
        read_processes(&rows)
    }
    pub(crate) async fn memory(&self) -> Result<VideoMemory> {
        self.validate()?;
        let inventory = gpu_inventory::observe().await;
        if inventory.status != InventoryStatus::Observed {
            return Err(BrokerError::EvidenceRequired);
        }
        let board = inventory
            .devices
            .iter()
            .find(|r| r.uuid == self.uuid)
            .ok_or(BrokerError::EvidenceRequired)?;
        let total: u32 = board
            .total_mib
            .as_ref()
            .and_then(|v| v.parse().ok())
            .ok_or(BrokerError::EvidenceRequired)?;
        board
            .free_mib
            .as_ref()
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|n| *n <= total && (1..=1048576).contains(&total))
            .map(|free_mib| VideoMemory {
                total_mib: total,
                free_mib,
                minimum_mib: self.min_free_mib,
            })
            .ok_or(BrokerError::EvidenceRequired)
    }
    pub(super) async fn resident(&self, pid: Option<u32>, baseline: u32) -> Result<()> {
        let pid = pid.ok_or(BrokerError::EvidenceRequired)?;
        if self.processes().await? != [pid]
            || self.memory().await?.free_mib.saturating_add(128) >= baseline
        {
            return Err(BrokerError::EvidenceRequired);
        }
        Ok(())
    }
    // A clean broker may come online and report MemoryLow. A previous
    // grant or live baseline still requires full release evidence.
    fn recovered(&self, available: u32, baseline: Option<u32>, prior: bool) -> bool {
        (!prior && baseline.is_none())
            || (available >= self.min_free_mib
                && baseline.is_none_or(|old| available.saturating_add(64) >= old))
    }
    async fn idle(&self, baseline: Option<u32>, prior: bool) -> Result<u32> {
        let available = self.memory().await?.free_mib;
        if !self.recovered(available, baseline, prior) || !self.processes().await?.is_empty() {
            return Err(BrokerError::Occupied);
        }
        Ok(available)
    }
}
/// Owned exclusively from the final hardware check until broker release.
/// A capacity observation never holds this permit while waiting for approval.
pub(super) struct Permit {
    board: Option<String>,
    lease: Option<File>,
    sample: Option<VideoMemory>,
}

impl Permit {
    pub(super) async fn acquire(gpu: Option<&Nvidia>) -> super::Result<Self> {
        Self::for_plan(gpu).await.map_err(|_| super::Error::Busy)
    }
    pub(super) async fn for_plan(
        gpu: Option<&Nvidia>,
    ) -> std::result::Result<Self, super::run_wire::WaitReason> {
        Self::attempt(gpu, true)
            .await?
            .ok_or(super::run_wire::WaitReason::GpuBusy)
    }

    /// Only contention on the account lease may wait. Never queue after a
    /// failed probe, a recovery marker, or an unmanaged GPU process.
    pub(super) async fn attempt(
        gpu: Option<&Nvidia>,
        signal_owner: bool,
    ) -> std::result::Result<Option<Self>, super::run_wire::WaitReason> {
        use super::run_wire::WaitReason;
        let Some(board) = gpu else {
            return Ok(Some(Self {
                board: None,
                lease: None,
                sample: None,
            }));
        };
        let lease = match if signal_owner {
            account_gpu::owner_lease()
        } else {
            account_lease().and_then(account_gpu::available)
        } {
            Ok(file) => file,
            Err(BrokerError::Occupied) => return Ok(None),
            Err(_) => return Err(WaitReason::ProbeUnavailable),
        };
        let sample = Self::check(board).await.map_err(|cause| match cause {
            (Availability::GpuBusy, _) => WaitReason::GpuBusy,
            (Availability::MemoryLow, Some(m)) => WaitReason::MemoryLow {
                free_mib: m.free_mib,
                minimum_mib: m.minimum_mib,
            },
            _ => WaitReason::ProbeUnavailable,
        })?;
        Ok(Some(Self {
            board: Some(board.uuid.clone()),
            lease: Some(lease),
            sample: Some(sample),
        }))
    }

    async fn check(
        board: &Nvidia,
    ) -> std::result::Result<VideoMemory, (Availability, Option<VideoMemory>)> {
        let unavailable = (Availability::ProbeUnavailable, None);
        let (memory, processes) = tokio::join!(board.memory(), board.processes());
        let sample = memory.map_err(|_| unavailable.clone())?;
        if sample.free_mib < sample.minimum_mib {
            return Err((Availability::MemoryLow, Some(sample)));
        }
        if !processes.map_err(|_| unavailable)?.is_empty() {
            return Err((Availability::GpuBusy, Some(sample)));
        }
        Ok(sample)
    }

    pub(super) async fn observe(gpu: Option<&Nvidia>) -> (Availability, Option<VideoMemory>) {
        let Some(board) = gpu else {
            return (Availability::Idle, None);
        };
        // Read-only checks must not retain a lease across driver I/O.
        match Self::check(board).await {
            Ok(sample) => match account_lease().and_then(account_gpu::available) {
                Ok(_) => (Availability::Idle, Some(sample)),
                Err(BrokerError::Occupied) => (Availability::GpuBusy, Some(sample)),
                Err(_) => (Availability::ProbeUnavailable, None),
            },
            Err(reason) => reason,
        }
    }
}

pub(crate) struct Probe {
    pub(crate) model: String,
    pub(crate) root: PathBuf,
    pub(crate) gpu: Option<Nvidia>,
    pub(crate) baseline: Option<u32>,
}
impl Probe {
    fn name(&self) -> &str {
        self.gpu.as_ref().map_or("cpu", |g| g.uuid.as_str())
    }
    pub(crate) fn evidence(&self) -> Result<(File, Option<ProcessRecord>)> {
        let folder = self.root.symlink_metadata()?;
        let uid = rustix::process::geteuid().as_raw();
        if !folder.is_dir() || folder.uid() != uid || folder.mode() & 0o077 != 0 {
            return Err(BrokerError::StoragePolicy);
        }
        let lock = File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(self.root.join("engine.lease"))?;
        let meta = lock.metadata()?;
        if !meta.is_file() || meta.uid() != uid || meta.nlink() != 1 || meta.mode() & 0o077 != 0 {
            return Err(BrokerError::StoragePolicy);
        }
        lock.try_lock().map_err(|err| match err {
            std::fs::TryLockError::WouldBlock => BrokerError::Occupied,
            _ => BrokerError::StoragePolicy,
        })?;
        let record = self.root.join("process.json");
        let saved = match record.symlink_metadata() {
            Ok(m)
                if m.is_file()
                    && m.nlink() == 1
                    && m.uid() == uid
                    && m.len() <= 16384
                    && m.mode() & 0o077 == 0 =>
            {
                let r: ProcessRecord = serde_json::from_slice(&std::fs::read(record)?)
                    .map_err(|_| BrokerError::EvidenceRequired)?;
                if r.phase != "stopped"
                    || r.cpu_only != self.gpu.is_none()
                    || r.model_sha256 != self.model
                {
                    return Err(BrokerError::RecoveryRequired);
                }
                Some(r)
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            _ => return Err(BrokerError::EvidenceRequired),
        };
        Ok((lock, saved))
    }
}
impl ResourceProbe for Probe {
    fn inspect<'a>(&'a self, c: &'a ProbeChallenge) -> ProbeFuture<'a> {
        Box::pin(async move {
            if c.device_id != self.name() {
                return Err(BrokerError::Invalid);
            }
            let (lock, saved) = self.evidence()?;
            let available = match &self.gpu {
                Some(board) => Some(board.idle(self.baseline, c.prior_grant.is_some()).await?),
                None => None,
            };
            let prior = c.prior_grant.as_ref().map(|g| g.grant_id.clone());
            let proof = orange_protocol::request_digest(
                "owned-node-local-probe-v1",
                &(
                    &c.nonce,
                    &prior,
                    c.broker_epoch,
                    c.slot_generation,
                    self.name(),
                    lock.metadata()?.ino(),
                    saved,
                    available,
                ),
            )
            .map_err(|_| BrokerError::Invalid)?;
            Ok(ProbeObservation {
                device_id: c.device_id.clone(),
                challenge_nonce: c.nonce.clone(),
                prior_grant_id: prior,
                all_managed_tasks_joined: true,
                all_managed_processes_exited: true,
                device_probe_available: true,
                device_healthy: true,
                evidence_digest: proof,
            })
        })
    }
}

pub(super) struct Slot {
    broker: Broker,
    supervisor: Supervisor,
    probe: Probe,
    gpu_lease: Option<File>,
    fence_scope: Option<String>,
}
impl Slot {
    pub async fn open(root: &Path, engine: &Path, cfg: &Config) -> Result<Self> {
        let uid = rustix::process::geteuid().as_raw();
        let owner = format!("unix-uid-{uid}");
        let peer = VerifiedPeer::from_verified_os_identity(
            owner.clone(),
            format!("self-{uid}-{}-{}", std::process::id(), Uuid::new_v4()),
            Uuid::new_v4().to_string(),
            Uuid::new_v4().simple().to_string(),
        )?;
        let mut probe = Probe {
            root: engine.to_owned(),
            gpu: cfg.nvidia.clone(),
            model: cfg.model_id.digest().into(),
            baseline: None,
        };
        if let Some(board) = &cfg.nvidia {
            board.validate()?;
        }
        let profile = cfg.profile();
        let execution_digest = orange_protocol::request_digest(
            "personal-inference-profile-v1",
            &(
                &profile.executable_sha256,
                profile.model_sha256.as_str(),
                profile.context_tokens,
                profile.model_version,
                &cfg.nvidia,
                if cfg.nvidia.is_some() { 99 } else { 0 },
                2,
            ),
        )
        .map_err(|_| BrokerError::Invalid)?;
        let fence_scope = if let Some(board) = &cfg.nvidia {
            let m = engine.symlink_metadata()?;
            Some(
                orange_protocol::request_digest(
                    "personal-engine-scope-v1",
                    &(&board.uuid, m.dev(), m.ino(), &execution_digest),
                )
                .map_err(|_| BrokerError::Invalid)?,
            )
        } else {
            None
        };
        let mut broker = Broker::open(
            &root.join("broker.sqlite"),
            BrokerConfig {
                owner_identity: owner,
                devices: vec![probe.name().into()],
                approved_profiles: vec![ApprovedProfile {
                    id: "owned-text-v1".into(),
                    model_sha256: profile.model_sha256.clone(),
                    execution_digest,
                }],
            },
        )?;
        // A different model directory may open first at login. It cannot
        // clear the marker or obtain a work permit for another engine.
        let recovery = if let Some(scope) = fence_scope.as_deref() {
            let file = account_lease()?;
            let pending = account_gpu::read(&file)?;
            let pending = pending.filter(|m| m.scope == scope);
            if let Some(marker) = &pending {
                let slot = broker.slot(probe.name())?;
                if slot.grant.is_some_and(|g| g.grant_id != marker.grant) {
                    return Err(BrokerError::RecoveryRequired);
                }
                probe.baseline = Some(marker.free_mib);
            }
            Some((file, pending))
        } else {
            None
        };
        broker.reconcile(probe.name(), &probe).await?;
        if let Some((file, Some(marker))) = recovery {
            account_gpu::confirmed(&file, &marker.scope, &marker.grant)?;
            probe.baseline = None;
        }
        broker.set_remote_allowed(false)?;
        let supervisor = broker.register_supervisor(peer)?;
        Ok(Self {
            broker,
            supervisor,
            probe,
            gpu_lease: None,
            fence_scope,
        })
    }
    pub fn reserve(&mut self, id: &str, permit: Permit) -> Result<(Grant, Option<u32>)> {
        let Permit {
            board,
            lease: gpu_lease,
            sample,
        } = permit;
        if board.as_deref() != self.probe.gpu.as_ref().map(|g| g.uuid.as_str())
            || self
                .probe
                .gpu
                .as_ref()
                .zip(sample.as_ref())
                .is_some_and(|(g, m)| {
                    m.minimum_mib != g.min_free_mib || m.free_mib < g.min_free_mib
                })
            || self.probe.gpu.is_some() != gpu_lease.is_some()
            || gpu_lease.is_some() != sample.is_some()
        {
            return Err(BrokerError::Invalid);
        }
        self.probe.evidence()?;
        self.probe.baseline = sample.map(|m| m.free_mib);
        let request = AcquireRequest {
            request_id: id.into(),
            device_id: self.probe.name().into(),
            mode: Holder::Local,
            profile_id: "owned-text-v1".into(),
            remote: None,
        };
        let AcquireResult::Reserved { grant } = self.broker.acquire(&self.supervisor, &request)?
        else {
            return Err(BrokerError::Occupied);
        };
        self.gpu_lease = gpu_lease;
        if let Some(file) = &self.gpu_lease {
            account_gpu::begin(
                file,
                self.fence_scope.as_deref().ok_or(BrokerError::Invalid)?,
                &grant.grant_id,
                self.probe.baseline.ok_or(BrokerError::Invalid)?,
            )?;
        }
        self.broker.confirm_start(&self.supervisor, &grant, None)?;
        Ok((grant, self.probe.baseline))
    }
    pub fn renew(&mut self, grant: &Grant) -> Result<()> {
        self.broker.renew(&self.supervisor, grant, None)
    }
    pub async fn release(&mut self, grant: &Grant) -> Result<()> {
        self.broker.begin_drain(&self.supervisor, grant)?;
        self.broker
            .release(&self.supervisor, grant, &self.probe)
            .await?;
        if let Some(file) = &self.gpu_lease {
            account_gpu::confirmed(
                file,
                self.fence_scope.as_deref().ok_or(BrokerError::Invalid)?,
                &grant.grant_id,
            )?;
        }
        self.gpu_lease = None;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn idle_start_can_report_low_memory_but_release_cannot_ignore_a_grant_or_baseline() {
        let gpu = Nvidia {
            uuid: "test".into(),
            min_free_mib: 10500,
        };
        assert!(gpu.recovered(9600, None, false));
        assert!(!gpu.recovered(9600, None, true));
        assert!(!gpu.recovered(9600, Some(9600), false));
        assert!(!gpu.recovered(13000, Some(15000), true));
        assert!(gpu.recovered(14950, Some(15000), true));
    }

    #[test]
    fn account_gpu_lease_refuses_overlap_and_link_substitution() {
        use crate::account_gpu::gpu_lease;
        use std::os::unix::fs::{PermissionsExt, symlink};
        let dir = tempfile::tempdir().expect("private");
        let root = dir.path();
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).expect("mode");
        let first = gpu_lease(root).expect("first");
        assert!(gpu_lease(root).is_err());
        drop(first);
        drop(gpu_lease(root).expect("released"));
        let path = root.join("orange-question.lock");
        std::fs::rename(&path, root.join("target")).expect("move");
        symlink(root.join("target"), path).expect("substitute");
        assert!(gpu_lease(root).is_err());
    }
    #[test]
    fn no_unverified_gpu_or_cross_device_identity() {
        let mut gpu = Nvidia {
            uuid: "GPU-11111111-1111-4111-8111-111111111111".into(),
            min_free_mib: 2048,
        };
        assert!(gpu.validate().is_ok());
        gpu.uuid
            .push_str(",GPU-11111111-1111-4111-8111-111111111111");
        assert!(gpu.validate().is_err());
        assert_eq!(read_processes(b"123\n456\n").expect("pids"), vec![123, 456]);
        for bad in [b"N/A".as_slice(), b"0", b"unknown", b"12,123"] {
            assert!(read_processes(bad).is_err())
        }
    }
    #[tokio::test]
    async fn a_live_engine_lease_or_ambiguous_exit_prevents_reuse() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().expect("test");
        let root = tmp.path().canonicalize().expect("dir");
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).expect("mode");
        let probe = Probe {
            root: root.clone(),
            gpu: None,
            model: MODEL.into(),
            baseline: None,
        };
        let (held, _) = probe.evidence().expect("empty");
        assert!(probe.evidence().is_err());
        drop(held);
        let record = ProcessRecord {
            instance_id: "private-node".into(),
            model_version: "local".into(),
            model_sha256: MODEL.into(),
            executable_sha256: "0".repeat(64),
            phase: "draining".into(),
            pid: Some(123),
            exit_code: None,
            cpu_only: true,
        };
        let file = root.join("process.json");
        std::fs::write(&file, serde_json::to_vec(&record).expect("receipt")).expect("record");
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).expect("mode");
        assert!(probe.evidence().is_err());
    }
}
