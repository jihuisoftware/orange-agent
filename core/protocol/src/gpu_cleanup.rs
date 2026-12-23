//! Authenticated adapter reports for single-board Linux text inference.
//! The server checks correspondence and policy, never infers physical
//! recovery from the report alone. The physical broker owns the local fence.
use crate::{
    cleanup::{CleanupGrant, CpuExit},
    execution::acknowledge_digest,
    grpc::worker,
    request_digest, valid_digest, valid_id,
};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct GpuPolicy {
    pub uuid: String,
    pub minimum_free_mib: u32,
    pub maximum_model_mib: u32,
    pub reserve_mib: u32,
}
impl GpuPolicy {
    pub fn valid(&self) -> bool {
        let Some(id) = self.uuid.strip_prefix("GPU-") else {
            return false;
        };
        id.len() == 36
            && id != "00000000-0000-0000-0000-000000000000"
            && id.bytes().enumerate().all(|(n, c)| {
                if matches!(n, 8 | 13 | 18 | 23) {
                    c == b'-'
                } else {
                    c.is_ascii_hexdigit() && !c.is_ascii_uppercase()
                }
            })
            && (1024..=1048576).contains(&self.minimum_free_mib)
            && self.maximum_model_mib >= 256
            && self.reserve_mib >= 128
            && self
                .maximum_model_mib
                .checked_add(self.reserve_mib)
                .is_some_and(|n| n <= self.minimum_free_mib)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct GpuProfile {
    pub policy: GpuPolicy,
    pub executable_sha256: String,
    pub model_sha256: String,
    pub model_bytes: u64,
    pub model_version: String,
    pub context_tokens: u32,
    pub startup_timeout_ms: u64,
}
impl GpuProfile {
    pub fn digest(&self) -> Option<String> {
        if !self.policy.valid()
            || !valid_digest(&self.executable_sha256)
            || !valid_digest(&self.model_sha256)
            || !valid_id(&self.model_version)
            || !(1..=64 * 1024 * 1024 * 1024).contains(&self.model_bytes)
            || !(512..=32768).contains(&self.context_tokens)
            || !(1000..=120000).contains(&self.startup_timeout_ms)
        {
            return None;
        }
        request_digest("personal.linux.nvidia.text.v1", &(self, 99u32, 1u32, 2u32)).ok()
    }
    pub fn capabilities(&self) -> Option<String> {
        request_digest("personal.linux.nvidia.slot.v1", &(self.digest()?, 1u32)).ok()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GpuRecovery {
    pub total_mib: u32,
    pub before_mib: u32,
    pub lowest_free_mib: u32,
    pub after_mib: u32,
    pub resident_pid: u32,
    pub remaining_processes: u32,
}
impl GpuPolicy {
    pub fn permits_residency(&self, pid: u32, total: u32, before: u32, lowest: u32) -> bool {
        self.valid()
            && pid > 0
            && total <= 1048576
            && before <= total
            && before >= self.minimum_free_mib
            && lowest >= self.reserve_mib
            && before
                .checked_sub(lowest)
                .is_some_and(|used| used > 128 && used <= self.maximum_model_mib)
    }
}
impl GpuRecovery {
    pub fn valid(&self, policy: &GpuPolicy) -> bool {
        policy.permits_residency(
            self.resident_pid,
            self.total_mib,
            self.before_mib,
            self.lowest_free_mib,
        ) && self.remaining_processes == 0
            && self.after_mib <= self.total_mib
            && self.after_mib >= policy.minimum_free_mib
            && self.after_mib.saturating_add(64) >= self.before_mib
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GpuCleanupEvidence {
    pub schema_version: u32,
    pub grant: CleanupGrant,
    pub process: CpuExit,
    pub profile: GpuProfile,
    pub recovery: GpuRecovery,
    pub local_cleanup_digest: String,
}
impl GpuCleanupEvidence {
    pub fn digest(&self) -> Option<String> {
        let g = &self.grant;
        let p = &self.process;
        if self.schema_version != 1
            || g.mode != "remote"
            || g.device_id != self.profile.policy.uuid
            || g.broker_epoch <= 0
            || g.slot_generation <= 0
            || ![
                &g.grant_id,
                &g.supervisor_instance,
                &g.profile_id,
                &p.instance_id,
            ]
            .iter()
            .all(|s| valid_id(s))
            || p.cpu_only
            || p.phase != "stopped"
            || p.pid != Some(self.recovery.resident_pid)
            || p.model_sha256 != self.profile.model_sha256
            || p.executable_sha256 != self.profile.executable_sha256
            || p.model_version != self.profile.model_version
            || !self.recovery.valid(&self.profile.policy)
        {
            return None;
        }
        request_digest(
            "worker.gpu.cleanup.v1",
            &(g, p, self.profile.digest()?, &self.recovery, true),
        )
        .ok()
    }
    pub fn parse(bytes: &[u8]) -> Option<Self> {
        if bytes.is_empty() || bytes.len() > 16384 {
            return None;
        }
        let value =
            crate::canonical::parse_tool_arguments(std::str::from_utf8(bytes).ok()?).ok()?;
        let e: Self = serde_json::from_value(value).ok()?;
        (e.digest()? == e.local_cleanup_digest).then_some(e)
    }
    pub fn request(
        &self,
        ack: &worker::Acknowledge,
        a: &worker::Assignment,
        outcome: &str,
    ) -> Option<String> {
        if self.digest()? != self.local_cleanup_digest
            || a.transcription_input.is_some()
            || a.input_artifacts.len() != 1
            || self.profile.digest()? != a.execution_profile_digest
            || a.model_sha256 != self.profile.model_sha256
            || a.model_version_id != self.profile.model_version
            || self.grant.profile_id != a.execution_profile_id
            || !matches!(
                outcome,
                "delivered" | "delivery_unknown" | "failed" | "cancelled" | "authority_lost"
            )
            || ack.result != worker::AckResult::Accepted as i32
            || ack.broker_grant_id != self.grant.grant_id
            || ack.broker_epoch != self.grant.broker_epoch as u64
            || ack.slot_generation != self.grant.slot_generation as u64
        {
            return None;
        }
        request_digest(
            "worker.gpu.cleanup.request.v1",
            &(acknowledge_digest(ack, a)?, self, outcome),
        )
        .ok()
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn one_board_bound_to_model_process_and_baseline() {
        let profile = GpuProfile {
            policy: GpuPolicy {
                uuid: "GPU-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa".into(),
                minimum_free_mib: 10500,
                maximum_model_mib: 9600,
                reserve_mib: 900,
            },
            model_sha256: "1".repeat(64),
            executable_sha256: "2".repeat(64),
            model_bytes: 12345,
            context_tokens: 4096,
            model_version: "test-model".into(),
            startup_timeout_ms: 30000,
        };
        let mut e = GpuCleanupEvidence {
            grant: CleanupGrant {
                grant_id: "grant-1".into(),
                device_id: profile.policy.uuid.clone(),
                broker_epoch: 1,
                slot_generation: 1,
                supervisor_instance: "local-1".into(),
                mode: "remote".into(),
                profile_id: "approved".into(),
            },
            process: CpuExit {
                instance_id: "run-1".into(),
                model_version: profile.model_version.clone(),
                executable_sha256: profile.executable_sha256.clone(),
                model_sha256: profile.model_sha256.clone(),
                phase: "stopped".into(),
                pid: Some(42),
                exit_code: Some(0),
                cpu_only: false,
            },
            profile,
            recovery: GpuRecovery {
                total_mib: 16384,
                before_mib: 15000,
                lowest_free_mib: 6000,
                after_mib: 14990,
                resident_pid: 42,
                remaining_processes: 0,
            },
            local_cleanup_digest: String::new(),
            schema_version: 1,
        };
        e.local_cleanup_digest = e.digest().expect("matching release");
        let bytes = serde_json::to_vec(&e).expect("receipt");
        assert!(GpuCleanupEvidence::parse(&bytes).is_some());
        assert!(crate::cleanup::CpuCleanupEvidence::parse(&bytes).is_none());
        let reject = |modify: fn(&mut GpuCleanupEvidence)| {
            let mut other = e.clone();
            modify(&mut other);
            assert!(other.digest().is_none());
        };
        reject(|v| v.recovery.remaining_processes = 1);
        reject(|v| v.process.pid = Some(43));
        reject(|v| v.grant.device_id = "cpu".into());
        reject(|v| v.process.cpu_only = true);
        reject(|v| v.recovery.after_mib = 14500);
        reject(|v| v.recovery.lowest_free_mib = 512);
        reject(|v| v.profile.policy.maximum_model_mib = u32::MAX);
        reject(|v| v.profile.policy.maximum_model_mib = 8900);
        reject(|v| v.recovery.lowest_free_mib = 15000);
        let mut stale = e.clone();
        stale.grant.slot_generation += 1;
        assert!(GpuCleanupEvidence::parse(&serde_json::to_vec(&stale).unwrap()).is_none());
    }
}
