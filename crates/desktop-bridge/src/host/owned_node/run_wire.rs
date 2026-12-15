//! Reviewed, finite, text-only plans. The node owns invocation IDs and dispatch.
//! A step can see only its own text and, if authorized, the previous step's answer.
use super::wire::{MODEL, digest, hex64, supported_backend, uuid4};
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
            && self.model_sha256 == MODEL
            && supported_backend(&self.backend)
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
#[derive(Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Receipt {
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
