//! Explicit personal local-host actions. The model cannot call these commands.
use super::host::BridgeError;

#[derive(Clone, Debug)]
pub struct ScheduleWorkspace {
    pub workspace_id: String,
    pub permission_version: String,
    pub session_token: String,
}

#[derive(Clone, Debug)]
pub struct DailySummaryRequest {
    pub schedule_id: String,
    pub grant_id: String,
    pub instruction: String,
    pub time_zone: String,
    pub minute_of_day: u16,
    pub model_id: String,
    pub template_digest: String,
    pub template_revision: String,
}

#[derive(Clone, Debug)]
pub struct LocalSummaryReceipt {
    pub occurrence_id: String,
    pub scheduled_utc: String,
    pub run_id: Option<String>,
    pub skip_reason: Option<String>,
}

#[derive(Clone, Debug)]
pub struct LocalSummaryEntry {
    pub summary: LocalSummaryRow,
    pub latest: Option<LocalSummaryReceipt>,
}

#[derive(Clone, Debug)]
pub struct LocalSummaryRow {
    pub schedule_id: String,
    pub grant_id: String,
    pub activation_id: Option<String>,
    pub time_zone: String,
    pub weekdays: Vec<u8>,
    pub first_minute: u16,
    pub last_minute: u16,
    pub interval_minutes: u16,
    pub expires_unix: String,
    pub model_id: String,
}

#[derive(Clone, Debug)]
pub struct LocalSummaryTick {
    pub scheduled_utc: Option<String>,
    pub run_id: Option<String>,
    pub phase: Option<String>,
    pub skip_reason: Option<String>,
    pub reconciliation_required: bool,
}

pub async fn list_local_summaries(
    handle: String,
    workspace: ScheduleWorkspace,
) -> Result<Vec<LocalSummaryRow>, BridgeError> {
    crate::host::schedules::list(handle, workspace).await
}
pub async fn list_local_summary_receipts(
    handle: String,
    workspace: ScheduleWorkspace,
) -> Result<Vec<LocalSummaryEntry>, BridgeError> {
    crate::host::schedules::list_with_receipts(handle, workspace).await
}
pub async fn grant_daily_summary(
    handle: String,
    workspace: ScheduleWorkspace,
    request: DailySummaryRequest,
) -> Result<(), BridgeError> {
    crate::host::schedules::grant(handle, workspace, request).await
}
pub async fn activate_local_summary(
    handle: String,
    workspace: ScheduleWorkspace,
    schedule_id: String,
    grant_id: String,
    activation_id: String,
) -> Result<(), BridgeError> {
    crate::host::schedules::activate(handle, workspace, schedule_id, grant_id, activation_id).await
}
pub async fn tick_local_summary(
    handle: String,
    workspace: ScheduleWorkspace,
    schedule_id: String,
    grant_id: String,
    activation_id: String,
) -> Result<LocalSummaryTick, BridgeError> {
    crate::host::schedules::tick(handle, workspace, schedule_id, grant_id, activation_id).await
}
pub async fn withdraw_local_summary(
    handle: String,
    schedule_id: String,
    grant_id: String,
) -> Result<String, BridgeError> {
    crate::host::schedules::withdraw(handle, schedule_id, grant_id).await
}
