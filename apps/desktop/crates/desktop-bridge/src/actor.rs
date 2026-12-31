//! One SQLite owner thread. Model waits never hold the public registry mutex;
//! cancellation/revocation is signalled before queued durable work is awaited.
use crate::{
    api::host::{BridgeError, HostView},
    host::{HostRegistry, failure},
};
use orange_agent_runtime::{workspace::WorkspaceGrant, workspaces::WorkspaceRevoker};
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{
        Arc, LazyLock, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::Duration,
};
use tokio::sync::{oneshot, watch};

mod creation;
pub(crate) mod dispatch;
mod schedules;
pub(crate) use schedules::schedule_permit;
#[cfg(target_vendor = "apple")]
mod editing;
#[cfg(target_vendor = "apple")]
mod export_inspection;
#[cfg(target_vendor = "apple")]
mod export_restoration;
#[cfg(target_vendor = "apple")]
mod export_retirement;
pub(crate) mod memory;
#[cfg(target_vendor = "apple")]
pub(crate) use export_restoration::{ExportRestorationSignal, signal_export_restoration_release};
#[cfg(target_vendor = "apple")]
pub(crate) use export_retirement::{ExportRetirementSignal, signal_export_retirement_release};
#[cfg(target_vendor = "apple")]
mod recovery;
#[cfg(target_vendor = "apple")]
pub(crate) use export_inspection::{ExportInspectionSignal, signal_export_inspection_release};
#[cfg(target_vendor = "apple")]
mod retention;
#[cfg(target_vendor = "apple")]
pub(crate) use editing::{signal_editing_release, signal_editing_revoke};
#[cfg(target_vendor = "apple")]
pub(crate) use recovery::{
    RecoveryInspectionSignal, RecoveryWriteSignal, signal_recovery_inspection_release,
    signal_recovery_write_release,
};
#[cfg(target_vendor = "apple")]
pub(crate) use retention::{
    ExportSignal, RetentionSignal, signal_export_release, signal_retention_release,
};
#[cfg(target_vendor = "apple")]
pub(crate) struct EditingSignal {
    pub workspace: String,
    pub version: String,
    pub token: String,
    pub grant: orange_agent_runtime::workspace::patch::authority::EditFileGrant,
    pub revoker: orange_agent_runtime::workspace::patch::authority::EditRevoker,
    pub available: Arc<AtomicBool>,
}
#[cfg(target_vendor = "apple")]
impl EditingSignal {
    fn suspend(&self) {
        self.available.store(false, Ordering::Release);
        self.grant.request_revoke();
    }
}

pub(crate) use creation::{signal_creation_release, signal_creation_revoke};
pub(crate) struct CreationSignal {
    pub workspace: String,
    pub version: String,
    pub token: String,
    pub grant: orange_agent_runtime::workspace::creation::CreateFileGrant,
    pub revoker: orange_agent_runtime::workspace::creation::CreationRevoker,
    pub available: Arc<AtomicBool>,
}
impl CreationSignal {
    fn suspend(&self) {
        self.available.store(false, Ordering::Release);
        self.grant.request_revoke();
    }
}
#[derive(Clone)]
pub(crate) struct RunControls {
    pub input: Arc<orange_agent_runtime::engine::input_queue::InputSender>,
    pub pause: Arc<orange_agent_runtime::engine::pause::PauseSender>,
}
pub(crate) struct RunSignal {
    pub controls: Option<RunControls>,
    pub thread_id: orange_protocol::agent_host::ThreadId,
    pub memories: Vec<orange_agent_runtime::memory::MemoryGrant>,
    pub creation_id: Option<String>,
    pub editing_id: Option<String>,
    #[cfg(target_vendor = "apple")]
    pub editing_grant: Option<orange_agent_runtime::workspace::patch::authority::EditFileGrant>,
    pub workspace: String,
    pub cancel: watch::Sender<bool>,
    pub grant: WorkspaceGrant,
}
pub(crate) struct WorkspaceSignal {
    pub version: String,
    pub session_token: String,
    pub revoker: WorkspaceRevoker,
    pub grant: WorkspaceGrant,
}
#[derive(Clone, PartialEq, Eq)]
pub(crate) enum ModelTransferSource {
    SelectedFile(String),
    PinnedDownload,
}

#[derive(Default)]
pub(crate) struct Signals {
    pub vision: Option<(String, watch::Sender<bool>)>,
    pub chat: Option<(String, watch::Sender<bool>)>,
    pub mission: Option<MissionFlight>,
    pub live_chat: Option<LiveChat>,
    pub live_external: Option<LiveChat>,
    pub background: HashMap<String, (watch::Sender<bool>, LiveChat)>,
    pub loopback: Option<(String, watch::Sender<bool>)>,
    pub txt: Option<(String, watch::Sender<bool>)>,
    pub workflow: Option<(String, watch::Sender<bool>)>,
    schedules: HashMap<(String, String), schedules::ScheduleControl>,
    pub workspaces: HashMap<String, WorkspaceSignal>,
    pub runs: HashMap<String, RunSignal>,
    pub closed_selections: HashSet<String>,
    pub creations: HashMap<String, CreationSignal>,
    pub memories: HashMap<String, memory::MemorySignal>,
    pub closed_memory_selections: HashSet<String>,
    pub closed_creation_selections: HashSet<String>,
    #[cfg(target_vendor = "apple")]
    pub editings: HashMap<String, EditingSignal>,
    #[cfg(target_vendor = "apple")]
    pub closed_editing_selections: HashSet<String>,
    #[cfg(target_vendor = "apple")]
    pub recovery_inspections: HashMap<String, RecoveryInspectionSignal>,
    #[cfg(target_vendor = "apple")]
    pub recovery_writes: HashMap<String, RecoveryWriteSignal>,
    #[cfg(target_vendor = "apple")]
    pub retentions: HashMap<String, RetentionSignal>,
    #[cfg(target_vendor = "apple")]
    pub exports: HashMap<String, ExportSignal>,
    #[cfg(target_vendor = "apple")]
    pub export_checks: HashMap<String, ExportInspectionSignal>,
    #[cfg(target_vendor = "apple")]
    pub export_retirements: HashMap<String, ExportRetirementSignal>,
    #[cfg(target_vendor = "apple")]
    pub export_restorations: HashMap<String, ExportRestorationSignal>,
    #[cfg(target_vendor = "apple")]
    pub closed_recovery_selections: HashSet<String>,
    #[cfg(target_vendor = "apple")]
    pub recovery_epochs: HashMap<String, u64>,
    pub service: Option<crate::service::Client>,
    pub imports: HashMap<String, (ModelTransferSource, watch::Sender<bool>)>,
    pub closed_imports: HashSet<String>,
}
impl Signals {
    pub(crate) fn model_reserved(&self) -> bool {
        self.chat.is_some()
            || self.mission.is_some()
            || !self.background.is_empty()
            || self.txt.is_some()
            || self.workflow.is_some()
            || !self.schedules.is_empty()
            || self
                .vision
                .as_ref()
                .is_some_and(|(_, c)| c.receiver_count() > 0)
    }
    pub fn stop_all(&self) {
        for (stop, _) in self.background.values() {
            stop.send_replace(true);
        }
        if let Some((_, stop)) = &self.vision {
            stop.send_replace(true);
        }
        if let Some((_, stop)) = &self.loopback {
            stop.send_replace(true);
        }
        if let Some((_, stop)) = &self.chat {
            stop.send_replace(true);
        }
        if let Some((_, stop)) = &self.workflow {
            stop.send_replace(true);
        }
        if let Some((_, stop)) = &self.txt {
            stop.send_replace(true);
        }
        for memory in self.memories.values() {
            memory.suspend();
        }
        #[cfg(target_vendor = "apple")]
        for scope in self.export_restorations.values() {
            scope.suspend();
        }
        #[cfg(target_vendor = "apple")]
        for scope in self.export_retirements.values() {
            scope.suspend();
        }
        #[cfg(target_vendor = "apple")]
        for scope in self.export_checks.values() {
            scope.suspend();
        }
        #[cfg(target_vendor = "apple")]
        for scope in self.exports.values() {
            scope.suspend();
        }
        #[cfg(target_vendor = "apple")]
        for scope in self.retentions.values() {
            scope.suspend();
        }
        #[cfg(target_vendor = "apple")]
        for scope in self.recovery_inspections.values() {
            scope.suspend();
        }
        #[cfg(target_vendor = "apple")]
        for scope in self.recovery_writes.values() {
            scope.suspend();
        }
        if let Some(service) = &self.service {
            service.close();
        }
        for (_, cancel) in self.imports.values() {
            cancel.send_replace(true);
        }
        #[cfg(target_vendor = "apple")]
        for edit in self.editings.values() {
            edit.suspend();
        }
        for creation in self.creations.values() {
            creation.suspend();
        }
        for workspace in self.workspaces.values() {
            workspace.revoker.request_revoke();
        }
        for run in self.runs.values() {
            #[cfg(target_vendor = "apple")]
            if let Some(edit) = &run.editing_grant {
                edit.request_revoke();
            }
            run.cancel.send_replace(true);
        }
    }
}
pub(crate) fn import_signal(
    handle: &str,
    id: &str,
    path: &str,
) -> Result<watch::Receiver<bool>, BridgeError> {
    transfer_signal(
        handle,
        id,
        ModelTransferSource::SelectedFile(path.to_owned()),
    )
}
pub(crate) fn download_signal(
    handle: &str,
    id: &str,
) -> Result<watch::Receiver<bool>, BridgeError> {
    transfer_signal(handle, id, ModelTransferSource::PinnedDownload)
}
fn transfer_signal(
    handle: &str,
    id: &str,
    source: ModelTransferSource,
) -> Result<watch::Receiver<bool>, BridgeError> {
    if !orange_protocol::valid_id(id) {
        return Err(failure("INVALID_MODEL_REQUEST"));
    }
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let mut controls = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    if controls.closed_imports.contains(id) {
        return Err(failure(
            if matches!(source, ModelTransferSource::PinnedDownload) {
                "MODEL_DOWNLOAD_CANCELLED"
            } else {
                "MODEL_IMPORT_CLOSED"
            },
        ));
    }
    if controls.imports.len() >= 256 && !controls.imports.contains_key(id) {
        return Err(failure("MODEL_COMMAND_LIMIT"));
    }
    let entry = controls
        .imports
        .entry(id.into())
        .or_insert_with(|| (source.clone(), watch::channel(false).0));
    if entry.0 != source {
        return Err(failure("MODEL_IMPORT_CONFLICT"));
    }
    Ok(entry.1.subscribe())
}
pub(crate) fn close_import_signal(
    handle: &str,
    id: &str,
    download: bool,
) -> Result<(), BridgeError> {
    if !orange_protocol::valid_id(id) {
        return Err(failure("INVALID_MODEL_REQUEST"));
    }
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let mut controls = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    if controls.imports.get(id).is_some_and(|(source, _)| {
        matches!(source, ModelTransferSource::PinnedDownload) != download
    }) {
        return Err(failure("MODEL_IMPORT_CONFLICT"));
    }
    if controls.closed_imports.len() >= 8192 && !controls.closed_imports.contains(id) {
        return Err(failure("MODEL_COMMAND_LIMIT"));
    }
    controls.closed_imports.insert(id.into());
    if let Some((_, cancel)) = controls.imports.get(id) {
        cancel.send_replace(true);
    }
    Ok(())
}
pub(crate) fn stop_model_signal(handle: &str, instance: &str) -> Result<(), BridgeError> {
    let (service, runs) = {
        let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
        let session = registry
            .as_ref()
            .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
            .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
        let controls = session
            .signals
            .lock()
            .map_err(|_| failure("HOST_INTERNAL"))?;
        (
            controls
                .service
                .clone()
                .ok_or_else(|| failure("MODEL_SERVICE_NOT_CONFIGURED"))?,
            controls
                .runs
                .values()
                .map(|run| run.cancel.clone())
                .collect::<Vec<_>>(),
        )
    };
    service.signal_stop(instance)?;
    for cancel in runs {
        cancel.send_replace(true);
    }
    Ok(())
}
pub(crate) fn model_service(handle: &str) -> Result<crate::service::Client, BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?
        .service
        .clone()
        .ok_or_else(|| failure("MODEL_SERVICE_NOT_CONFIGURED"))
}
type Task = Box<dyn FnOnce(&mut HostRegistry, &tokio::runtime::Runtime) + Send>;
struct Session {
    dispatch: orange_agent_host::scheduler::Control,
    root: PathBuf,
    view: HostView,
    queue: mpsc::SyncSender<Task>,
    signals: Arc<Mutex<Signals>>,
    closed: Arc<AtomicBool>,
}
static SESSION: LazyLock<Mutex<Option<Session>>> = LazyLock::new(|| Mutex::new(None));
struct WorkerLifetime {
    closed: Arc<AtomicBool>,
    signals: Arc<Mutex<Signals>>,
}
impl Drop for WorkerLifetime {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::Release);
        if let Ok(signals) = self.signals.lock() {
            signals.stop_all();
        }
    }
}

pub(crate) fn initialize(path: &Path) -> Result<HostView, BridgeError> {
    let mut registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    if registry
        .as_ref()
        .is_some_and(|session| session.closed.load(Ordering::Acquire))
    {
        registry.take();
    }
    if let Some(session) = registry.as_ref() {
        if path.canonicalize().ok().as_ref() != Some(&session.root) {
            return Err(failure("HOST_CONTEXT_CHANGED"));
        }
        return Ok(session.view.clone());
    }
    let (queue, receiver) = mpsc::sync_channel::<Task>(32);
    let (initial, ready) = mpsc::sync_channel(1);
    let signals = Arc::new(Mutex::new(Signals::default()));
    let closed = Arc::new(AtomicBool::new(false));
    let owned_path = path.to_owned();
    let dispatch = orange_agent_host::scheduler::Control::default();
    let pump = dispatch.clone();
    let worker_signals = signals.clone();
    let worker_closed = closed.clone();
    std::thread::Builder::new()
        .name("orange-local-host".into())
        .spawn(move || {
            let _lifetime = WorkerLifetime {
                closed: worker_closed.clone(),
                signals: worker_signals.clone(),
            };
            // HostRegistry and its Journal still belong exclusively to this
            // named actor thread. Runtime workers service I/O and revocation
            // while an approved editor enters its bounded blocking lane.
            let runtime = match tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
            {
                Ok(runtime) => runtime,
                Err(_) => {
                    let _ = initial.send(Err(failure("HOST_RUNTIME_UNAVAILABLE")));
                    return;
                }
            };
            let mut host = HostRegistry::with_signals(worker_signals);
            let view = match host.initialize(&owned_path) {
                Ok(view) => view,
                Err(error) => {
                    let _ = initial.send(Err(error));
                    return;
                }
            };
            let scheduler = orange_agent_host::scheduler::Scheduler::new(
                dispatch::Desktop(view.handle.clone()),
                pump.clone(),
            );
            let worker = runtime.spawn(scheduler.run());
            if initial.send(Ok(view)).is_err() {
                return;
            }
            while let Ok(task) = receiver.recv() {
                if worker_closed.load(Ordering::Acquire) {
                    break;
                }
                task(&mut host, &runtime);
            }
            pump.close();
            worker.abort();
            drop(host);
            runtime.shutdown_timeout(Duration::from_secs(1));
        })
        .map_err(|_| failure("HOST_RUNTIME_UNAVAILABLE"))?;
    let view = match ready.recv_timeout(Duration::from_secs(10)) {
        Ok(result) => result?,
        Err(_) => {
            closed.store(true, Ordering::Release);
            return Err(failure("HOST_STARTUP_UNCONFIRMED"));
        }
    };
    let root = path
        .canonicalize()
        .map_err(|_| failure("STORAGE_UNAVAILABLE"))?;
    *registry = Some(Session {
        dispatch: dispatch.clone(),
        root,
        view: view.clone(),
        queue,
        signals,
        closed,
    });
    drop(registry);
    dispatch.wake_queue();
    Ok(view)
}
pub(crate) fn inspect(handle: &str) -> Result<HostView, BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    Ok(session.view.clone())
}
pub(crate) fn close(handle: &str) -> Result<(), BridgeError> {
    let mut registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    if !registry.as_ref().is_some_and(|s| s.view.handle == handle) {
        return Err(failure("STALE_HOST_HANDLE"));
    }
    if let Some(session) = registry.take() {
        session.dispatch.close();
        session.closed.store(true, Ordering::Release);
        session
            .signals
            .lock()
            .map_err(|_| failure("HOST_INTERNAL"))?
            .stop_all();
        // Dropping the only stored sender wakes an idle owner. Running work sees
        // its cancellation signal; no resource-release claim is made here.
    }
    Ok(())
}
pub(crate) async fn call<T, F>(handle: String, operation: F) -> Result<T, BridgeError>
where
    T: Send + 'static,
    F: FnOnce(&mut HostRegistry, &tokio::runtime::Runtime) -> Result<T, BridgeError>
        + Send
        + 'static,
{
    let (queue, closed) = {
        let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
        let session = registry
            .as_ref()
            .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
            .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
        (session.queue.clone(), session.closed.clone())
    };
    let (reply, response) = oneshot::channel();
    let guard = closed.clone();
    queue
        .try_send(Box::new(move |host, runtime| {
            let result = if guard.load(Ordering::Acquire) {
                Err(failure("STALE_HOST_HANDLE"))
            } else {
                operation(host, runtime)
            };
            let _ = reply.send(result);
        }))
        .map_err(|e| match e {
            mpsc::TrySendError::Full(_) => failure("HOST_BUSY"),
            mpsc::TrySendError::Disconnected(_) => failure("HOST_UNAVAILABLE"),
        })?;
    drop(queue);
    let result = response.await.map_err(|_| failure("HOST_UNAVAILABLE"));
    if closed.load(Ordering::Acquire) {
        return Err(failure("STALE_HOST_HANDLE"));
    }
    result?
}
/// Return an already-issued sender without waiting for the model's actor turn.
pub(crate) fn session_controls(
    handle: &str,
    scope: &crate::api::host::HostWorkspaceRef,
    target: &orange_protocol::agent_host::RunRef,
) -> Result<Option<RunControls>, BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    let ws = signals.workspaces.get(&scope.workspace_id).filter(|w| {
        w.version == scope.permission_version
            && w.session_token == scope.session_token
            && !w.grant.is_revoked()
    });
    if ws.is_none() {
        return Err(failure("WORKSPACE_SESSION_ACCESS_REQUIRED"));
    }
    let Some(run) = signals.runs.get(target.run_id.as_str()) else {
        return Ok(None);
    };
    if run.thread_id != target.thread_id
        || run.workspace != scope.workspace_id
        || run.grant.is_revoked()
    {
        return Err(failure("WORKSPACE_SESSION_ACCESS_REQUIRED"));
    }
    Ok(run.controls.clone())
}
pub(crate) fn cancel_workflow(handle: &str, request: &str) -> Result<(), BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle)
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    if let Some((id, stop)) = &signals.workflow
        && id == request
    {
        stop.send_replace(true);
        Ok(())
    } else {
        Err(failure("WORKFLOW_STALE"))
    }
}

pub(crate) struct LiveChat {
    pub request: String,
    pub receiver: watch::Receiver<String>,
    pub grant: Option<WorkspaceGrant>,
}

impl Signals {
    fn visible_chat(&self, request: &str) -> Option<String> {
        let ((id, stop), live) = if self.loopback.as_ref().is_some_and(|(id, _)| id == request) {
            (self.loopback.as_ref()?, self.live_external.as_ref()?)
        } else {
            (self.chat.as_ref()?, self.live_chat.as_ref()?)
        };
        if request != id
            || live.request != request
            || *stop.borrow()
            || live.grant.as_ref().is_some_and(WorkspaceGrant::is_revoked)
        {
            return None;
        }
        let text = live.receiver.borrow();
        (!text.is_empty()).then(|| text.clone())
    }
}

// Do not queue this read behind the inference that owns the SQLite actor.
pub(crate) fn studio_preview(handle: &str, request: &str) -> Result<Option<String>, BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    Ok(signals.visible_chat(request))
}

pub(crate) struct MissionFlight {
    pub mission: String,
    pub expected: String,
    pub claimed: String,
    pub request: String,
}

impl Signals {
    fn interrupt_mission(&self, id: &str, revision: &str) -> Option<String> {
        let active = self.mission.as_ref()?;
        let (request, stop) = self.chat.as_ref()?;
        if active.mission != id || active.expected != revision || request != &active.request {
            return None;
        }
        stop.send_replace(true);
        Some(active.claimed.clone())
    }
}

/// Request cancellation outside the serialized journal actor so the current
/// model turn can stop before the cancellation record reaches the queue.
pub(crate) fn cancel_mission(
    handle: &str,
    id: &str,
    rev: &str,
) -> Result<Option<String>, BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    Ok(signals.interrupt_mission(id, rev))
}

pub(crate) fn cancel_chat(handle: &str, request: &str) -> Result<(), BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle)
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    if let Some((id, stop)) = &signals.chat
        && id == request
    {
        stop.send_replace(true);
        Ok(())
    } else {
        Err(failure("CHAT_STALE"))
    }
}

pub(crate) fn cancel_txt(handle: &str, request: &str) -> Result<(), BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle)
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    if let Some((id, stop)) = &signals.txt
        && id == request
    {
        stop.send_replace(true);
        Ok(())
    } else {
        Err(failure("TXT_REVIEW_STALE"))
    }
}

pub(crate) fn signal_cancel(handle: &str, run: &str) -> Result<(), BridgeError> {
    signal_thread_cancel(handle, run, None)
}
pub(crate) fn signal_thread_cancel(
    handle: &str,
    run: &str,
    expected_thread: Option<&orange_protocol::agent_host::ThreadId>,
) -> Result<(), BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle)
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    if let Some(run) = signals.runs.get(run) {
        if expected_thread.is_some_and(|t| t != &run.thread_id) {
            return Ok(());
        }
        for memory in &run.memories {
            memory.request_revoke();
        }
        #[cfg(target_vendor = "apple")]
        if let Some(edit) = &run.editing_grant {
            edit.request_revoke();
        }
        run.cancel.send_replace(true);
    }
    Ok(())
}
pub(crate) fn signal_revoke(
    handle: &str,
    workspace: &str,
    version: &str,
) -> Result<(), BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle)
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let mut signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    #[cfg(target_vendor = "apple")]
    if signals.retentions.values().any(|scope| {
        scope.workspace == workspace
            && scope.available.load(Ordering::Acquire)
            && scope.workspace_version != version
    }) {
        return Err(failure("WORKSPACE_CONFLICT"));
    }
    #[cfg(target_vendor = "apple")]
    if signals.recovery_inspections.values().any(|scope| {
        scope.workspace == workspace
            && scope.available.load(Ordering::Acquire)
            && scope.workspace_version != version
    }) {
        return Err(failure("WORKSPACE_CONFLICT"));
    }
    if let Some(current) = signals.workspaces.get(workspace) {
        if current.version != version {
            return Err(failure("WORKSPACE_CONFLICT"));
        }
        current.revoker.request_revoke();
        #[cfg(target_vendor = "apple")]
        for edit in signals
            .editings
            .values()
            .filter(|e| e.workspace == workspace)
        {
            edit.suspend();
        }
        for creation in signals
            .creations
            .values()
            .filter(|c| c.workspace == workspace)
        {
            creation.suspend();
        }
        for run in signals
            .runs
            .values()
            .filter(|run| run.workspace == workspace)
        {
            #[cfg(target_vendor = "apple")]
            if let Some(edit) = &run.editing_grant {
                edit.request_revoke();
            }
            run.cancel.send_replace(true);
        }
    }
    #[cfg(target_vendor = "apple")]
    signals.stop_recovery_workspace(workspace);
    Ok(())
}
pub(crate) fn signal_suspend(
    handle: &str,
    workspace: &str,
    session_token: &str,
) -> Result<(), BridgeError> {
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let mut signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    if let Some(current) = signals.workspaces.get(workspace) {
        if current.session_token != session_token {
            return Err(failure("WORKSPACE_SESSION_CHANGED"));
        }
        current.grant.request_revoke();
        #[cfg(target_vendor = "apple")]
        for edit in signals
            .editings
            .values()
            .filter(|e| e.workspace == workspace)
        {
            edit.suspend();
        }
        for creation in signals
            .creations
            .values()
            .filter(|c| c.workspace == workspace)
        {
            creation.suspend();
        }
        for run in signals
            .runs
            .values()
            .filter(|run| run.workspace == workspace)
        {
            run.grant.request_revoke();
            #[cfg(target_vendor = "apple")]
            if let Some(edit) = &run.editing_grant {
                edit.request_revoke();
            }
            run.cancel.send_replace(true);
        }
        signals.closed_selections.insert(session_token.into());
        #[cfg(target_vendor = "apple")]
        signals.stop_recovery_workspace(workspace);
    }
    Ok(())
}
/// The native selection ID is known before authorization is dispatched, so a
/// lost reply cannot leave process access behind after its OS scope is released.
pub(crate) fn signal_release_selection(
    handle: &str,
    request: &str,
) -> Result<Option<String>, BridgeError> {
    if !orange_protocol::valid_id(request) {
        return Err(failure("INVALID_WORKSPACE_REQUEST"));
    }
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let session = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    let mut signals = session
        .signals
        .lock()
        .map_err(|_| failure("HOST_INTERNAL"))?;
    let workspace = signals
        .workspaces
        .iter()
        .find(|(_, value)| value.session_token == request)
        .map(|(id, _)| id.clone());
    // At the limit, all new authorizations fail before publication. Existing
    // active scopes (at most32) must still be allowed to close.
    if signals.closed_selections.len() < 8192 || workspace.is_some() {
        signals.closed_selections.insert(request.into());
    }
    if let Some(id) = &workspace {
        if let Some(current) = signals.workspaces.get(id) {
            current.grant.request_revoke();
        }
        #[cfg(target_vendor = "apple")]
        for edit in signals.editings.values().filter(|e| &e.workspace == id) {
            edit.suspend();
        }
        for creation in signals.creations.values().filter(|c| &c.workspace == id) {
            creation.suspend();
        }
        for run in signals.runs.values().filter(|run| &run.workspace == id) {
            run.grant.request_revoke();
            #[cfg(target_vendor = "apple")]
            if let Some(edit) = &run.editing_grant {
                edit.request_revoke();
            }
            run.cancel.send_replace(true);
        }
    }
    #[cfg(target_vendor = "apple")]
    if let Some(workspace) = &workspace {
        signals.stop_recovery_workspace(workspace);
    }
    Ok(workspace)
}

#[cfg(test)]
mod live_chat_tests {
    use super::*;
    #[test]
    fn interrupt_is_scoped_to_exact_mission_revision_and_request() {
        let (stop, rx) = watch::channel(false);
        let mut state = Signals {
            chat: Some(("other".into(), stop.clone())),
            mission: Some(MissionFlight {
                mission: "id".into(),
                expected: "before".into(),
                claimed: "after".into(),
                request: "turn".into(),
            }),
            ..Signals::default()
        };
        assert_eq!(state.interrupt_mission("id", "before"), None);
        state.chat = Some(("turn".into(), stop));
        assert_eq!(state.interrupt_mission("another", "before"), None);
        assert_eq!(state.interrupt_mission("id", "stale"), None);
        assert!(!*rx.borrow());
        assert_eq!(
            state.interrupt_mission("id", "before").as_deref(),
            Some("after")
        );
        assert!(*rx.borrow());
    }
    #[test]
    fn only_current_uncancelled_ticket_can_read_a_preview() {
        let (stop, _) = watch::channel(false);
        let (tx, rx) = watch::channel(String::new());
        let mut state = Signals {
            chat: Some(("turn".into(), stop.clone())),
            live_chat: Some(LiveChat {
                request: "turn".into(),
                receiver: rx,
                grant: None,
            }),
            ..Default::default()
        };
        assert!(state.visible_chat("turn").is_none());
        tx.send_replace("草稿".into());
        assert!(state.visible_chat("other").is_none());
        assert_eq!(state.visible_chat("turn").as_deref(), Some("草稿"));
        stop.send_replace(true);
        assert!(state.visible_chat("turn").is_none());
        state.chat = None;
        assert!(state.visible_chat("turn").is_none());
    }
}
