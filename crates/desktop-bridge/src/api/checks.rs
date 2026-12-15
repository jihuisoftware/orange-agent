//! User-selected, local-only verification of one source and one immutable suite.
use super::host::{BridgeError, HostWorkspaceRef};
#[derive(Debug, Clone)]
pub struct CheckSelection {
    pub scope: HostWorkspaceRef,
    pub source: String,
    pub cases: String,
}

#[derive(Debug, Clone)]
pub struct CaseResult {
    pub index: u32,
    pub arguments: String,
    pub expected: String,
    pub actual: String,
    pub passed: bool,
    pub error: Option<String>,
}

#[derive(Debug, Clone)]
pub struct CheckReport {
    pub source_sha256: String,
    pub cases_sha256: String,
    pub results: Vec<CaseResult>,
}

pub async fn check_workspace_cases(
    handle: String,
    selection: CheckSelection,
) -> Result<CheckReport, BridgeError> {
    crate::host::checks::check(handle, selection).await
}

#[derive(Clone, Debug)]
pub struct RepairRequest {
    pub selection: CheckSelection,
    pub edit: super::host::EditingAccessView,
    pub model_id: String,
    pub source_sha256: String,
    pub cases_sha256: String,
    pub instruction: String,
}

#[derive(Clone, Debug)]
pub struct RepairReview {
    pub attempts: u32,
    pub preview: super::host::EditPreviewView,
    pub candidate: CheckReport,
}

pub async fn suggest_workspace_repair(
    handle: String,
    request: RepairRequest,
) -> Result<RepairReview, BridgeError> {
    #[cfg(target_vendor = "apple")]
    {
        crate::host::checks::suggest(handle, request).await
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        let _ = (handle, request);
        Err(crate::host::failure("EDITING_UNAVAILABLE_ON_TARGET"))
    }
}
pub async fn apply_workspace_repair(
    handle: String,
    run_id: String,
    preview_digest: String,
) -> Result<CheckReport, BridgeError> {
    #[cfg(target_vendor = "apple")]
    {
        crate::host::checks::apply(handle, run_id, preview_digest).await
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        let _ = (handle, run_id, preview_digest);
        Err(crate::host::failure("EDITING_UNAVAILABLE_ON_TARGET"))
    }
}
pub async fn discard_workspace_repair(handle: String, run_id: String) -> Result<(), BridgeError> {
    #[cfg(target_vendor = "apple")]
    {
        crate::host::checks::discard(handle, run_id).await
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        let _ = (handle, run_id);
        Err(crate::host::failure("EDITING_UNAVAILABLE_ON_TARGET"))
    }
}

/// Descriptive output only. A project file cannot approve or execute a command.
#[derive(Debug, Clone)]
pub struct ProjectReportView {
    pub coding: Option<ProjectCodingView>,
    pub language: String,
    pub phase: String,
    pub paths: Vec<String>,
    pub fingerprint: String,
    pub passed: u32,
    pub failed: u32,
    pub rechecked_passed: Option<u32>,
    pub rechecked_failed: Option<u32>,
    pub attempts: u32,
    pub diagnostics: String,
    pub diff: String,
}
#[derive(Debug, Clone)]
pub struct CreatedModule {
    pub path: String,
    pub sha256: String,
}
#[derive(Debug, Clone)]
pub struct ProjectCodingView {
    pub created: Vec<CreatedModule>,
    pub goal: String,
    pub model_sha256: String,
    pub suite_sha256: String,
    pub steps: Vec<ProjectTrialView>,
}
#[derive(Debug, Clone)]
pub struct ProjectTrialView {
    pub method: String,
    pub path: String,
    pub symbol: String,
    pub state: String,
    pub passed: Option<u32>,
}
/// V2 adds typed programming evidence. The new symbol also fences incompatible
/// bridge libraries whose original signature did not include the new fields.
pub async fn inspect_project_report_v2(
    handle: String,
    scope: HostWorkspaceRef,
) -> Result<ProjectReportView, BridgeError> {
    crate::host::project_report::inspect(handle, scope).await
}
