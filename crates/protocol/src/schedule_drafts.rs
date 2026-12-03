//! Requested schedule configuration. A draft carries no runnable grant.
use crate::{Money, schedule_calendar::CalendarRule};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TemplateRef {
    pub id: String,
    pub version: String,
    pub digest: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum ExecutorRef {
    LocalHost { id: String },
    ManagedHost { id: String },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ScheduleSpec {
    pub template: TemplateRef,
    pub executor: ExecutorRef,
    pub requested_resources: Vec<String>,
    pub calendar: CalendarRule,
    pub budget_root_id: Option<String>,
    pub per_run_limit: Money,
    pub daily_limit: Money,
    pub run_minutes: u8,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SaveDraft {
    pub expected_revision: String,
    pub spec: ScheduleSpec,
}
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CancelDraft {
    pub expected_revision: String,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DraftReceipt {
    pub schedule_id: String,
    pub applied_revision: String,
    pub applied_state: String,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DraftView {
    pub owner_id: String,
    pub schedule_id: String,
    pub creator_id: String,
    pub revision: String,
    pub state: String,
    pub organization_policy: Option<String>,
    pub spec: ScheduleSpec,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DraftPage {
    pub can_manage: bool,
    pub drafts: Vec<DraftView>,
    pub next_cursor: Option<String>,
}

/// A deterministic calendar identity. Forecasting it does not materialize an Occurrence or grant a Run.
#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ForecastOccurrence {
    pub occurrence_id: String,
    pub slot: crate::schedule_calendar::CalendarSlot,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DraftForecast {
    pub owner_id: String,
    pub creator_id: String,
    pub schedule_id: String,
    pub revision: String,
    pub as_of_utc: String,
    pub time_zone: String,
    pub tzdb_version: String,
    pub upcoming: Vec<ForecastOccurrence>,
}
