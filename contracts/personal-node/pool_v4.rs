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
pub struct Capacity {
    pub protocol: String,
    pub device: Device,
    pub state: Availability,
    pub ticket: Option<Ticket>,
}
impl Capacity {
    pub fn valid(&self, at: i64) -> bool {
        self.protocol == POOL_PROTOCOL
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
