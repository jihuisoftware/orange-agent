mod guard;
mod handoff;
mod link;
mod operator;
mod pool;
mod schedule;
mod workspace;
use super::{
    Config, Error, Result, now,
    resources::{Permit, Slot},
    store::Store,
    wire::*,
};
use axum::{
    Json, Router,
    extract::{DefaultBodyLimit, Path as Route, State},
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
    routing::{get, post},
};
pub use guard::inference_guard;
pub use operator::control;
use orange_model_runtime::{
    GenerateRequest, Message, Role,
    supervisor::{ManagedCpuModel, ProcessError},
};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Write},
    net::SocketAddr,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::Duration,
};
use tokio::{
    net::{TcpListener, TcpStream},
    sync::watch,
    time::timeout,
};
use tokio_rustls::{
    TlsAcceptor,
    rustls::{ServerConfig, pki_types::PrivatePkcs8KeyDer},
    server::TlsStream,
};

struct Listener(TcpListener, TlsAcceptor);
impl axum::serve::Listener for Listener {
    type Io = TlsStream<TcpStream>;
    type Addr = SocketAddr;
    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        loop {
            match self.0.accept().await {
                Ok((stream, addr)) => {
                    if let Ok(Ok(tls)) =
                        timeout(Duration::from_secs(3), self.1.accept(stream)).await
                    {
                        return (tls, addr);
                    }
                }
                Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
            }
        }
    }
    fn local_addr(&self) -> io::Result<SocketAddr> {
        self.0.local_addr()
    }
}
struct Active {
    preview: Option<watch::Receiver<String>>,
    scheduled: bool,
    peer: String,
    id: String,
    cancel: watch::Sender<bool>,
}
struct StudioModel {
    config: Config,
    engine: guard::Engine,
    slot: Arc<tokio::sync::Mutex<Slot>>,
}

fn nine_opt_in(marker: &Path) -> Result<bool> {
    let meta = match marker.symlink_metadata() {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e.into()),
    };
    if !meta.is_file()
        || meta.nlink() != 1
        || meta.mode() & 0o077 != 0
        || meta.uid() != rustix::process::geteuid().as_raw()
        || meta.len() != 64
        || fs::read_to_string(marker)? != QWEN35_9B
    {
        return Err(Error::Config);
    }
    Ok(true)
}

// A second model is enabled only by the node owner. Do not accept paths,
// memory requirements or runner options supplied by a paired client.
async fn studio_model(root: &Path, primary: &Config) -> Result<Option<StudioModel>> {
    use std::os::unix::fs::DirBuilderExt;
    if !nine_opt_in(&root.join("studio-9b.enabled"))? {
        return Ok(None);
    }
    if primary.model_id != super::PersonalModel::Half {
        return Err(Error::Config);
    }
    let mut config = primary.clone();

    config.model_id = super::PersonalModel::Nine;
    config.model =
        Path::new("/var/snap/ollama/common/models/blobs").join(format!("sha256-{QWEN35_9B}"));
    let gpu = config.nvidia.as_mut().ok_or(Error::Config)?;
    gpu.min_free_mib = gpu.min_free_mib.max(config.model_id.spec().3);
    config.validate_model()?;
    let profile = config.profile();
    tokio::task::spawn_blocking(move || profile.verify_artifacts())
        .await
        .map_err(|_| Error::Config)?
        .map_err(|_| Error::Config)?;
    let dir = root.join("studio9");
    let engine = dir.join("engine");
    for path in [&dir, &engine] {
        if !path.try_exists()? {
            fs::DirBuilder::new().mode(0o700).create(path)?;
        }
        let m = path.symlink_metadata()?;
        if !m.is_dir() || m.uid() != rustix::process::geteuid().as_raw() || m.mode() & 0o077 != 0 {
            return Err(Error::Config);
        }
    }
    let owner = private(&dir.join("node.lock"))?;
    owner.try_lock().map_err(|_| Error::Busy)?;
    let slot = Slot::open(&dir, &engine, &config)
        .await
        .map_err(|_| Error::Busy)?;
    Ok(Some(StudioModel {
        config,
        engine: guard::Engine::new(engine, owner),
        slot: Arc::new(tokio::sync::Mutex::new(slot)),
    }))
}

struct Node {
    network_totals: link::PathTotals,
    network_window: i64,
    monitor_links: bool,
    studio: Option<StudioModel>,
    store: Store,
    tickets: pool::Tickets,
    waiting: Option<schedule::Blocked>,
    pool_enabled: bool,
    pool_nine: bool,
    active: Option<Active>,
    workspace: Option<Active>,
    workspace_enabled: bool,
    rust_vm: Option<super::rust_vm::Profile>,
    cargo_vm: Option<super::rust_vm::Profile>,
    quarantined: bool,
    closing: bool,
    config: Config,
    engine: guard::Engine,
    offer: PathBuf,
    endpoint: String,
    certificate: String,
    slot: Arc<tokio::sync::Mutex<Slot>>,
}
#[derive(Clone)]
struct Shared(Arc<Mutex<Node>>);
impl Shared {
    fn lock(&self) -> Result<MutexGuard<'_, Node>> {
        self.0.lock().map_err(|_| Error::Busy)
    }
}
impl IntoResponse for Error {
    fn into_response(self) -> Response {
        let (status, reason) = match self {
            Error::Config => (StatusCode::BAD_REQUEST, "INVALID"),
            Error::Denied => (StatusCode::FORBIDDEN, "DENIED"),
            Error::Missing => (StatusCode::NOT_FOUND, "NOT_FOUND"),
            Error::Conflict => (StatusCode::CONFLICT, "CONFLICT"),
            Error::Busy => (StatusCode::SERVICE_UNAVAILABLE, "NOT_AVAILABLE"),
            _ => (StatusCode::INTERNAL_SERVER_ERROR, "STATE_UNKNOWN"),
        };
        (status, reason).into_response()
    }
}
impl Node {
    fn peer(&self, h: &HeaderMap) -> Result<String> {
        let mut values = h.get_all(header::AUTHORIZATION).iter();
        let raw = values
            .next()
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.strip_prefix("Bearer "))
            .ok_or(Error::Denied)?;
        if values.next().is_some() {
            return Err(Error::Denied);
        }
        self.store.authenticate(raw)
    }
}
async fn pair(State(shared): State<Shared>, Json(req): Json<Pair>) -> Result<Json<Device>> {
    let mut node = shared.lock()?;
    if node.closing || node.store.paused()? {
        return Err(Error::Busy);
    }
    let mut info = node.store.pair(req, now()?)?;
    let _ = fs::remove_file(&node.offer);
    info.backend = node.config.backend().into();
    Ok(Json(info))
}
async fn status(State(shared): State<Shared>, h: HeaderMap) -> Result<Json<Device>> {
    let node = shared.lock()?;
    let mut info = node.store.info(&node.peer(&h)?);
    info.backend = node.config.backend().into();
    Ok(Json(info))
}
async fn models(State(shared): State<Shared>, h: HeaderMap) -> Result<impl IntoResponse> {
    let node = shared.lock()?;
    Ok((
        [("x-orange-interactive", INTERACTIVE)],
        node.profiles(&h, true)?,
    ))
}
async fn plan_models(State(shared): State<Shared>, h: HeaderMap) -> Result<Json<Vec<Device>>> {
    let node = shared.lock()?;
    node.profiles(&h, node.store.plan_nine_enabled())
}
impl Node {
    fn profiles(&self, h: &HeaderMap, extra_allowed: bool) -> Result<Json<Vec<Device>>> {
        self.profiles_for(&self.peer(h)?, extra_allowed)
    }
    fn profiles_for(&self, peer: &str, extra_allowed: bool) -> Result<Json<Vec<Device>>> {
        let mut primary = self.store.info(peer);
        primary.backend = self.config.backend().into();
        let mut list = vec![primary.clone()];
        if extra_allowed && let Some(extra) = &self.studio {
            primary.model_sha256 = extra.config.model_id.digest().into();
            list.insert(0, primary);
        }
        Ok(Json(list))
    }
    fn text_profile(&self, q: &Question) -> Result<&Config> {
        if self.config.accepts(q) {
            return Ok(&self.config);
        }
        self.studio
            .as_ref()
            .map(|m| &m.config)
            .filter(|cfg| cfg.accepts(q))
            .ok_or(Error::Conflict)
    }
}
async fn revoke(State(shared): State<Shared>, h: HeaderMap) -> Result<StatusCode> {
    let mut node = shared.lock()?;
    let peer = node.peer(&h)?;
    node.store.revoke(&peer)?;
    node.tickets.invalidate();
    if let Some(job) = &node.workspace
        && job.peer == peer
    {
        job.cancel.send_replace(true);
    }
    if let Some(active) = &node.active
        && active.peer == peer
    {
        active.cancel.send_replace(true);
    }
    Ok(StatusCode::NO_CONTENT)
}
async fn inspect(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Response> {
    let node = shared.lock()?;
    let peer = node.peer(&h)?;
    let receipt = node.store.read(&peer, &id, now()?)?;
    let diagnostic = if receipt.phase == Phase::Failed {
        node.store.failure_reason(&peer, &id)?
    } else {
        None
    };
    let mut response = Json(receipt).into_response();
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        header::HeaderValue::from_static("no-store"),
    );
    if let Some(reason) = diagnostic {
        response.headers_mut().insert(
            "x-orange-task-failure",
            header::HeaderValue::from_static(reason.code()),
        );
    }
    Ok(response)
}
// A prefix is never a receipt. It exists only while its original single
// task is active, and is never written to the device database.
async fn preview(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<impl IntoResponse> {
    let node = shared.lock()?;
    let peer = node.peer(&h)?;
    let active = node
        .active
        .as_ref()
        .filter(|a| {
            !a.scheduled && a.id == id && a.peer == peer && !*a.cancel.borrow() && !node.closing
        })
        .ok_or(Error::Missing)?;
    let text = active
        .preview
        .as_ref()
        .ok_or(Error::Missing)?
        .borrow()
        .clone();
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(text)))
}
async fn cancel(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<Receipt>> {
    let node = shared.lock()?;
    let peer = node.peer(&h)?;
    let receipt = node.store.cancel(&peer, &id, now()?)?;
    if let Some(active) = &node.active
        && active.peer == peer
        && !active.scheduled
        && active.id == id
    {
        active.cancel.send_replace(true);
    }
    Ok(Json(receipt))
}
async fn forget(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<Receipt>> {
    let node = shared.lock()?;
    Ok(Json(node.store.forget(&node.peer(&h)?, &id, now()?)?))
}
async fn submit(
    State(shared): State<Shared>,
    h: HeaderMap,
    Json(req): Json<Submission>,
) -> Result<Json<Receipt>> {
    submit_as(shared, link::Principal::Lan(h), req).await
}
async fn submit_as(
    shared: Shared,
    principal: link::Principal,
    req: Submission,
) -> Result<Json<Receipt>> {
    let gpu = {
        let node = shared.lock()?;
        let peer = principal.peer(&node)?;
        let q = &req.question;
        if !q.valid_submission()
            || q.device != node.store.device
            || q.peer != peer
            || q.approval() != req.approval
        {
            return Err(Error::Conflict);
        }
        // An existing receipt is independent of current hardware availability.
        match node.store.read(&peer, &q.id, now()?) {
            Ok(old) if old.approval == req.approval => return Ok(Json(old)),
            Ok(_) => return Err(Error::Conflict),
            Err(Error::Missing) => (),
            Err(e) => return Err(e),
        }
        if node.closing || node.quarantined || node.active.is_some() || node.store.paused()? {
            return Err(Error::Busy);
        }
        let at = now()?;
        if q.expires <= at || q.expires > at + TTL {
            return Err(Error::Denied);
        }
        node.text_profile(q)?.nvidia.clone()
    };
    let until = tokio::time::Instant::now() + crate::account_gpu::PRIORITY;
    let permit = Permit::attempt(gpu.as_ref(), true)
        .await
        .map_err(|_| Error::Busy)?;
    let mut node = shared.lock()?;
    let peer = principal.peer(&node)?;
    let profile = node.text_profile(&req.question)?.model_id;
    if node.closing || node.quarantined {
        return Err(Error::Busy);
    }
    if node.active.as_ref().is_some_and(|a| a.scheduled) {
        return Err(Error::Busy);
    }
    let (view, new) = node
        .store
        .admit_profile(&peer, &req, now()?, profile, permit.is_none())?;
    if new {
        if let Some(permit) = permit {
            shared.launch(&mut node, req.question, None, permit);
        } else {
            let link = match principal {
                link::Principal::Lan(_) => None,
                link::Principal::Network(id) => Some(id),
            };
            shared.await_gpu(&mut node, req.question, link, until);
        }
    }
    Ok(Json(view))
}
use super::Fault;
type Inference = (Option<String>, bool, Option<Fault>);
async fn leased(
    resources: Arc<tokio::sync::Mutex<Slot>>,
    permit: Permit,
    cfg: Config,
    engine: guard::Engine,
    question: Question,
    (rx, interrupt): (watch::Receiver<bool>, watch::Sender<bool>),
    preview: watch::Sender<String>,
) -> Inference {
    let mut slot = resources.lock().await;
    let Ok((grant, baseline)) = slot.reserve(&question.id, permit) else {
        return (None, false, None);
    };
    let mut work = Box::pin(engine.run(cfg, question, rx, baseline, preview));
    let mut heartbeat = tokio::time::interval(Duration::from_secs(4));
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let (answer, stopped, failure) = loop {
        tokio::select! {
            biased;
            _=heartbeat.tick()=>{
                if slot.renew(&grant).is_err(){
                    interrupt.send_replace(true);
                    let _=work.await;
                    return (None,false,None);
                }
            }
            finished=&mut work=>break finished,
        }
    };
    drop(work);
    if !stopped || slot.renew(&grant).is_err() || slot.release(&grant).await.is_err() {
        return (None, false, None);
    }
    (answer, true, failure)
}

// Context tiers are local to an explicitly selected interactive request.
fn chat_context(model: &str, free: Option<u32>, tokens: u32) -> Option<u32> {
    let memory = free.unwrap_or_default();
    match tokens {
        1..=512 => Some(4096),
        513..=2048 => Some(6144),
        2049..=4096
            if (model == QWEN35_9B && memory >= 11264)
                || (model == QWEN3_14B && memory >= 15360) =>
        {
            Some(8192)
        }
        4097..=8192 if model == QWEN35_9B && memory >= 12288 => Some(12288),
        _ => None,
    }
}

async fn infer(
    config: Config,
    root: PathBuf,
    q: Question,
    rx: watch::Receiver<bool>,
    baseline: Option<u32>,
    preview: watch::Sender<String>,
) -> Inference {
    if !config.accepts(&q) || config.validate_model().is_err() {
        return (None, false, None);
    }
    let interactive = q.purpose == INTERACTIVE;
    let mut profile = config.profile();
    if interactive {
        let Some(context) = chat_context(&q.model_sha256, baseline, q.max_tokens) else {
            return (None, true, Some(Fault::Invalid));
        };
        profile.context_tokens = context;
    }
    let request = GenerateRequest {
        invocation_id: q.id,
        model_version: profile.model_version.clone(),
        messages: vec![Message::plain(Role::User, q.text)],
        tools: vec![],
        max_output_tokens: q.max_tokens,
    };
    if (if interactive {
        request.validate_interactive()
    } else {
        request.validate()
    })
    .is_err()
    {
        return (None, true, Some(Fault::Invalid));
    }
    let launched = match &config.nvidia {
        Some(gpu) => {
            ManagedCpuModel::launch_personal_nvidia(&root, profile, rx.clone(), &gpu.uuid).await
        }
        None => ManagedCpuModel::launch_personal_cpu(&root, profile, rx.clone()).await,
    };
    let mut engine = match launched {
        Ok(engine) => engine,
        Err(
            ProcessError::CleanupUnknown
            | ProcessError::RecoveryRequired
            | ProcessError::Busy
            | ProcessError::Io(_),
        ) => return (None, false, None),
        Err(_) => return (None, true, Some(Fault::Startup)),
    };
    if let Some(gpu) = &config.nvidia
        && (engine.record().cpu_only
            || gpu
                .resident(engine.record().pid, baseline.unwrap_or(0))
                .await
                .is_err())
    {
        let _ = engine.shutdown().await;
        return (None, false, None);
    }
    use orange_model_runtime::ModelError;
    let result = if let Ok(client) = engine.client() {
        let generate = async {
            if interactive {
                client
                    .generate_interactive(&request, rx.clone(), Some(preview))
                    .await
            } else {
                client
                    .generate_observed(&request, rx.clone(), Some(preview))
                    .await
                    .map(|(c, _)| c)
            }
        };
        let seconds = if !interactive {
            120
        } else if request.max_output_tokens > 2048 {
            490
        } else {
            190
        };
        match timeout(Duration::from_secs(seconds), generate).await {
            Ok(Ok(c))
                if interactive
                    && c.finish_reason == "length"
                    && c.tool_calls.is_empty()
                    && !c.text.trim().is_empty()
                    && c.text.len() <= 32768
                    && !c.text.contains('\0') =>
            {
                Ok((c.text, Some(Fault::OutputLimit)))
            }
            Ok(Ok(c))
                if c.finish_reason == "stop"
                    && c.tool_calls.is_empty()
                    && !c.text.trim().is_empty()
                    && c.text.len() <= 32768 =>
            {
                Ok((c.text, None))
            }
            Ok(Err(ModelError::OutputTruncated)) => Err(Fault::OutputLimit),
            Ok(Err(ModelError::Incomplete)) => Err(Fault::Incomplete),
            Ok(Err(ModelError::Limit)) => Err(Fault::Invalid),
            Err(_) => Err(Fault::Timeout),
            _ => Err(Fault::Backend),
        }
    } else {
        Err(Fault::Backend)
    };
    let cancelled = *rx.borrow();
    let released = if cancelled {
        engine.shutdown_cancelled().await.is_ok()
    } else {
        engine.shutdown().await.is_ok()
    };
    if !released || cancelled {
        return (None, released, None);
    }
    match result {
        Ok((answer, fault)) => (Some(answer), true, fault),
        Err(reason) => (None, true, Some(reason)),
    }
}
fn routes(state: Shared, enabled: bool, pool_enabled: bool) -> Router {
    let ordinary = Router::new()
        .route("/v1/pair", post(pair))
        .route("/v1/network/requests", post(link::register))
        .route(
            "/v1/network/requests/{id}",
            get(link::status).delete(link::withdraw),
        )
        .route("/v1/device", get(status).delete(revoke))
        .route("/v1/studio-models", get(models))
        .route("/v1/plan-models", get(plan_models))
        .route("/v1/readiness", get(pool::readiness))
        .route("/v1/tasks", post(submit))
        .route("/v2/runs", post(schedule::enqueue))
        .route(
            "/v2/runs/{id}",
            get(schedule::read).delete(schedule::forget),
        )
        .route("/v2/runs/{id}/progress", get(schedule::progress))
        .route("/v2/runs/{id}/hold", post(schedule::hold))
        .route("/v2/runs/{id}/cancel", post(schedule::cancel))
        .route("/v1/tasks/{id}", get(inspect).delete(forget))
        .route("/v1/tasks/{id}/preview", get(preview))
        .route("/v1/tasks/{id}/cancel", post(cancel));
    let ordinary = if pool_enabled {
        ordinary
            .route("/v4/pool", get(pool::probe))
            .route("/v4/pool/profiles", get(pool::profiles))
            .route("/v4/pool/tasks", post(pool::submit))
    } else {
        ordinary
    };
    let ordinary = ordinary.layer(DefaultBodyLimit::max(24 * 1024));
    let router = if enabled {
        ordinary.merge(workspace::routes())
    } else {
        ordinary
    };
    router
        .layer(axum::middleware::map_response(
            |mut response: Response| async move {
                response.headers_mut().insert(
                    header::CACHE_CONTROL,
                    header::HeaderValue::from_static("no-store"),
                );
                response
            },
        ))
        .with_state(state)
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Identity {
    ip: String,
    cert: String,
    key: String,
}
pub(super) fn private(path: &Path) -> Result<File> {
    let f = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .mode(0o600)
        .open(path)?;
    let m = f.metadata()?;
    if !m.is_file()
        || m.nlink() != 1
        || m.mode() & 0o077 != 0
        || m.uid() != rustix::process::geteuid().as_raw()
    {
        return Err(Error::Config);
    }
    Ok(f)
}
fn save(path: &Path, data: &impl Serialize) -> Result<()> {
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(&serde_json::to_vec(data).map_err(|_| Error::Config)?)?;
    file.sync_all()?;
    Ok(())
}
fn identity(root: &Path, ip: String) -> Result<Identity> {
    let path = root.join("identity.json");
    if !path.try_exists()? {
        let pair =
            rcgen::generate_simple_self_signed(vec![ip.clone()]).map_err(|_| Error::Config)?;
        let id = Identity {
            ip: ip.clone(),
            cert: hex::encode(pair.cert.der()),
            key: hex::encode(pair.signing_key.serialize_der()),
        };
        save(&path, &id)?;
    }
    let identity: Identity = serde_json::from_reader(private(&path)?).map_err(|_| Error::Config)?;
    if identity.ip != ip {
        return Err(Error::Config);
    }
    Ok(identity)
}
pub async fn serve(root: &Path, config: Config, pairing: bool) -> Result<()> {
    serve_with_workspaces(root, config, pairing, false).await
}
pub async fn serve_with_workspaces(
    root: &Path,
    config: Config,
    pairing: bool,
    workspace_enabled: bool,
) -> Result<()> {
    serve_with_options(root, config, pairing, workspace_enabled, false).await
}
pub async fn serve_with_options(
    root: &Path,
    config: Config,
    pairing: bool,
    workspace_enabled: bool,
    pool_enabled: bool,
) -> Result<()> {
    serve_with_vm(
        root,
        config,
        pairing,
        workspace_enabled,
        pool_enabled,
        None,
        None,
    )
    .await
}

/// Offline only. Do not open a database, issue a pairing or start a model.
pub async fn inspect_recovery(root: &Path, config: &Config) -> Result<serde_json::Value> {
    config.validate_model()?;
    if !root.is_absolute()
        || root.canonicalize()? != root
        || !root.is_dir()
        || root.metadata()?.mode() & 0o077 != 0
        || root.metadata()?.uid() != rustix::process::geteuid().as_raw()
        || config.nvidia.is_some()
    {
        return Err(Error::Config);
    }
    let owner = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(root.join("node.lock"))?;
    let meta = owner.metadata()?;
    if !meta.is_file()
        || meta.uid() != rustix::process::geteuid().as_raw()
        || meta.nlink() != 1
        || meta.mode() & 0o077 != 0
    {
        return Err(Error::Config);
    }
    match owner.try_lock() {
        Ok(()) => (),
        Err(std::fs::TryLockError::WouldBlock) => {
            return Ok(serde_json::json!({"recovery":"node_locked"}));
        }
        Err(_) => return Err(Error::Busy),
    }
    let status = orange_model_runtime::supervisor::inspect_personal_cpu(
        &root.join("engine"),
        &config.profile(),
    )
    .await;
    Ok(match status {
        Ok(state) => serde_json::json!({"recovery":state}),
        Err(_) => serde_json::json!({"recovery":"unconfirmed"}),
    })
}

pub async fn serve_with_vm(
    root: &Path,
    config: Config,
    pairing: bool,
    workspace_enabled: bool,
    pool_enabled: bool,
    rust_vm: Option<super::rust_vm::Profile>,
    cargo_vm: Option<super::rust_vm::Profile>,
) -> Result<()> {
    if ((rust_vm.is_some() || cargo_vm.is_some()) && !workspace_enabled)
        || rust_vm
            .as_ref()
            .is_some_and(|vm| vm.pin() == super::workspace_wire::CARGO_PIN)
        || cargo_vm
            .as_ref()
            .is_some_and(|vm| vm.pin() != super::workspace_wire::CARGO_PIN)
    {
        return Err(Error::Config);
    }
    config.validate_model()?;
    if !root.is_absolute()
        || root.canonicalize()? != root
        || !root.is_dir()
        || root.metadata()?.mode() & 0o077 != 0
        || root.metadata()?.uid() != rustix::process::geteuid().as_raw()
        || !config.executable.is_absolute()
        || !config.model.is_absolute()
        || !hex64(&config.executable_sha256)
        || !matches!(config.bind.ip(),std::net::IpAddr::V4(ip) if ip.is_loopback() || (config.allow_private_lan && ip.is_private()))
    {
        return Err(Error::Config);
    }
    let lock = private(&root.join("node.lock"))?;
    lock.try_lock().map_err(|_| Error::Busy)?;
    let profile = config.profile();
    tokio::task::spawn_blocking(move || profile.verify_artifacts())
        .await
        .map_err(|_| Error::Config)?
        .map_err(|_| Error::Config)?;
    let id = identity(root, config.bind.ip().to_string())?;
    let cert = hex::decode(&id.cert).map_err(|_| Error::Config)?;
    let device = digest(&cert);
    let key = PrivatePkcs8KeyDer::from(hex::decode(id.key).map_err(|_| Error::Config)?);
    let tls = ServerConfig::builder_with_provider(Arc::new(
        tokio_rustls::rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .map_err(|_| Error::Config)?
    .with_no_client_auth()
    .with_single_cert(vec![cert.into()], key.into())
    .map_err(|_| Error::Config)?;
    let listener = Listener(
        TcpListener::bind(config.bind).await?,
        TlsAcceptor::from(Arc::new(tls)),
    );
    let endpoint = format!("https://{}", listener.0.local_addr()?);
    let db = root.join("node.sqlite");
    private(&db)?;
    let mut store = Store::open_for(&db, device.clone(), config.model_id)?;
    let engine = root.join("engine");
    if !engine.try_exists()? {
        use std::os::unix::fs::DirBuilderExt;
        fs::DirBuilder::new().mode(0o700).create(&engine)?;
    }
    let mut recovered = false;
    if config.nvidia.is_none() && cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        use orange_model_runtime::supervisor::{CpuRecovery, recover_personal_cpu};
        match recover_personal_cpu(&engine, &config.profile()).await {
            Ok(CpuRecovery::Clean) => (),
            Ok(CpuRecovery::Recovered) => recovered = true,
            _ => {
                eprintln!(
                    "CPU engine recovery unconfirmed. Use --check-recovery before restarting."
                );
                return Err(Error::Busy);
            }
        }
    }
    let slot = Arc::new(tokio::sync::Mutex::new(
        Slot::open(root, &engine, &config)
            .await
            .map_err(|_| Error::Busy)?,
    ));
    let offer = root.join("pair.json");
    if offer.try_exists()? {
        private(&offer)?;
        fs::remove_file(&offer)?;
    }
    let studio = studio_model(root, &config).await?;
    store.configure_plan_nine(studio.is_some() && nine_opt_in(&root.join("plan-9b.enabled"))?)?;
    // Chat, schedules and pool dispatch each have an independent grant.
    let pool_nine = pool_enabled && studio.is_some() && nine_opt_in(&root.join("pool-9b.enabled"))?;
    let state = Shared(Arc::new(Mutex::new(Node {
        network_totals: Default::default(),
        network_window: 0,
        monitor_links: true,
        pool_nine,
        studio,
        store,
        tickets: pool::Tickets::default(),
        waiting: None,
        pool_enabled,
        slot,
        endpoint: endpoint.clone(),
        certificate: id.cert,
        offer: offer.clone(),
        config,
        engine: guard::Engine::new(engine, lock.try_clone()?),
        active: None,
        workspace: None,
        workspace_enabled,
        rust_vm,
        cargo_vm,
        quarantined: false,
        closing: false,
    })));
    if pairing {
        state.lock()?.issue_offer()?;
    }
    let (shutdown, mut requested) = watch::channel(false);
    let ops = operator::start(root, state.clone(), shutdown)?;
    println!(
        "{}",
        serde_json::json!({"endpoint":endpoint,"device":device,"pairing":pairing,"protocol":PROTOCOL,"engine_recovered":recovered})
    );
    let links = tokio::spawn(link::supervise(state.clone()));
    let scheduler = tokio::spawn(schedule::scheduler(state.clone()));
    let stop = state.clone();
    axum::serve(
        listener,
        routes(state.clone(), workspace_enabled, pool_enabled),
    )
    .with_graceful_shutdown(async move {
        tokio::select! {_=tokio::signal::ctrl_c()=>(),_=requested.changed()=>()}

        if let Ok(mut node) = stop.lock() {
            node.closing = true;
            if let Some(w) = &node.workspace {
                w.cancel.send_replace(true);
            }
            if let Some(job) = &node.active {
                job.cancel.send_replace(true);
            }
        }
    })
    .await?;
    while {
        let n = state.lock()?;
        n.active.is_some() || n.workspace.is_some()
    } {
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    links.abort();
    let _ = links.await;
    scheduler.abort();
    let _ = scheduler.await;
    ops.abort();
    let _ = ops.await;
    fs::remove_file(root.join("owner.sock"))?;
    if offer.try_exists()? {
        fs::remove_file(offer)?;
    }
    if state.lock()?.quarantined {
        return Err(Error::Busy);
    }
    Ok(())
}

#[test]
fn long_output_respects_the_model_and_live_free_memory() {
    assert_eq!(chat_context(QWEN35_9B, Some(16003), 8192), Some(12288));
    assert_eq!(chat_context(QWEN35_9B, Some(11000), 8192), None);
    assert_eq!(chat_context(QWEN3_14B, Some(16003), 8192), None);
    assert_eq!(chat_context(QWEN3_14B, Some(16003), 4096), Some(8192));
    assert_eq!(chat_context(MODEL, None, 2048), Some(6144));
    assert_eq!(chat_context(MODEL, None, 4096), None);
}
