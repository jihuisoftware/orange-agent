//! Reviewed, finite, text-only plans. The node owns invocation IDs and dispatch.
//! A step can see only its own text and, if authorized, the previous step's answer.
use super::wire::{digest, hex64, supported_model, uuid4};
use serde::{Deserialize, Serialize};

pub const PROTOCOL: &str = "orange-owned-run-v2";
pub const PURPOSE: &str = "scheduled-private-text";
pub const MAX_STEPS: usize = 4;
pub const WINDOW: i64 = 86400;
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Step {
    pub text: String,
    pub previous: bool,
    pub required: String,
    pub max_tokens: u32,
    pub delay_seconds: u32,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Plan {
    pub id: String,
    pub peer: String,
    pub device: String,
    pub backend: String,
    pub model_sha256: String,
    pub purpose: String,
    pub approve_by: i64,
    pub start_at: i64,
    pub deadline: i64,
    pub steps: Vec<Step>,
}
impl Plan {
    pub fn valid(&self) -> bool {
        uuid4(&self.id)
            && uuid4(&self.peer)
            && hex64(&self.device)
            && self.purpose == PURPOSE
            && supported_model(&self.backend, &self.model_sha256)
            && self.approve_by > 0
            && self.start_at > 0
            && self.deadline > self.start_at
            && self.deadline <= self.approve_by.saturating_add(WINDOW)
            && (1..=MAX_STEPS).contains(&self.steps.len())
            && self.steps.iter().enumerate().all(|(i, s)| {
                !s.text.trim().is_empty()
                    && !s.text.contains('\0')
                    && s.text.len() <= 1800
                    && s.required.len() <= 120
                    && !s.required.chars().any(char::is_control)
                    && (s.required.is_empty() || !s.required.trim().is_empty())
                    && matches!(s.max_tokens, 64 | 128 | 256 | 512)
                    && s.delay_seconds <= 3600
                    && (i != 0 || (!s.previous && s.delay_seconds == 0))
            })
            && self.steps.iter().map(|s| s.max_tokens).sum::<u32>() <= 1024
            && self
                .steps
                .iter()
                .map(|s| i64::from(s.delay_seconds))
                .sum::<i64>()
                < self.deadline - self.start_at
    }
    pub fn fingerprint(&self) -> String {
        digest(serde_json::to_vec(&(PROTOCOL, self)).expect("serializable plan"))
    }
    pub fn approvals(&self) -> Vec<String> {
        let hash = self.fingerprint();
        (1..=self.steps.len())
            .map(|n| digest(serde_json::to_vec(&(PROTOCOL, &hash, n)).expect("serializable step")))
            .collect()
    }
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SetHold {
    pub fingerprint: String,
    pub completed: u32,
    pub control_revision: u32,
    pub pause: bool,
    pub expires: i64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Submit {
    pub plan: Plan,
    pub approvals: Vec<String>,
}
#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "snake_case")]
pub enum State {
    Queued,
    Running,
    Cancelling,
    Completed,
    Cancelled,
    Unknown,
    Failed,
    Expired,
    Deleted,
}
/// Informational only. A snapshot never authorizes dispatch, changes a
/// deadline, or identifies other work on the device.
#[derive(Clone, Copy, Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum WaitReason {
    Held,
    Scheduled,
    StepDelay,
    Paused,
    Busy,
    Behind,
    Dispatch,
    GpuBusy,
    MemoryLow { free_mib: u32, minimum_mib: u32 },
    ProbeUnavailable,
    Recovery,
    Closing,
}

#[derive(Clone, Copy, Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Wait {
    // Even revisions can be paused, odd revisions can be resumed.
    pub control_revision: u32,
    pub observed_at: i64,
    pub reason: WaitReason,
}

impl Wait {
    pub fn valid(
        &self,
        next: i64,
        deadline: i64,
        completed: u32,
        backend: &str,
        model: &str,
    ) -> bool {
        if self.observed_at <= 0
            || self.observed_at >= deadline
            || next <= 0
            || next >= deadline
            || !supported_model(backend, model)
        {
            return false;
        }
        if (self.control_revision % 2 == 1) != (self.reason == WaitReason::Held) {
            return false;
        }
        let future = next > self.observed_at;
        match self.reason {
            WaitReason::Scheduled => future && completed == 0,
            WaitReason::StepDelay => future && completed > 0,
            WaitReason::Held | WaitReason::Paused | WaitReason::Recovery | WaitReason::Closing => {
                true
            }
            WaitReason::Busy | WaitReason::Behind | WaitReason::Dispatch => !future,
            WaitReason::GpuBusy | WaitReason::ProbeUnavailable => {
                !future && backend == "nvidia-llama.cpp"
            }
            WaitReason::MemoryLow {
                free_mib,
                minimum_mib,
            } => {
                let min = match model {
                    super::wire::QWEN3_14B => 13500,
                    super::wire::QWEN35_9B => 10500,
                    super::wire::MODEL => 1024,
                    _ => return false,
                };
                !future
                    && backend == "nvidia-llama.cpp"
                    && (min..=1048576).contains(&minimum_mib)
                    && free_mib < minimum_mib
            }
        }
    }
}

#[derive(Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Receipt {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waiting: Option<Wait>,
    pub id: String,
    pub peer: String,
    pub device: String,
    pub fingerprint: String,
    pub state: State,
    pub completed: u32,
    pub total: u32,
    pub next_at: Option<i64>,
    pub deadline: i64,
    pub expires: i64,
    pub result: Option<String>,
}
