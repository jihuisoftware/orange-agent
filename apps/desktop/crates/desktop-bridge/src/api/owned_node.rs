//! No method here accepts account credentials or a fallback route.
use super::host::BridgeError;
use crate::host::owned_node as node;

#[derive(Clone, Debug)]
pub struct OwnedDevice {
    pub model_sha256: String,
    pub device: String,
    pub peer: String,
    pub endpoint: String,
    pub backend: String,
    pub state: String,
}
#[derive(Clone, Debug)]
pub struct OwnedReview {
    /// Locally approved policy, independent of the device's pairing address.
    pub path_label: Option<String>,
    pub network_review: Option<String>,
    pub review_id: String,
    pub digest: String,
    pub device: String,
    pub peer: String,
    pub endpoint: String,
    pub backend: String,
    pub model_sha256: String,
    pub expires_unix: String,
    pub question: Option<String>,
    pub output_limit: Option<u32>,
}
#[derive(Clone, Debug)]
pub struct OwnedTask {
    pub pool_model: Option<String>,
    pub id: String,
    pub peer: String,
    pub phase: String,
    pub approval: String,
    pub result: Option<String>,
    pub expires_unix: Option<String>,
}
pub async fn list_owned_devices(handle: String) -> Result<Vec<OwnedDevice>, BridgeError> {
    node::devices(handle).await
}
pub async fn review_owned_model_pair(
    handle: String,
    offer_json: String,
) -> Result<OwnedReview, BridgeError> {
    node::review_pair(handle, offer_json).await
}
pub async fn review_owned_text(
    handle: String,
    peer: String,
    text: String,
) -> Result<OwnedReview, BridgeError> {
    node::review_text(handle, peer, text).await
}
/// Preview a single user-selected excerpt on the chosen paired 9B.
/// No path, document handle, tool permission, or conversation is accepted.
pub async fn review_owned_reading(
    handle: String,
    peer: String,
    question: String,
    excerpt: String,
) -> Result<OwnedReview, BridgeError> {
    node::review_reading(handle, peer, question, excerpt).await
}
pub async fn discard_owned_review(handle: String, review_id: String) -> Result<(), BridgeError> {
    node::discard(handle, review_id).await
}
pub async fn confirm_owned_action(
    handle: String,
    review_id: String,
    digest: String,
) -> Result<(), BridgeError> {
    node::confirm(handle, review_id, digest).await
}
pub async fn inspect_owned_device(
    handle: String,
    peer: String,
) -> Result<OwnedDevice, BridgeError> {
    node::check(handle, peer).await
}
pub async fn revoke_owned_device(handle: String, peer: String) -> Result<(), BridgeError> {
    node::revoke(handle, peer).await
}
pub async fn list_owned_tasks(handle: String, peer: String) -> Result<Vec<OwnedTask>, BridgeError> {
    node::tasks(handle, peer).await
}
pub async fn inspect_owned_task(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedTask, BridgeError> {
    node::task(handle, peer, id, node::Action::Read).await
}
pub async fn cancel_owned_task(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedTask, BridgeError> {
    node::task(handle, peer, id, node::Action::Cancel).await
}
pub async fn forget_owned_task(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedTask, BridgeError> {
    node::task(handle, peer, id, node::Action::Delete).await
}

#[derive(Clone, Debug)]
pub struct OwnedRunStep {
    pub text: String,
    pub previous: bool,
    pub required_text: String,
    pub max_tokens: u32,
    pub delay_seconds: u32,
}
#[derive(Clone, Debug)]
pub struct OwnedRunReview {
    pub id: String,
    pub device: OwnedDevice,
    pub steps: Vec<OwnedRunStep>,
    pub model_sha256: String,
    pub start_unix: String,
    pub deadline_unix: String,
    pub approve_by_unix: String,
    pub fingerprint: String,
    pub approvals: Vec<String>,
}
#[derive(Clone, Debug)]
pub struct OwnedRunWait {
    pub control_revision: u32,
    pub reason: String,
    pub observed_unix: String,
    pub free_mib: Option<u32>,
    pub minimum_mib: Option<u32>,
}
#[derive(Clone, Debug)]
pub struct OwnedRun {
    pub validation: Option<String>,
    pub model_sha256: String,
    pub local_name: Option<String>,
    pub waiting: Option<OwnedRunWait>,
    pub id: String,
    pub peer: String,
    pub fingerprint: String,
    pub state: String,
    pub total: u32,
    pub completed: u32,
    pub deadline_unix: String,
    pub next_unix: Option<String>,
    pub expires_unix: Option<String>,
    pub result: Option<String>,
}

/// Metadata only, from ready pairings in the current host profile.
#[derive(Clone, Debug)]
pub struct OwnedPlanPage {
    pub devices: Vec<PoolMember>,
    pub runs: Vec<OwnedRun>,
    pub active: u32,
    pub attention: u32,
    pub finished: u32,
    pub page: u32,
    pub page_size: u32,
}

pub async fn list_device_plans(
    handle: String,
    peer: Option<String>,
    category: String,
    search: String,
    page: u32,
) -> Result<OwnedPlanPage, BridgeError> {
    node::hub::plans(handle, peer, category, search, page).await
}

pub async fn open_device_plan(
    handle: String,
    peer: String,
    device: String,
    id: String,
    fingerprint: String,
) -> Result<OwnedRun, BridgeError> {
    node::hub::selected(handle, peer, device, id, fingerprint).await
}

/// Private label only. Not part of the node protocol or an execution grant.
pub async fn name_device_plan(
    handle: String,
    peer: String,
    id: String,
    fingerprint: String,
    previous: Option<String>,
    name: String,
) -> Result<(), BridgeError> {
    node::hub::name(handle, peer, id, fingerprint, previous, name).await
}
pub async fn draft_owned_goal(
    handle: String,
    id: String,
    revision: String,
) -> Result<Vec<OwnedRunStep>, BridgeError> {
    node::schedule::draft(handle, id, revision).await
}

/// Authenticated plan profiles. Separate from chat and private pool admission.
pub async fn owned_plan_models(
    handle: String,
    peer: String,
) -> Result<Vec<OwnedDevice>, BridgeError> {
    node::plan_models(handle, peer).await
}
/// Pair both parts of a goal reference so a partial link cannot be serialized.
pub struct OwnedGoalLink {
    pub id: String,
    pub revision: String,
}
pub async fn review_owned_run_v2(
    handle: String,
    peer: String,
    steps: Vec<OwnedRunStep>,
    start_delay: u32,
    window_seconds: u32,
    model_sha256: Option<String>,
    goal: Option<OwnedGoalLink>,
) -> Result<OwnedRunReview, BridgeError> {
    let source = goal.map(|link| (link.id, link.revision));
    node::schedule::review(
        handle,
        peer,
        steps,
        start_delay,
        window_seconds,
        source,
        model_sha256,
    )
    .await
}
pub async fn discard_owned_run(handle: String, id: String) -> Result<(), BridgeError> {
    node::schedule::discard(handle, id).await
}
pub async fn submit_owned_run(
    handle: String,
    id: String,
    approvals: Vec<String>,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::submit(handle, id, approvals).await
}
pub async fn list_owned_runs(handle: String, peer: String) -> Result<Vec<OwnedRun>, BridgeError> {
    node::schedule::list(handle, peer).await
}
/// Read metadata for an already approved plan without fetching the final answer.
pub async fn inspect_owned_run_progress(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::progress(handle, peer, id).await
}
/// Pause or resume only the same reviewed step. Never extends the deadline.
pub async fn set_owned_run_paused(
    handle: String,
    peer: String,
    id: String,
    completed: u32,
    control_revision: u32,
    pause: bool,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::hold(handle, peer, id, completed, control_revision, pause).await
}
pub async fn sync_owned_run(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::act(handle, peer, id, node::Action::Read).await
}
pub async fn cancel_owned_run(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::act(handle, peer, id, node::Action::Cancel).await
}
pub async fn forget_owned_run(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::act(handle, peer, id, node::Action::Delete).await
}

use super::host::HostWorkspaceRef;
#[derive(Debug, Clone)]
pub struct VirtualInput {
    pub path: String,
    pub bytes: u32,
    pub sha256: String,
}
#[derive(Debug, Clone)]
pub struct VirtualProject {
    pub id: String,
    pub peer: String,
    pub workspace_id: String,
    pub permission_version: String,
    pub fingerprint: String,
    pub module_sha256: String,
    pub vm_sha256: Option<String>,
    pub cargo: bool,
    pub test_summary: Option<String>,
    pub start_at: Option<String>,
    pub test_verdict: Option<String>,
    pub test_log: Option<String>,
    pub files: Vec<VirtualInput>,
    pub state: String,
    pub received: u32,
    pub expiry: Option<String>,
    pub approval: Option<String>,
    pub result: Option<String>,
    pub result_sha256: Option<String>,
}
pub async fn find_virtual_inputs(
    handle: String,
    scope: HostWorkspaceRef,
    pattern: String,
) -> Result<Vec<String>, BridgeError> {
    node::project::find(handle, scope, pattern).await
}
pub async fn review_virtual_project(
    handle: String,
    peer: String,
    scope: HostWorkspaceRef,
    paths: Vec<String>,
) -> Result<VirtualProject, BridgeError> {
    node::project::review(handle, peer, scope, paths, None, false, None).await
}
/// Explicitly select a pinned Linux Rust test VM. The first path is the crate root.
pub async fn review_rust_project(
    handle: String,
    peer: String,
    scope: HostWorkspaceRef,
    paths: Vec<String>,
    delay_seconds: u32,
) -> Result<VirtualProject, BridgeError> {
    node::project::review(handle, peer, scope, paths, Some(delay_seconds), false, None).await
}
/// Snapshot supported files under a live grant. Does not contact the node.
pub async fn review_cargo_project(
    handle: String,
    peer: String,
    scope: HostWorkspaceRef,
    delay_seconds: u32,
) -> Result<VirtualProject, BridgeError> {
    node::project::review(
        handle,
        peer,
        scope,
        Vec::new(),
        Some(delay_seconds),
        true,
        None,
    )
    .await
}
/// Preview a goal's already published Cargo inputs. No remote contact yet.
pub async fn review_goal_cargo(
    handle: String,
    scope: HostWorkspaceRef,
    peer: String,
    goal_revision: String,
    delay_seconds: u32,
) -> Result<VirtualProject, BridgeError> {
    #[cfg(target_os = "macos")]
    {
        node::project::review(
            handle,
            peer,
            scope,
            Vec::new(),
            Some(delay_seconds),
            true,
            Some(goal_revision),
        )
        .await
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, scope, peer, goal_revision, delay_seconds);
        Err(crate::host::failure("DESK_UNAVAILABLE"))
    }
}
pub async fn discard_virtual_review(handle: String, id: String) -> Result<(), BridgeError> {
    node::project::discard(handle, id).await
}
pub async fn transfer_virtual_project(
    handle: String,
    id: String,
    approval: String,
) -> Result<VirtualProject, BridgeError> {
    node::project::begin(handle, id, approval).await
}
pub async fn list_virtual_projects(
    handle: String,
    peer: String,
) -> Result<Vec<VirtualProject>, BridgeError> {
    node::project::list(handle, peer).await
}
pub async fn resume_virtual_project(
    handle: String,
    scope: HostWorkspaceRef,
    id: String,
) -> Result<VirtualProject, BridgeError> {
    node::project::act(handle, id, Some(scope), node::project::Action::Resume).await
}
pub async fn execute_virtual_project(
    handle: String,
    scope: HostWorkspaceRef,
    id: String,
    approval: String,
) -> Result<VirtualProject, BridgeError> {
    node::project::act(
        handle,
        id,
        Some(scope),
        node::project::Action::Execute(approval),
    )
    .await
}
pub async fn read_virtual_project(
    handle: String,
    scope: HostWorkspaceRef,
    id: String,
) -> Result<VirtualProject, BridgeError> {
    node::project::act(handle, id, Some(scope), node::project::Action::Read).await
}
pub async fn delete_virtual_project(
    handle: String,
    id: String,
    peer: String,
) -> Result<VirtualProject, BridgeError> {
    node::project::act(handle, id, None, node::project::Action::Delete(peer)).await
}

#[derive(Clone, Debug)]
pub struct PoolMember {
    pub device: OwnedDevice,
    pub included: bool,
    pub label: String,
    pub revision: String,
}

#[derive(Clone, Debug)]
pub struct PoolObservation {
    pub model_sha256: String,
    pub free_mib: Option<u32>,
    pub total_mib: Option<u32>,
    pub minimum_mib: Option<u32>,
    pub peer: String,
    pub revision: String,
    pub state: String,
    pub latency_ms: u32,
    pub observation: String,
    pub expires_unix: Option<String>,
}
pub async fn owned_pool_members(handle: String) -> Result<Vec<PoolMember>, BridgeError> {
    node::pool::members(handle).await
}
pub async fn configure_pool_member(
    handle: String,
    peer: String,
    revision: String,
    included: bool,
    label: String,
) -> Result<(), BridgeError> {
    node::pool::configure(handle, peer, revision, included, label).await
}
/// Single peer, no pool ticket and no prompt. Requires a fresh user action.
pub async fn inspect_owned_readiness(
    handle: String,
    peer: String,
) -> Result<PoolObservation, BridgeError> {
    node::pool::readiness(handle, peer).await
}
pub async fn probe_owned_pool(handle: String) -> Result<Vec<PoolObservation>, BridgeError> {
    node::pool::probe(handle).await
}
pub async fn review_pool_profile(
    handle: String,
    peer: String,
    observation: String,
    model_sha256: String,
    text: String,
    output_limit: u32,
    extension_transfer: Option<String>,
) -> Result<OwnedReview, BridgeError> {
    node::pool::review(
        handle,
        peer,
        observation,
        model_sha256,
        text,
        output_limit,
        extension_transfer,
    )
    .await
}
pub async fn confirm_pool_task(
    handle: String,
    review_id: String,
    digest: String,
) -> Result<OwnedTask, BridgeError> {
    node::pool::confirm(handle, review_id, digest).await
}
pub async fn discard_pool_task(handle: String, review_id: String) -> Result<(), BridgeError> {
    node::pool::discard(handle, review_id).await
}
pub async fn list_pool_tasks(handle: String) -> Result<Vec<OwnedTask>, BridgeError> {
    node::pool::history(handle).await
}

#[derive(Clone)]
pub struct NetworkLink {
    pub peer: String,
    pub request_id: String,
    pub caller: String,
    pub node: Option<String>,
    pub state: String,
    pub coordinator: Option<String>,
    pub relay: Option<String>,
    pub direct_caller: Option<String>,
    pub direct_node: Option<String>,
    pub direct_active: bool,
    pub adaptive_caller: Option<String>,
    pub adaptive_node: Option<String>,
    pub observed_path: Option<String>,
    pub binding_id: Option<String>,
    pub review_digest: Option<String>,
}
pub async fn read_owned_link(
    handle: String,
    peer: String,
) -> Result<Option<NetworkLink>, BridgeError> {
    node::network::current(handle, peer).await
}
pub async fn request_owned_link(
    handle: String,
    peer: String,
    confirmed: bool,
) -> Result<NetworkLink, BridgeError> {
    node::network::enroll(handle, peer, confirmed).await
}
pub async fn refresh_owned_link(handle: String, peer: String) -> Result<NetworkLink, BridgeError> {
    node::network::refresh(handle, peer).await
}
pub async fn activate_reviewed_link_v2(
    handle: String,
    peer: String,
    request_id: String,
    binding_id: String,
    review_digest: String,
    allow_candidate_exchange: bool,
    confirmed: bool,
) -> Result<NetworkLink, BridgeError> {
    node::network::activate(
        handle,
        peer,
        request_id,
        binding_id,
        review_digest,
        allow_candidate_exchange,
        confirmed,
    )
    .await
}
pub async fn select_owned_path(
    handle: String,
    peer: String,
    request_id: String,
    review_digest: String,
    direct: bool,
    confirmed: bool,
) -> Result<NetworkLink, BridgeError> {
    node::network::select_path(handle, peer, request_id, review_digest, direct, confirmed).await
}
pub async fn confirm_owned_withdrawal(
    handle: String,
    peer: String,
    request_id: String,
    receipt: String,
) -> Result<(), BridgeError> {
    node::network::confirm_withdrawal(handle, peer, request_id, receipt).await
}
pub async fn withdraw_owned_link(
    handle: String,
    peer: String,
    request_id: String,
    confirmed: bool,
) -> Result<(), BridgeError> {
    node::network::withdraw(handle, peer, request_id, confirmed).await
}
