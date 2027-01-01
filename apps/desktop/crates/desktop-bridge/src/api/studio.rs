//! Local conversation library with explicit, paired-device text turns.
use super::host::{BridgeError, HostWorkspaceRef};
use crate::host::studio;

/// Result of a bounded, local calculation over selected table columns.
/// Issues identify source and row without echoing cells into diagnostics.
pub struct StudioSalesAnalysis {
    pub reused_sources: u32,
    pub report: Option<String>,
    pub issue: Option<String>,
    pub source: Option<u32>,
    pub row: Option<u32>,
}

/// Snapshot of the foreground scope. This never carries a grant or a file URL.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct StudioToolScope {
    pub project_id: String,
    pub project_revision: String,
    pub session_id: Option<String>,
    pub session_revision: Option<String>,
}

/// Local receipts only. Never includes tool arguments, content or filesystem paths.
pub struct StudioToolEvent {
    pub id: String,
    pub kind: String,
    pub name: String,
    pub pin: Option<String>,
    pub state: String,
    pub issued_unix: String,
}

pub async fn validate_studio_tool_scope(
    handle: String,
    scope: StudioToolScope,
) -> Result<(), BridgeError> {
    studio::tools::validate(handle, scope).await
}
pub async fn studio_tool_history(
    handle: String,
    scope: StudioToolScope,
) -> Result<Vec<StudioToolEvent>, BridgeError> {
    crate::host::extensions::tool_history(handle, scope).await
}

#[derive(Clone, Debug)]
pub struct SalesOutput {
    pub report: String,
    pub xlsx: String,
    pub docx: String,
}

#[derive(Clone, Debug)]
pub struct SalesDelivery {
    pub output: SalesOutput,
    pub confirmed: bool,
    pub created_unix: String,
}

/// Display-only metadata. No report text, file path, pairing secret or grant.
pub struct StudioDelivery {
    pub id: String,
    pub kind: String,
    pub digest: String,
    pub state: String,
    pub created_unix: String,
}

pub async fn studio_deliveries(
    handle: String,
    scope: StudioToolScope,
) -> Result<Vec<StudioDelivery>, BridgeError> {
    studio::delivery::list(handle, scope).await
}

/// A local scheduling decision, never an address, access grant or write token.
pub struct StudioWorkStep {
    pub action: String,
    pub slot: u32,
    pub remaining: u32,
    pub revision: String,
}

/// Input order is the user's reviewed list. The host retains only digests.
pub async fn studio_research_step(
    handle: String,
    scope: StudioToolScope,
    targets: Vec<String>,
    snapshots: Vec<String>,
) -> Result<StudioWorkStep, BridgeError> {
    studio::work::plan(handle, scope, targets, snapshots).await
}

pub async fn reserve_research_step(
    handle: String,
    scope: StudioToolScope,
    targets: Vec<String>,
    snapshots: Vec<String>,
    revision: String,
    approved: String,
) -> Result<String, BridgeError> {
    studio::work::reserve(handle, scope, targets, snapshots, revision, approved).await
}

pub async fn observe_research_step(
    handle: String,
    scope: StudioToolScope,
    ticket: String,
    target: String,
    digest: String,
) -> Result<(), BridgeError> {
    studio::work::observe(handle, scope, ticket, target, digest).await
}

pub async fn reserve_research_report_v2(
    handle: String,
    scope: StudioToolScope,
    content: String,
    attempt: Option<String>,
) -> Result<String, BridgeError> {
    studio::delivery::reserve(handle, scope, content, attempt).await
}

pub async fn confirm_research_report(
    handle: String,
    scope: StudioToolScope,
    id: String,
    content: String,
) -> Result<(), BridgeError> {
    studio::delivery::confirm(handle, scope, id, content).await
}

pub async fn bind_studio_repair_v2(
    handle: String,
    scope: StudioToolScope,
    workspace: HostWorkspaceRef,
    desk: String,
    expected: Option<String>,
    attempt: Option<String>,
) -> Result<(), BridgeError> {
    #[cfg(target_os = "macos")]
    {
        crate::host::project_desk::bind_studio(handle, scope, workspace, desk, expected, attempt)
            .await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, workspace, desk, expected, attempt);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}

pub async fn analyze_studio_sales(
    handle: String,
    scope: StudioToolScope,
    tables_json: String,
    reserve: Option<SalesOutput>,
) -> Result<StudioSalesAnalysis, BridgeError> {
    studio::sales::analyze(handle, scope, tables_json, reserve, None).await
}

pub async fn studio_sales_deliveries(
    handle: String,
    scope: StudioToolScope,
) -> Result<Vec<SalesDelivery>, BridgeError> {
    studio::sales::receipts::list(handle, scope).await
}

/// The caller must first read back both files with an explicitly selected directory.
pub async fn confirm_sales_delivery(
    handle: String,
    scope: StudioToolScope,
    output: SalesOutput,
) -> Result<(), BridgeError> {
    studio::sales::receipts::confirm(handle, scope, output).await
}

#[derive(Debug, Clone)]
pub struct StudioProject {
    pub preferred_device: Option<super::owned_node::OwnedDevice>,
    pub id: String,
    pub revision: String,
    pub title: String,
    pub pinned: bool,
    pub workspace_id: Option<String>,
    pub locked: bool,
    pub sessions: u32,
}

#[derive(Debug, Clone)]
pub struct SessionHead {
    pub id: String,
    pub project_id: String,
    pub revision: String,
    pub title: String,
    pub pinned: bool,
    pub archived: bool,
    pub updated_unix: String,
    pub turn_count: u32,
    pub has_draft: bool,
    pub unconfirmed: bool,
}
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct StudioTurn {
    pub usage: Option<StudioUsage>,
    pub question: String,
    pub answer: String,
}
/// One literal match from a committed turn. Never includes the editor draft.
#[derive(Debug, Clone)]
pub struct StudioTurnMatch {
    pub head: SessionHead,
    pub ordinal: u32,
    pub answer: bool,
    pub excerpt: String,
}
/// Only existing one-based turn numbers from the specified session revision.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct StudioContext {
    pub ordinals: Vec<u32>,
    pub protocol: String,
    pub output_limit: u32,
}
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct StudioUsage {
    pub selection: StudioContext,
    pub input_tokens: Option<u32>,
    pub output_tokens: Option<u32>,
    pub elapsed_ms: u32,
}

#[derive(Debug, Clone)]
pub struct StudioSession {
    pub head: SessionHead,
    pub draft: String,
    pub turns: Vec<StudioTurn>,
    pub model_id: Option<String>,
    pub pending_peer: Option<String>,
    pub interrupted_text: Option<String>,
    pub preferences: Option<StudioPreferences>,
}

/// Local-only pointer to an independently authorized background submission.
/// A short label is for display only. Control requires an authorized status.
#[derive(Debug, Clone)]
pub struct StudioServiceLink {
    pub tag: String,
    pub scope: String,
    pub session_id: String,
    pub phase: String,
    pub device: bool,
    pub codex: bool,
    pub output_limit: u32,
    pub same_input: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StudioServiceSource {
    pub origin: super::goals::GoalOrigin,
    pub ordinals: Vec<u32>,
}

pub async fn studio_service_jobs(
    handle: String,
    project_id: String,
    project_revision: String,
    session_id: String,
) -> Result<Vec<StudioServiceLink>, BridgeError> {
    studio::service::list(handle, project_id, project_revision, session_id).await
}

/// Desktop-only acceptance checklist. Never serialized into daemon IPC.
pub struct StudioMissionCheck {
    pub query: super::memory::ProjectRecallQuery,
    pub receipts: Vec<String>,
}

/// Explicit IPC to a user-selected, already running profile. This interface
/// cannot grant management permissions or start a daemon.
pub async fn studio_service_request_v2(
    handle: String,
    profile: String,
    instance: Option<String>,
    command_json: String,
    source: Option<StudioServiceSource>,
    focus: Option<String>,
    mission_check: Option<StudioMissionCheck>,
) -> Result<String, BridgeError> {
    #[cfg(unix)]
    return studio::service::request(
        handle,
        profile,
        instance,
        command_json,
        source,
        focus,
        mission_check,
    )
    .await;
    #[cfg(not(unix))]
    {
        let _ = (handle, profile, instance, command_json, source, focus);
        Err(crate::host::failure("IPC_UNAVAILABLE"))
    }
}

/// Saved editor defaults. Contains no credential, consent, or selected text.
#[derive(Debug, Clone)]
pub struct StudioPreferences {
    pub device: Option<super::owned_node::OwnedDevice>,
    pub local_profile: String,
    pub protocol: String,
    pub output_limit: u32,
    pub recent_device: bool,
}

pub async fn checkpoint_studio_editor(
    handle: String,
    project_id: String,
    id: Option<String>,
    revision: Option<String>,
    draft: String,
    preferences: StudioPreferences,
) -> Result<StudioSession, BridgeError> {
    studio::editor::checkpoint(handle, project_id, id, revision, draft, preferences).await
}
#[derive(Debug, Clone)]
pub struct StudioDeviceProgress {
    pub session: StudioSession,
    pub phase: String,
    pub preview: Option<String>,
}

/// One concrete choice. The catalog is read-only and grants no right to send.
#[derive(Debug, Clone)]
pub struct StudioModelOption {
    pub path_label: Option<String>,
    pub network_review: Option<String>,
    pub free_mib: Option<u32>,
    pub local_model_id: Option<String>,
    pub device: Option<super::owned_node::OwnedDevice>,
    pub model_sha256: String,
    pub context_tokens: u32,
    pub availability: String,
    pub latency_ms: Option<u32>,
    pub recommended: bool,
}

/// Opening a list may query paired endpoints. This never submits a turn.
pub async fn studio_model_directory_v2(
    handle: String,
    local_model_id: Option<String>,
    include_owned: bool,
) -> Result<Vec<StudioModelOption>, BridgeError> {
    crate::host::owned_node::directory::options(handle, local_model_id, include_owned).await
}

/// A default for new sessions only. No history selection or authorization is stored.
pub async fn set_studio_preferred_device(
    handle: String,
    project_id: String,
    revision: String,
    device: Option<super::owned_node::OwnedDevice>,
) -> Result<(), BridgeError> {
    studio::editor::set_preferred(handle, project_id, revision, device).await
}

pub async fn studio_device_models(
    handle: String,
    peer: String,
) -> Result<Vec<super::owned_node::OwnedDevice>, BridgeError> {
    crate::host::owned_node::studio_models(handle, peer).await
}
/// Exact user-selected local roots. Never part of the remote question.
#[derive(Clone, Debug)]
pub struct StudioLookupScope {
    pub project: String,
    pub workspace: HostWorkspaceRef,
    pub rust: String,
    pub dart: String,
}
pub struct StudioLookupResult {
    pub plan: String,
    pub tool: String,
    pub symbol: String,
    pub index: StudioSymbolIndex,
}

pub async fn review_studio_lookup(
    handle: String,
    id: String,
    revision: String,
    peer: String,
    model_sha256: String,
    question: String,
    roots: StudioLookupScope,
) -> Result<super::owned_node::OwnedReview, BridgeError> {
    studio::device::review_lookup(handle, id, revision, peer, model_sha256, question, roots).await
}

pub async fn run_studio_lookup(
    handle: String,
    id: String,
    revision: String,
    task: String,
    roots: StudioLookupScope,
) -> Result<StudioLookupResult, BridgeError> {
    studio::lookup::run(handle, id, revision, task, roots).await
}

pub async fn review_studio_device(
    handle: String,
    id: String,
    revision: String,
    peer: String,
    model_sha256: String,
    question: String,
    selection: StudioContext,
) -> Result<super::owned_node::OwnedReview, BridgeError> {
    studio::device::review(
        handle,
        id,
        revision,
        peer,
        model_sha256,
        question,
        selection,
    )
    .await
}

pub async fn submit_studio_device_v2(
    handle: String,
    id: String,
    review_id: String,
    digest: String,
    network_review: Option<String>,
) -> Result<StudioSession, BridgeError> {
    crate::host::owned_node::confirm_bound(
        handle.clone(),
        review_id,
        digest,
        Some((id.clone(), network_review)),
    )
    .await?;
    studio::open(handle, id).await
}

pub async fn sync_studio_device(
    handle: String,
    id: String,
    revision: String,
    cancel: bool,
) -> Result<StudioDeviceProgress, BridgeError> {
    let observer = crate::actor::dispatch::control(&handle)?;
    let progress = studio::device::sync(handle, id, revision, cancel).await?;
    if progress.session.pending_peer.is_none() {
        observer.wake_queue();
    }
    Ok(progress)
}

/// Derived on demand from the original journals. Contains no prompt,
/// generated answer, approval or grant. Never claims or dispatches work.
pub struct StudioRecovery {
    pub sessions: Vec<SessionRecovery>,
    pub tools: Vec<ToolRecovery>,
    pub goals: Vec<super::goals::GoalSummary>,
    pub missions: Vec<super::collaboration::MissionSummary>,
    pub runs: Vec<super::host::RunSummary>,
    pub batch: Option<RepairProgress>,
}
/// A pointer to a scoped unresolved outcome or unfinished workflow. No
/// parameters, answers, permits, filesystem paths or plugin descriptors.
pub struct ToolRecovery {
    pub kind: String,
    pub id: String,
    pub head: Option<SessionHead>,
    pub state: String,
    pub completed: u32,
    pub total: u32,
    pub pending_call: Option<String>,
}
#[derive(Debug, Clone)]
pub struct SessionRecovery {
    pub head: SessionHead,
    pub state: String,
    pub job_id: Option<String>,
    pub device: bool,
}
#[derive(Debug, Clone)]
pub struct RepairProgress {
    pub revision: String,
    pub total: u32,
    pub completed: u32,
    pub used: u32,
    pub budget: u32,
    pub uncertain: bool,
}
pub async fn studio_task_recovery(
    handle: String,
    project_id: String,
    revision: String,
) -> Result<StudioRecovery, BridgeError> {
    studio::recovery::inspect(handle, project_id, revision).await
}
pub async fn studio_projects(handle: String) -> Result<Vec<StudioProject>, BridgeError> {
    studio::projects(handle).await
}
pub async fn create_studio_project(
    handle: String,
    title: String,
    workspace: Option<HostWorkspaceRef>,
) -> Result<String, BridgeError> {
    studio::create_project(handle, title, workspace).await
}
pub async fn change_studio_project(
    handle: String,
    id: String,
    revision: String,
    action: String,
    value: String,
) -> Result<(), BridgeError> {
    let dispatch = crate::actor::dispatch::control(&handle)?;
    let changed_queue = matches!(action.as_str(), "delete" | "clear_pending");
    studio::change_project(handle, id, revision, action, value).await?;
    if changed_queue {
        dispatch.wake_queue();
    }
    Ok(())
}
pub async fn studio_sessions(
    handle: String,
    project_id: String,
    query: String,
    archived: bool,
) -> Result<Vec<SessionHead>, BridgeError> {
    studio::sessions(handle, project_id, query, archived).await
}
pub async fn search_studio_turns(
    handle: String,
    project_id: String,
    project_revision: String,
    query: String,
) -> Result<Vec<StudioTurnMatch>, BridgeError> {
    studio::search_turns(handle, project_id, project_revision, query).await
}
/// Expand an explicitly opened match without disclosing other turns or the draft.
pub async fn read_studio_match(
    handle: String,
    project_revision: String,
    session: SessionHead,
    ordinal: u32,
) -> Result<StudioTurn, BridgeError> {
    studio::read_match(handle, project_revision, session, ordinal).await
}
pub async fn create_studio_session(
    handle: String,
    project_id: String,
) -> Result<StudioSession, BridgeError> {
    studio::create_session(handle, project_id).await
}
pub async fn open_studio_session(handle: String, id: String) -> Result<StudioSession, BridgeError> {
    studio::open(handle, id).await
}
pub async fn change_studio_session(
    handle: String,
    id: String,
    revision: String,
    action: String,
    value: String,
) -> Result<(), BridgeError> {
    let dispatch = crate::actor::dispatch::control(&handle)?;
    let changed_queue = matches!(action.as_str(), "delete" | "clear_pending");
    studio::change_session(handle, id, revision, action, value).await?;
    if changed_queue {
        dispatch.wake_queue();
    }
    Ok(())
}
pub async fn fork_studio_session(
    handle: String,
    id: String,
    revision: String,
    turns: u32,
) -> Result<StudioSession, BridgeError> {
    studio::fork(handle, id, revision, turns).await
}
pub async fn send_studio_turn(
    handle: String,
    id: String,
    revision: String,
    request_id: String,
    model_id: String,
    question: String,
    selection: StudioContext,
) -> Result<StudioSession, BridgeError> {
    studio::send(
        handle, id, revision, request_id, model_id, question, selection,
    )
    .await
}

/// Transient SSE prefix. Not a durable model result.
pub async fn studio_preview(
    handle: String,
    request_id: String,
) -> Result<Option<String>, BridgeError> {
    crate::actor::studio_preview(&handle, &request_id)
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct StudioAttachment {
    pub path: String,
    pub sha256: String,
    pub text: String,
    pub total_bytes: String,
    pub truncated: bool,
}

/// An untrusted source location. Reread the pinned file before using the match.
#[derive(Clone, Debug)]
pub struct StudioMatch {
    pub path: String,
    pub sha256: String,
    pub line: u32,
    pub excerpt: String,
    pub shortened: bool,
}

#[derive(Clone, Debug)]
pub struct StudioSearch {
    pub hits: Vec<StudioMatch>,
    pub files: u32,
    pub bytes: String,
    pub incomplete: bool,
}

/// Per-query view of the in-memory index. Location hints grant no authority.
pub struct StudioSymbolIndex {
    pub matches: StudioSearch,
    pub imports: Vec<StudioMatch>,
    pub reused: u32,
    pub snapshot: String,
    pub imports_truncated: bool,
}

/// Returns candidate test paths only, never dispatches a runner.
pub async fn suggest_studio_tests(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
) -> Result<Vec<String>, BridgeError> {
    studio::index::related_tests(handle, project_id, scope).await
}

pub async fn index_studio_symbols(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    directory: String,
    language: String,
    symbol: String,
) -> Result<StudioSymbolIndex, BridgeError> {
    studio::index::query(handle, project_id, scope, directory, language, symbol).await
}

pub async fn search_studio_source(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    directory: String,
    pattern: String,
    query: String,
    case_sensitive: bool,
) -> Result<StudioSearch, BridgeError> {
    studio::source::find(
        handle,
        project_id,
        scope,
        directory,
        pattern,
        query,
        case_sensitive,
    )
    .await
}

pub async fn read_studio_source(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    hit: StudioMatch,
) -> Result<StudioAttachment, BridgeError> {
    studio::source::excerpt(handle, project_id, scope, hit).await
}

pub async fn studio_files(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    pattern: String,
) -> Result<Vec<String>, BridgeError> {
    studio::files(handle, project_id, scope, pattern).await
}
pub async fn studio_attachment(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    path: String,
) -> Result<StudioAttachment, BridgeError> {
    studio::attachment(handle, project_id, scope, path).await
}
/// One approved temporary question. No transcript, draft or tool dispatch.
pub async fn ask_studio_attachment(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    attachment: StudioAttachment,
    request_id: String,
    model_id: String,
    question: String,
) -> Result<String, BridgeError> {
    studio::ask_attachment(
        handle, project_id, scope, attachment, request_id, model_id, question,
    )
    .await
}

/// Exact transient excerpts and UTF-8 byte cost of the user message before the question.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StudioReferencePlan {
    pub files: Vec<StudioAttachment>,
    pub fingerprint: String,
    pub used_bytes: u32,
    pub limit_bytes: u32,
}

pub async fn studio_references(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    paths: Vec<String>,
) -> Result<StudioReferencePlan, BridgeError> {
    studio::references::preview(handle, project_id, scope, paths).await
}

pub async fn ask_studio_references(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    plan: StudioReferencePlan,
    request_id: String,
    model_id: String,
    question: String,
) -> Result<String, BridgeError> {
    studio::references::ask(
        handle,
        project_id,
        scope,
        plan,
        request_id,
        model_id,
        studio::references::Question::Plain(question),
    )
    .await
}

/// Isolated local search over explicitly approved Studio excerpts only.
/// This command never accepts a directory, executable, model URL or write grant.
pub async fn search_studio_references(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    plan: StudioReferencePlan,
    request_id: String,
    model_id: String,
    question: String,
    term: String,
) -> Result<String, BridgeError> {
    studio::references::ask(
        handle,
        project_id,
        scope,
        plan,
        request_id,
        model_id,
        studio::references::Question::Search { question, term },
    )
    .await
}

/// Metadata only. Job inputs and final answers stay in their original session.
#[derive(Debug, Clone)]
pub struct StudioJob {
    pub codex: bool,
    pub id: String,
    pub session: String,
    pub project: String,
    pub title: String,
    pub phase: String,
    pub priority: bool,
    pub after: Option<String>,
    pub model: String,
    pub device: bool,
    pub ordinal: u32,
    pub output_limit: u32,
    pub issue: Option<String>,
    pub preview: Option<String>,
}

/// Volatile preview of an expired, never-dispatched queue entry.
#[derive(serde::Serialize)]
pub struct QueueRenewal {
    pub ticket: String,
    pub expires_unix: String,
    pub id: String,
    pub project: String,
    pub session: String,
    pub revision: String,
    pub title: String,
    pub ordinal: u32,
    pub input: String,
    pub model: String,
    pub destination: String,
    pub device: bool,
    pub codex: bool,
    pub protocol: String,
    pub output_limit: u32,
    pub history: Vec<u32>,
    pub priority: bool,
    pub after: Option<String>,
    pub parent_title: Option<String>,
}

pub async fn review_queue_renewal(handle: String, id: String) -> Result<QueueRenewal, BridgeError> {
    studio::queue::renewal::review(handle, id).await
}
pub async fn discard_queue_renewal(handle: String, ticket: String) -> Result<(), BridgeError> {
    studio::queue::renewal::discard(handle, ticket).await
}
pub async fn approve_queue_renewal(handle: String, ticket: String) -> Result<(), BridgeError> {
    let dispatch = crate::actor::dispatch::control(&handle)?;
    studio::queue::renewal::approve(handle, ticket).await?;
    dispatch.wake_queue();
    Ok(())
}

pub async fn enqueue_studio_job_v3(
    handle: String,
    id: String,
    revision: String,
    model_id: Option<String>,
    device: Option<super::owned_node::OwnedDevice>,
    selection: StudioContext,
    priority: bool,
    after: Option<String>,
    codex: bool,
    network_review: Option<String>,
) -> Result<String, BridgeError> {
    let dispatch = crate::actor::dispatch::control(&handle)?;
    let id = studio::queue::enqueue(
        handle,
        id,
        revision,
        model_id,
        device,
        selection,
        priority,
        after,
        codex,
        network_review,
    )
    .await?;
    dispatch.wake_queue();
    Ok(id)
}
pub async fn studio_jobs(handle: String) -> Result<Vec<StudioJob>, BridgeError> {
    studio::queue::list(handle).await
}
pub async fn control_studio_job(
    handle: String,
    id: String,
    action: String,
) -> Result<(), BridgeError> {
    let dispatch = crate::actor::dispatch::control(&handle)?;
    studio::queue::control(handle, id, action).await?;
    dispatch.wake_queue();
    Ok(())
}
/// Run at most one ready job. The native journal arbitrates concurrent callers.
pub async fn advance_studio_queue(handle: String) -> Result<bool, BridgeError> {
    let control = crate::actor::dispatch::control(&handle)?;
    let state = control.snapshot();
    if state.suspended || state.closed || state.running.is_some() {
        return Ok(false);
    }
    let advanced = studio::queue::advance(handle).await?;
    if advanced {
        control.wake_queue();
    }
    Ok(advanced)
}

#[derive(Clone, Debug)]
pub struct AssistantStep {
    pub tool: String,
    pub query: String,
    pub title: String,
    pub permission: String,
}
#[derive(Clone, Debug)]
pub struct AssistantSource {
    pub kind: String,
    pub query: String,
    pub locator: String,
    pub title: String,
    pub body: String,
    pub digest: String,
    pub local_only: bool,
}

pub async fn plan_studio_actions(
    handle: String,
    scope: StudioToolScope,
    proposal: String,
) -> Result<Vec<AssistantStep>, BridgeError> {
    studio::assistant::plan(handle, scope, proposal).await
}

pub async fn query_studio_sources(
    handle: String,
    scope: StudioToolScope,
    kind: String,
    term: String,
) -> Result<Vec<AssistantSource>, BridgeError> {
    studio::assistant::query(handle, scope, kind, term).await
}

#[derive(Clone, Debug)]
pub struct AssistantStage {
    pub slot: u32,
    pub step: AssistantStep,
    pub phase: String,
    pub proof: Option<String>,
    pub report: Option<String>,
}
#[derive(Clone, Debug)]
pub struct AssistantRun {
    pub id: String,
    pub version: u32,
    pub revision: String,
    pub objective: String,
    pub location: String,
    pub target: String,
    pub budget: u32,
    pub phase: String,
    pub stages: Vec<AssistantStage>,
}
pub async fn studio_assistant_runs(
    handle: String,
    scope: StudioToolScope,
) -> Result<Vec<AssistantRun>, BridgeError> {
    studio::tasks::list(handle, scope).await
}
pub async fn start_studio_assistant(
    handle: String,
    scope: StudioToolScope,
    expected: Option<String>,
    location: String,
    target: String,
    budget: u32,
) -> Result<AssistantRun, BridgeError> {
    studio::tasks::start(handle, scope, expected, location, target, budget).await
}
pub async fn adopt_studio_assistant(
    handle: String,
    scope: StudioToolScope,
    id: String,
    revision: String,
    proposal: String,
) -> Result<AssistantRun, BridgeError> {
    studio::tasks::planned(handle, scope, id, revision, proposal).await
}
pub async fn update_studio_assistant(
    handle: String,
    scope: StudioToolScope,
    id: String,
    revision: String,
    slot: u32,
    command: String,
    proof: Option<String>,
) -> Result<AssistantRun, BridgeError> {
    studio::tasks::step(handle, scope, id, revision, slot, command, proof).await
}
pub async fn analyze_assistant_sales(
    handle: String,
    scope: StudioToolScope,
    tables_json: String,
    reserve: Option<SalesOutput>,
    attempt: String,
) -> Result<StudioSalesAnalysis, BridgeError> {
    studio::sales::analyze(handle, scope, tables_json, reserve, Some(attempt)).await
}

pub async fn studio_assistant_tools(
    handle: String,
    scope: StudioToolScope,
) -> Result<Vec<AssistantStep>, BridgeError> {
    studio::assistant::catalog(handle, scope).await
}
pub async fn run_studio_text_filter(
    handle: String,
    scope: StudioToolScope,
    attempt: String,
    operation: String,
    input: String,
) -> Result<String, BridgeError> {
    studio::filters::run(handle, scope, attempt, operation, input).await
}

pub async fn studio_task_route(
    handle: String,
    scope: StudioToolScope,
    purpose: String,
    action: String,
    expected: Option<String>,
    identity: Option<String>,
) -> Result<Option<String>, BridgeError> {
    studio::routing::rule(handle, scope, purpose, action, expected, identity).await
}
