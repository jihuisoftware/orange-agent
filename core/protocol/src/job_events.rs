//! Bounded metadata-only projections; snapshots and replayed durable events have separate tags.
use crate::JobView;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JobEventCursor {
    pub stream_id: String,
    pub after: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JobEvent {
    pub event_id: String,
    pub seq: String,
    pub event_type: String,
    pub attempt_id: Option<String>,
    pub occurred_at: String,
    pub payload_digest: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum JobHistory {
    Snapshot {
        job: JobView,
        job_version: String,
        cursor: Option<JobEventCursor>,
    },
    Reset {
        job: JobView,
        job_version: String,
        cursor: Option<JobEventCursor>,
    },
    Page {
        job_id: String,
        cursor: JobEventCursor,
        events: Vec<JobEvent>,
    },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JobStreamFrame {
    pub protocol_version: u8,
    pub connection_generation: String,
    pub history: JobHistory,
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum JobStreamControl {
    Ack {
        connection_generation: String,
        cursor: Option<JobEventCursor>,
    },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JobAttemptSummary {
    pub attempt_id: String,
    pub number: u8,
    pub state: String,
    pub offered_at: String,
    pub prestart_outcome: Option<String>,
    pub retry_not_before: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JobAttemptHistory {
    pub job_id: String,
    pub attempts: Vec<JobAttemptSummary>,
}

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DispatchCapacityState {
    Pending,
    Offered,
    Started,
    Unknown,
    Inactive,
}
#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum CapacityConstraint {
    User,
    Payer,
}
/// Current original submitter capacity. Other payers, users and their jobs are never enumerated.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JobExecutionCapacity {
    pub job_id: String,
    pub allocation: DispatchCapacityState,
    pub user_occupied: String,
    pub user_limit: u8,
    pub payer_limit: u16,
    pub blocked_by: Vec<CapacityConstraint>,
}
