//! One-shot capacity for paired private devices. A ticket is neither a
//! reservation nor permission to send text. V1 still owns result retrieval.
use super::wire::{Device, Question, digest, uuid4};
use serde::{Deserialize, Serialize};
pub const POOL_PROTOCOL: &str = "orange-owned-pool-v4";
pub const POOL_TTL: i64 = 90;

#[derive(Clone, Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Availability {
    Idle,
    Busy,
    GpuBusy,
    /// Explicit private turns may wait for the account lock. Never a pool ticket.
    OwnerWait,
    MemoryLow,
    ProbeUnavailable,
    Scheduled,
    Paused,
    Quarantined,
    Closing,
}

#[derive(Clone, Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Ticket {
    pub nonce: String,
    pub expires: i64,
}
#[derive(Clone, Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct VideoMemory {
    pub free_mib: u32,
    pub total_mib: u32,
    pub minimum_mib: u32,
}

#[derive(Clone, Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Capacity {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub memory: Option<VideoMemory>,
    pub protocol: String,
    pub device: Device,
    pub state: Availability,
    pub ticket: Option<Ticket>,
}
impl Capacity {
    fn consistent(&self) -> bool {
        use super::wire::{MODEL, QWEN3_14B, QWEN35_9B, supported_model};
        if self.protocol != POOL_PROTOCOL
            || !supported_model(&self.device.backend, &self.device.model_sha256)
        {
            return false;
        }
        let gpu = self.device.backend == "nvidia-llama.cpp";
        match (&self.state, &self.memory) {
            (Availability::Idle, None) => !gpu,
            (Availability::GpuBusy | Availability::MemoryLow | Availability::Idle, Some(m))
                if gpu =>
            {
                let minimum = match self.device.model_sha256.as_str() {
                    MODEL => 1024,
                    QWEN35_9B => 10500,
                    QWEN3_14B => 13500,
                    _ => return false,
                };
                m.free_mib <= m.total_mib
                    && (1..=1048576).contains(&m.total_mib)
                    && (minimum..=1048576).contains(&m.minimum_mib)
                    && (self.state == Availability::MemoryLow) == (m.free_mib < m.minimum_mib)
            }
            (Availability::OwnerWait | Availability::ProbeUnavailable, None) => gpu,
            (
                Availability::Paused
                | Availability::Closing
                | Availability::Scheduled
                | Availability::Quarantined
                | Availability::Busy,
                None,
            ) => true,
            _ => false,
        }
    }
    pub fn valid_readiness(&self) -> bool {
        self.consistent() && self.ticket.is_none()
    }
    pub fn valid(&self, at: i64) -> bool {
        self.consistent()
            && self.state != Availability::OwnerWait
            && match &self.ticket {
                Some(t) => {
                    self.state == Availability::Idle
                        && uuid4(&t.nonce)
                        && t.expires > at
                        && t.expires <= at.saturating_add(POOL_TTL)
                }
                None => self.state != Availability::Idle,
            }
    }
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Dispatch {
    pub ticket: Ticket,
    pub question: Question,
    pub approval: String,
}
impl Dispatch {
    pub fn proof(ticket: &Ticket, question: &Question) -> String {
        digest(serde_json::to_vec(&(POOL_PROTOCOL, ticket, question)).expect("plain DTOs"))
    }
    pub fn valid(&self) -> bool {
        self.question.valid()
            && self.question.expires == self.ticket.expires
            && uuid4(&self.ticket.nonce)
            && self.approval == Self::proof(&self.ticket, &self.question)
    }
}
