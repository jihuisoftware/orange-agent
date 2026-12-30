//! Human management commands. Actor/policy/origin always come from native Host.
use super::host::BridgeError;
#[derive(Debug, Clone)]
pub struct MemoryScopeView {
    pub scope_id: String,
    pub owner: String,
    pub shared: bool,
    pub revision: String,
    pub enabled: bool,
    pub access: String,
    pub can_administer: bool,
    pub session_token: Option<String>,
    pub session_write: bool,
}
#[derive(Debug, Clone)]
pub struct MemoryAccessView {
    pub scope_id: String,
    pub revision: String,
    pub session_token: String,
    pub write: bool,
}
#[derive(Debug, Clone)]
pub struct MemoryScopePage {
    pub scopes: Vec<MemoryScopeView>,
    pub next_cursor: Option<String>,
}
#[derive(Debug, Clone)]
pub struct MemoryMemberView {
    pub principal: String,
    pub access: String,
}
#[derive(Debug, Clone)]
pub struct MemoryMemberPage {
    pub scope_id: String,
    pub revision: String,
    pub members: Vec<MemoryMemberView>,
    pub next_cursor: Option<String>,
}
#[derive(Debug, Clone)]
pub struct MemorySources {
    pub workspace_ids: Vec<String>,
    pub memory_tokens: Vec<String>,
}
#[derive(Debug, Clone)]
pub struct MemorySelection {
    pub scope_id: String,
    pub session_token: String,
    pub sources: MemorySources,
}
#[derive(Debug, Clone)]
pub struct MemorySummary {
    pub entry_id: String,
    pub version: String,
    pub title: String,
    pub enabled: bool,
    pub origin: String,
    pub content_bytes: String,
}
#[derive(Debug, Clone)]
pub struct MemoryPage {
    pub scope_id: String,
    pub entries: Vec<MemorySummary>,
    pub next_cursor: Option<String>,
    pub omitted_unavailable: bool,
    pub scan_limited: bool,
}
#[derive(Debug, Clone)]
pub struct MemoryEntry {
    pub scope_id: String,
    pub entry_id: String,
    pub version: String,
    pub title: String,
    pub content: String,
    pub enabled: bool,
    pub origin: String,
    pub source_actor: String,
    pub source_run: String,
    pub total_bytes: String,
    pub start_byte: String,
    pub next_byte: Option<String>,
}
#[derive(Debug, Clone)]
pub struct MemoryEdit {
    pub request_id: String,
    pub entry_id: String,
    pub expected_version: Option<String>,
    pub delete: bool,
    pub title: Option<String>,
    pub content: Option<String>,
    pub enabled: Option<bool>,
}
#[derive(Debug, Clone)]
pub struct MemoryReview {
    pub draft_id: String,
    pub scope_id: String,
    pub entry_id: String,
    pub expected_version: Option<String>,
    pub approval_digest: String,
    pub source_run: String,
    pub title: Option<String>,
    pub content: Option<String>,
    pub enabled: Option<bool>,
    pub delete: bool,
    pub expires_at: String,
    pub prior: Option<MemoryEntry>,
}
#[derive(Debug, Clone)]
pub struct MemoryOutcome {
    pub draft_id: String,
    pub scope_id: String,
    pub entry_id: String,
    pub digest: String,
    pub state: String,
    pub result_version: Option<String>,
}

pub async fn list_scopes(
    handle: String,
    cursor: Option<String>,
    limit: u16,
) -> Result<MemoryScopePage, BridgeError> {
    crate::host::memory::list_scopes(handle, cursor, limit).await
}
pub async fn create_scope(
    handle: String,
    scope_id: String,
    shared: bool,
) -> Result<MemoryScopeView, BridgeError> {
    crate::host::memory::create_scope(handle, scope_id, shared).await
}
pub async fn authorize_scope(
    handle: String,
    scope_id: String,
    revision: String,
    request_id: String,
    write: bool,
) -> Result<MemoryAccessView, BridgeError> {
    crate::host::memory::authorize_scope(handle, scope_id, revision, request_id, write).await
}
pub async fn suspend_access(handle: String, request_id: String) -> Result<(), BridgeError> {
    crate::host::memory::suspend_access(handle, request_id).await
}
pub async fn set_scope_enabled(
    handle: String,
    scope_id: String,
    revision: String,
    enabled: bool,
) -> Result<MemoryScopeView, BridgeError> {
    crate::host::memory::set_scope_enabled(handle, scope_id, revision, enabled).await
}
pub async fn list_members(
    handle: String,
    scope_id: String,
    revision: String,
    cursor: Option<String>,
    limit: u16,
) -> Result<MemoryMemberPage, BridgeError> {
    crate::host::memory::list_members(handle, scope_id, revision, cursor, limit).await
}
pub async fn set_member(
    handle: String,
    scope_id: String,
    revision: String,
    principal: String,
    access: String,
) -> Result<MemoryScopeView, BridgeError> {
    crate::host::memory::set_member(handle, scope_id, revision, principal, access).await
}
pub async fn list_entries(
    handle: String,
    selection: MemorySelection,
    cursor: Option<String>,
    limit: u16,
    include_disabled: bool,
) -> Result<MemoryPage, BridgeError> {
    crate::host::memory::list_entries(handle, selection, cursor, limit, include_disabled).await
}
pub async fn read_entry(
    handle: String,
    selection: MemorySelection,
    entry_id: String,
    expected_version: Option<String>,
    start_byte: u32,
    max_bytes: u32,
    include_disabled: bool,
) -> Result<MemoryEntry, BridgeError> {
    crate::host::memory::read_entry(
        handle,
        selection,
        entry_id,
        expected_version,
        start_byte,
        max_bytes,
        include_disabled,
    )
    .await
}
pub async fn prepare_edit(
    handle: String,
    selection: MemorySelection,
    edit: MemoryEdit,
) -> Result<MemoryReview, BridgeError> {
    crate::host::memory::prepare_edit(handle, selection, edit).await
}
pub async fn review_edit(
    handle: String,
    selection: MemorySelection,
    draft_id: String,
) -> Result<MemoryReview, BridgeError> {
    crate::host::memory::review_edit(handle, selection, draft_id).await
}
pub async fn approve_edit(
    handle: String,
    selection: MemorySelection,
    draft_id: String,
    approval_digest: String,
) -> Result<MemoryOutcome, BridgeError> {
    crate::host::memory::approve_edit(handle, selection, draft_id, approval_digest).await
}
pub async fn inspect_edit(
    handle: String,
    scope_id: String,
    request_id: String,
) -> Result<Option<MemoryOutcome>, BridgeError> {
    crate::host::memory::inspect_edit(handle, scope_id, request_id).await
}

/// An explicit task permission bounded by the current selection.
#[derive(Debug, Clone)]
pub struct TaskMemoryScope {
    pub scope_id: String,
    pub session_token: String,
    pub write: bool,
}

#[derive(Debug, Clone)]
pub struct TaskMemorySelection {
    pub creation: Option<super::host::RunPermissionSelection>,
    pub editing: Option<super::host::RunPermissionSelection>,
    pub scopes: Vec<TaskMemoryScope>,
    pub sources: MemorySources,
}

pub async fn start_memory_run(
    handle: String,
    workspace: String,
    request_id: String,
    prompt: String,
    selection: TaskMemorySelection,
    interactive: bool,
) -> Result<super::host::AgentRunView, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        rt.block_on(registry.start_memory_run(
            &handle,
            &workspace,
            &request_id,
            &prompt,
            &selection,
            interactive,
        ))
    })
    .await
}

pub async fn restore_run_memory(
    handle: String,
    run_id: String,
    selection: TaskMemorySelection,
) -> Result<super::host::AgentRunView, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        rt.block_on(registry.restore_run_memory(&handle, &run_id, &selection))
    })
    .await
}

#[derive(Debug, Clone)]
pub struct TaskMemoryReview {
    pub operation_id: String,
    pub argument_digest: String,
    pub approval_digest: String,
    pub review_json: String,
    pub sources_json: String,
}

pub async fn preview_run_memory(
    handle: String,
    run_id: String,
    operation_id: String,
) -> Result<TaskMemoryReview, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        rt.block_on(registry.preview_run_memory(&handle, &run_id, &operation_id))
    })
    .await
}

pub async fn approve_run_memory(
    handle: String,
    run_id: String,
    operation_id: String,
    digest: String,
) -> Result<super::host::AgentRunView, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        rt.block_on(registry.approve_run_memory(&handle, &run_id, &operation_id, &digest))
    })
    .await
}

#[derive(Debug, Clone)]
pub struct TaskMemoryRequirement {
    pub scope_id: String,
    pub revision: String,
    pub write: bool,
}

pub async fn run_memory_requirements(
    handle: String,
    run_id: String,
) -> Result<Vec<TaskMemoryRequirement>, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        registry.run_memory_requirements(&handle, &run_id)
    })
    .await
}

pub async fn pending_user_drafts(
    handle: String,
    scope_id: String,
    after: Option<String>,
    limit: u16,
) -> Result<Vec<MemoryOutcome>, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        registry.pending_user_drafts(&handle, &scope_id, after.as_deref(), limit)
    })
    .await
}
pub async fn discard_user_draft(
    handle: String,
    scope_id: String,
    draft_id: String,
    digest: String,
) -> Result<MemoryOutcome, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        registry.discard_user_draft(&handle, &scope_id, &draft_id, &digest)
    })
    .await
}
#[derive(Debug, Clone)]
pub struct UncertainMemoryWrite {
    pub operation_id: String,
    pub outcome: MemoryOutcome,
}
pub async fn uncertain_task_writes(
    handle: String,
    run_id: String,
    after: Option<String>,
    limit: u16,
) -> Result<Vec<UncertainMemoryWrite>, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        registry.uncertain_task_writes(&handle, &run_id, after.as_deref(), limit)
    })
    .await
}
pub async fn reconcile_task_write(
    handle: String,
    run_id: String,
    operation_id: String,
    digest: String,
    applied: bool,
    resume: bool,
) -> Result<(), BridgeError> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        rt.block_on(registry.reconcile_task_write(
            &handle,
            &run_id,
            &operation_id,
            &digest,
            applied,
            resume,
        ))
    })
    .await
}

#[derive(Debug, Clone)]
pub struct RemovalTarget {
    pub scope_id: String,
    pub scope_revision: String,
    pub entry_id: String,
    pub entry_version: String,
}
#[derive(Debug, Clone)]
pub struct OwnerEntry {
    pub entry_id: String,
    pub version: String,
    pub enabled: bool,
}
#[derive(Debug, Clone)]
pub struct RemovalReview {
    pub target: RemovalTarget,
    pub request_id: String,
    pub expires_at: String,
    pub digest: String,
    pub applied: bool,
}

pub async fn owner_inventory(
    handle: String,
    scope: String,
    revision: String,
    after: Option<String>,
    limit: u16,
) -> Result<Vec<OwnerEntry>, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        registry.owner_inventory(&handle, &scope, &revision, after.as_deref(), limit)
    })
    .await
}
pub async fn prepare_removal(
    handle: String,
    request_id: String,
    target: RemovalTarget,
) -> Result<RemovalReview, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        registry.prepare_removal(&handle, &request_id, target)
    })
    .await
}
pub async fn inspect_removal(
    handle: String,
    scope: String,
    request_id: String,
) -> Result<Option<RemovalReview>, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        registry.inspect_removal(&handle, &scope, &request_id)
    })
    .await
}
pub async fn approve_removal(
    handle: String,
    scope: String,
    request_id: String,
    digest: String,
) -> Result<RemovalReview, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        rt.block_on(registry.approve_removal(&handle, &scope, &request_id, &digest))
    })
    .await
}

/// Target versions are snapshots, not grants. The host resolves authority
/// from the current personal profile for every operation.
#[derive(Clone)]
pub struct GoalMemoryTarget {
    pub project_id: String,
    pub project_revision: String,
    pub goal_id: String,
    pub goal_revision: String,
    pub binding: Option<String>,
}
pub struct GoalMemoryCard {
    /// User-selected project binding type, never inferred from private text.
    pub purpose: Option<String>,
    pub target: GoalMemoryTarget,
    pub title: String,
    pub finished: u32,
    pub total: u32,
    pub uncertain: bool,
    pub memory_version: Option<String>,
    pub pinned: bool,
    pub expires_unix: Option<String>,
    pub expired: bool,
    pub changed: bool,
}
#[derive(Clone)]
pub struct MemoryExcerpt {
    pub entry_id: String,
    pub version: String,
    pub start_byte: u32,
    pub text: String,
}

pub async fn list_goal_memory_cards_v3(
    handle: String,
    project_id: String,
    project_revision: String,
    include_unbound: bool,
) -> Result<Vec<GoalMemoryCard>, BridgeError> {
    crate::host::memory::links::cards(handle, project_id, project_revision, include_unbound).await
}
pub async fn bind_goal_memory_v3(
    handle: String,
    target: GoalMemoryTarget,
    selection: MemorySelection,
    excerpt: MemoryExcerpt,
    confirmed: bool,
    pinned: Option<bool>,
    expires_unix: Option<String>,
    purpose: Option<String>,
) -> Result<String, BridgeError> {
    crate::host::memory::links::bind(
        handle,
        target,
        selection,
        excerpt,
        confirmed,
        pinned.unwrap_or(false),
        expires_unix,
        purpose,
    )
    .await
}
pub async fn read_goal_memory(
    handle: String,
    target: GoalMemoryTarget,
    selection: MemorySelection,
) -> Result<MemoryExcerpt, BridgeError> {
    crate::host::memory::links::resolve(handle, target, selection).await
}
pub async fn unlink_goal_memory(
    handle: String,
    target: GoalMemoryTarget,
    confirmed: bool,
) -> Result<(), BridgeError> {
    crate::host::memory::links::unlink(handle, target, confirmed).await
}

/// Read-only, project-local lookup. A selection belongs to this open memory
/// session and cannot be recovered from a saved project or task.
#[derive(Clone)]
pub struct ProjectRecallQuery {
    pub project_id: String,
    pub project_revision: String,
    pub selection: MemorySelection,
    pub question: String,
}

pub struct ProjectRecallHit {
    /// Display matching only. This opaque version cannot authorize a read.
    pub mission_reference: Option<String>,
    pub purpose: Option<String>,
    /// Other distinct, live alternatives. Counts include those outside the display budget.
    pub alternatives: Option<u32>,
    pub target: GoalMemoryTarget,
    pub goal_title: String,
    pub excerpt: MemoryExcerpt,
    pub pinned: bool,
    pub clipped: bool,
    pub receipt: String,
}

pub async fn recall_project_memories_v2(
    handle: String,
    query: ProjectRecallQuery,
) -> Result<Vec<ProjectRecallHit>, BridgeError> {
    crate::host::memory::links::recall::preview(handle, query).await
}

/// Only opaque reviewed selections. Never accepts a model-supplied excerpt,
/// provider URL, role, tool, or authorization to persist model output.
pub async fn ask_codex_with_recall(
    handle: String,
    request_id: String,
    model_id: String,
    protocol: String,
    query: ProjectRecallQuery,
    receipts: Vec<String>,
) -> Result<super::gateway::TextReceipt, BridgeError> {
    crate::host::memory::links::recall::ask(handle, request_id, model_id, protocol, query, receipts)
        .await
}

/// Rebuild a numbered selection from authorized full user declarations.
/// This returns one short-lived preview, never a device dispatch.
pub async fn review_device_recall(
    handle: String,
    peer: String,
    query: ProjectRecallQuery,
    receipts: Vec<String>,
) -> Result<super::owned_node::OwnedReview, BridgeError> {
    crate::host::memory::links::recall::device::preview(handle, peer, query, receipts).await
}

/// Read only the original operation under the same valid selection.
pub async fn inspect_device_recall(
    handle: String,
    peer: String,
    task: String,
    query: ProjectRecallQuery,
    receipts: Vec<String>,
) -> Result<super::owned_node::OwnedTask, BridgeError> {
    crate::host::memory::links::recall::device::inspect(handle, peer, task, query, receipts).await
}
