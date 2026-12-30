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
    /// Only local test identities, never a command, path or an approval.
    pub case_results: Option<Vec<ProjectCaseResult>>,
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
pub struct ProjectCaseResult {
    pub id: String,
    pub label: String,
    pub before: bool,
    pub after: bool,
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
/// Reads v1 through v4, returning the creation-aware DTO. A distinct method
/// name also changes the binding hash for clients that lack the new field.
pub async fn inspect_project_report_v4(
    handle: String,
    scope: HostWorkspaceRef,
) -> Result<ProjectReportView, BridgeError> {
    crate::host::project_report::inspect(handle, scope).await
}

/// Ephemeral connection to the independently started personal project tool.
pub struct ProjectDeskView {
    pub id: String,
    pub language: String,
    pub coder: bool,
}

pub struct ProjectDeskRequest {
    pub goal_revision: Option<String>,
    pub scope: HostWorkspaceRef,
    pub session: String,
    pub operation: String,
    pub goal: String,
    pub declarations: String,
    pub reviewed: String,
    pub editing_token: Option<String>,
    pub creation_token: Option<String>,
}

pub struct ProjectGitFile {
    pub path: String,
    pub sha256: String,
}
pub struct ProjectGitView {
    pub head: String,
    pub files: Vec<ProjectGitFile>,
    pub patch: String,
}

/// Changes among extant source files in the two most recent authorized
/// directory indexes. This does not include deletions or a staged-only delta.
pub struct ProjectIndexDiff {
    pub head: String,
    pub checked: u32,
    pub added: Vec<ProjectGitFile>,
    pub modified: Vec<ProjectGitFile>,
}

#[derive(Clone)]
pub struct ProjectRepairRequest {
    pub scope: HostWorkspaceRef,
    pub project: String,
    pub session: String,
    pub reviewed: String,
    pub objective: String,
}
/// A batch is bound to one reviewed, failing Flutter suite. The host
/// verifies the chosen line against the original, never a client file body.
#[derive(Clone)]
pub struct CodexRepairChoice {
    pub path: String,
    pub sha256: String,
    pub before: String,
    pub goal: String,
}

pub struct CodexRepairStep {
    pub choice: CodexRepairChoice,
    pub phase: String,
    pub attempts: u32,
    pub candidate: Option<String>,
}

pub struct CodexRepairPlan {
    pub device_peer: Option<String>,
    pub device_task: Option<String>,
    pub revision: String,
    pub used: u32,
    pub budget: u32,
    pub steps: Vec<CodexRepairStep>,
    pub stale: bool,
    pub draft: Option<String>,
}

pub struct CodexRepairCommand {
    /// Used only when saving a new device plan. Subsequent actions use the stored pairing.
    pub device_peer: Option<String>,
    pub context: ProjectRepairRequest,
    pub action: String,
    pub revision: String,
    pub choices: Vec<CodexRepairChoice>,
    pub index: u32,
    pub request_id: Option<String>,
    pub model_id: Option<String>,
}

/// Prepare exactly one bounded function for the original device. No dispatch.
pub async fn review_codex_batch_step(
    handle: String,
    command: CodexRepairCommand,
) -> Result<super::owned_node::OwnedReview, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::repair::batch::device::review(handle, command).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, command);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

/// Local inspection of an already visible excerpt. Does not open a path.
pub async fn codex_return_targets(excerpt: String) -> Result<Vec<String>, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        Ok(crate::host::project_desk::repair::batch::return_targets(
            &excerpt,
        ))
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = excerpt;
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

/// No writing authority. A completed batch may only produce an editable draft.
pub async fn codex_repair_batch(
    handle: String,
    command: CodexRepairCommand,
) -> Result<Option<CodexRepairPlan>, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::repair::batch::run(handle, command).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, command);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

pub struct ProjectRepairStatus {
    pub task: String,
    pub peer: String,
    pub phase: String,
    pub used: u32,
    pub budget: u32,
}
pub async fn review_project_repair(
    handle: String,
    request: ProjectRepairRequest,
    peer: String,
) -> Result<super::owned_node::OwnedReview, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::repair::preview(handle, request, peer).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, request, peer);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}
/// Ephemeral local engine preparation; the subsequent device upload still
/// requires the exact one-use approval. No remote tools or write permission.
/// V2 also binds the permitted isolated follow-up trials to the reviewed turn.
pub async fn review_codex_device_repair_v2(
    handle: String,
    request: ProjectRepairRequest,
    peer: String,
) -> Result<super::owned_node::OwnedReview, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::repair::review(handle, request, peer, true).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, request, peer);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}
pub async fn project_repair_status(
    handle: String,
    request: ProjectRepairRequest,
) -> Result<Option<ProjectRepairStatus>, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::repair::status(handle, request).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, request);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}
pub async fn resolve_project_repair(
    handle: String,
    request: ProjectRepairRequest,
    task: String,
) -> Result<Option<ProjectReportView>, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::repair::resolve(handle, request, task).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, request, task);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

pub async fn inspect_indexed_head(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    session: String,
) -> Result<ProjectIndexDiff, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::compare_index(handle, project_id, scope, session).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, project_id, scope, session);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

pub async fn inspect_project_head(
    handle: String,
    scope: HostWorkspaceRef,
    session: String,
) -> Result<ProjectGitView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::compare(handle, scope, session).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, session);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}
pub async fn pair_project_desk(
    handle: String,
    scope: HostWorkspaceRef,
    code: String,
) -> Result<ProjectDeskView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::pair(handle, scope, code).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, code);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}
/// Read-only project diagnosis. The command has no write, creation or model token.
pub struct ProjectDiagnosisView {
    pub id: String,
    pub revision: String,
    pub stage: String,
    pub steps: u32,
    pub trials: u32,
    pub report: Option<ProjectReportView>,
}

pub async fn project_diagnosis(
    handle: String,
    scope: HostWorkspaceRef,
    session: String,
    action: String,
    expected: String,
    reviewed: String,
    patch: String,
) -> Result<ProjectDiagnosisView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::diagnosis::command(
            handle, scope, session, action, expected, reviewed, patch,
        )
        .await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, session, action, expected, reviewed, patch);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

pub async fn run_project_desk(
    handle: String,
    request: ProjectDeskRequest,
) -> Result<ProjectReportView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::run(handle, request).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, request);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}
pub async fn close_project_desk(handle: String, session: String) -> Result<(), BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::close(handle, session).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, session);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

/// Project goals require a live, paired workspace, even when reading a checkpoint.
pub struct ProjectGoalCommand {
    pub scope: HostWorkspaceRef,
    pub session: String,
    pub action: String,
    pub revision: String,
    pub objective: String,
    pub declarations: String,
    pub budget: u32,
    pub checked: String,
}
pub struct GoalRemoteView {
    pub id: String,
    pub peer: String,
    pub device: String,
    pub state: String,
    pub fingerprint: String,
    pub verdict: Option<String>,
    pub result_sha256: Option<String>,
}
pub struct ProjectReviewStep {
    pub slot: String,
    pub inputs: Vec<String>,
    pub state: String,
    pub attempts: u32,
    pub output: Option<String>,
    pub issue: Option<String>,
}
pub struct ProjectReviewView {
    pub state: String,
    pub evidence: String,
    pub confirmation: String,
    pub attention: bool,
    pub resolution: Option<String>,
    pub spent: u32,
    pub token_limit: u32,
    pub steps: Vec<ProjectReviewStep>,
}
/// Redacted diagnostic facts. Confirmation is not permission to run the model.
pub struct ProjectModelIssue {
    pub id: String,
    pub code: String,
    pub cause: String,
    pub status: Option<u16>,
    pub checks: u8,
    pub calls: u32,
    pub role: bool,
}
pub struct ProjectScheduleCommand {
    pub scope: HostWorkspaceRef,
    pub session: String,
    pub revision: String,
    pub action: String,
    pub delay_seconds: u32,
    pub include_review: bool,
    pub require_linux: bool,
    pub confirmation: String,
}

pub struct ProjectScheduleView {
    pub state: String,
    pub next: Option<String>,
    pub due_unix: String,
    pub expires_unix: String,
    pub include_review: bool,
    pub require_linux: bool,
    pub coding_limit: u32,
    pub confirmation: String,
}

/// Metadata only. No objective, workspace contents, device IDs, or approval tokens.
pub struct ProjectActivityView {
    /// Stable local goal ID. It conveys no permissions.
    pub task_id: String,
    pub revision: String,
    pub stage: String,
    pub pending: Option<String>,
    pub paused: bool,
    pub used: u32,
    pub budget: u32,
    pub verified_passed: u32,
    pub schedule_state: Option<String>,
    pub due_unix: Option<String>,
    pub linux_required: bool,
    pub assessment: bool,
    pub remote_state: Option<String>,
    pub model_issue: bool,
}

pub async fn inspect_project_activity(
    handle: String,
    project: String,
    revision: String,
    scope: HostWorkspaceRef,
) -> Result<Option<ProjectActivityView>, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::goals::activity(handle, project, revision, scope).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, project, revision, scope);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

pub struct ProjectGoalView {
    pub task_id: String,
    pub linux_required: bool,
    pub schedule: Option<ProjectScheduleView>,
    pub model_issue: Option<ProjectModelIssue>,
    pub assessment: Option<ProjectReviewView>,
    pub remote: Option<GoalRemoteView>,
    pub revision: String,
    pub objective: String,
    pub declarations: String,
    pub stage: String,
    pub pending: Option<String>,
    pub paused: bool,
    pub used: u32,
    pub budget: u32,
    pub original_passed: u32,
    pub original_failed: u32,
    pub verified_passed: u32,
    pub snapshot: String,
    pub suite: Option<String>,
}

/// Schedule only generation, isolated testing and preparation of a review draft.
/// The session owner must approve file effects and review calls separately.
pub async fn configure_project_schedule(
    handle: String,
    command: ProjectScheduleCommand,
) -> Result<ProjectGoalView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::goals::schedule::configure(handle, command).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, command);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

/// Read only the original, previously authorized Linux job. The desktop
/// receives status and a verified digest, never a new execution credential.
pub async fn sync_project_schedule(
    handle: String,
    scope: HostWorkspaceRef,
    session: String,
    revision: String,
    confirmation: String,
) -> Result<ProjectGoalView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::goals::schedule::sync::refresh(
            handle,
            scope,
            session,
            revision,
            confirmation,
        )
        .await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, session, revision, confirmation);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

pub async fn project_goal_v2(
    handle: String,
    command: ProjectGoalCommand,
    expected_task_id: Option<String>,
) -> Result<Option<ProjectGoalView>, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::goals::manage(handle, command, expected_task_id).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, command, expected_task_id);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

/// Explicitly run at most one reserved role against the current reviewed report.
pub async fn advance_project_review(
    handle: String,
    scope: HostWorkspaceRef,
    session: String,
    revision: String,
    confirmation: String,
) -> Result<ProjectGoalView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::goals::assessment::advance(
            handle,
            scope,
            session,
            revision,
            confirmation,
        )
        .await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, session, revision, confirmation);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

/// None flags a disagreement. A nonempty human resolution is a separate decision.
pub async fn record_review_conflict(
    handle: String,
    scope: HostWorkspaceRef,
    session: String,
    revision: String,
    confirmation: String,
    resolution: Option<String>,
) -> Result<ProjectGoalView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::goals::assessment::record(
            handle,
            scope,
            session,
            revision,
            confirmation,
            resolution,
        )
        .await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, session, revision, confirmation, resolution);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

pub async fn acknowledge_project_issue(
    handle: String,
    scope: HostWorkspaceRef,
    session: String,
    revision: String,
    issue: String,
) -> Result<ProjectGoalView, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::goals::acknowledge(handle, scope, session, revision, issue).await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, session, revision, issue);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}
