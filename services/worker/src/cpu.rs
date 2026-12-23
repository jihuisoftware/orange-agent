//! Supervise one authorized CPU or explicitly reviewed NVIDIA assignment.
//! Output remains an unsubmitted candidate until its original commit barrier.
use crate::control::{TranscriptionDownload, VerifiedTranscriptionInput};
use crate::{
    broker::*,
    control::{
        ControlConnection, ControlError, ExecutionPreparation, PendingRenewal, VerifiedRenewal,
    },
    execution_journal::{ExecutionJournal, ExecutionJournalError, ExecutionRecord, RejectionKind},
    node_journal::NodeJournal,
};
use orange_model_runtime::transcription::{Client as AsrClient, Qualification, TranscriptionExit};
use orange_model_runtime::{
    ResponseCandidate,
    supervisor::{CpuProfile, ManagedCpuModel, ProcessRecord},
};
use orange_protocol::{request_digest, transcript::TranscriptionResult};
use serde::Serialize;
use std::sync::Arc;
use std::{
    path::PathBuf,
    time::{Duration, Instant},
};
use tokio::sync::{mpsc, oneshot, watch};
#[cfg(feature = "test-control-gates")]
pub mod test_gates;

#[derive(Debug, thiserror::Error)]
pub enum CpuError {
    #[error("invalid approved CPU profile or assignment")]
    Invalid,
    #[error("CPU execution owner unavailable")]
    Unavailable,
    #[error(transparent)]
    Control(#[from] ControlError),
    #[error(transparent)]
    Broker(#[from] BrokerError),
    #[error(transparent)]
    Journal(#[from] ExecutionJournalError),
}
pub struct CpuResources {
    pub connection: ControlConnection,
    pub node_journal: NodeJournal,
    pub journal: ExecutionJournal,
    pub broker: Broker,
    pub supervisor: Supervisor,
}
pub struct CpuExecutionSpec {
    pub command_id: String,
    pub profile_id: String,
    pub profile: CpuProfile,
    pub runtime_directory: PathBuf,
    pub capability_snapshot: String,
}
pub struct TranscriptionExecutionSpec {
    pub command_id: String,
    pub profile_id: String,
    pub runtime_directory: PathBuf,
    pub capability_snapshot: String,
    pub client: Arc<AsrClient>,
    pub qualification: Arc<Qualification>,
}
enum Backend {
    Text(CpuProfile),
    Audio(Arc<AsrClient>, Arc<Qualification>),
}
struct Plan {
    gpu: Option<orange_protocol::gpu_cleanup::GpuProfile>,
    command_id: String,
    profile_id: String,
    runtime_directory: PathBuf,
    capability_snapshot: String,
    backend: Backend,
}
enum Input {
    Text(orange_protocol::model::GenerateRequest),
    Audio(Box<VerifiedTranscriptionInput>),
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CpuPhase {
    Preparing,
    Fetching,
    Starting,
    Generating,
    Stopping,
    Finished,
}
#[derive(Debug, Serialize)]
pub struct CpuRunReport {
    pub command_id: String,
    pub instance_id: String,
    pub outcome: String,
    pub response: Option<ResponseCandidate>,
    #[serde(skip)]
    pub stream_timing: Option<orange_model_runtime::llama::StreamTiming>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub transcript: Option<TranscriptionResult>,
    pub cleanup_confirmed: bool,
    pub authority_checks: u64,
    pub supervision_renewals: u64,
    pub cloud_renewals: u64,
    pub node_policy: Option<AppliedNodePolicy>,
    pub node_policy_error: Option<String>,
    pub cloud_completion: String,
    pub error_code: Option<String>,
}
pub struct CpuWorkerExit {
    /// Only set for a verified idle slot and a durably acknowledged refusal.
    pub(crate) gpu_declined_before_start: bool,
    pub report: CpuRunReport,
    pub resources: CpuResources,
}
pub struct CpuWorkerHandle {
    cancel: watch::Sender<bool>,
    progress: watch::Receiver<CpuPhase>,
    result: Option<oneshot::Receiver<Result<CpuWorkerExit, CpuError>>>,
}
impl Drop for CpuWorkerHandle {
    fn drop(&mut self) {
        let _ = self.cancel.send(true);
    }
}
impl CpuWorkerHandle {
    pub fn cancel(&self) {
        let _ = self.cancel.send(true);
    }
    pub fn phase(&self) -> CpuPhase {
        self.progress.borrow().clone()
    }
    pub fn phases(&self) -> watch::Receiver<CpuPhase> {
        self.progress.clone()
    }
    pub async fn wait(&mut self) -> Result<CpuWorkerExit, CpuError> {
        let result = self.result.as_mut().ok_or(CpuError::Unavailable)?.await;
        self.result = None;
        result.map_err(|_| CpuError::Unavailable)?
    }
}
/// This digest binds the approved local executable and actual execution options,
/// not a caller-provided profile alias. Paths are installation-specific and are
/// verified by the existing supervisor against these hashes before spawning.
pub fn cpu_profile_digest(profile: &CpuProfile) -> Result<String, CpuError> {
    profile.execution_digest().map_err(|_| CpuError::Invalid)
}
pub fn spawn_cpu(resources: CpuResources, spec: CpuExecutionSpec) -> CpuWorkerHandle {
    spawn(
        resources,
        Plan {
            gpu: None,
            command_id: spec.command_id,
            profile_id: spec.profile_id,
            runtime_directory: spec.runtime_directory,
            capability_snapshot: spec.capability_snapshot,
            backend: Backend::Text(spec.profile),
        },
    )
}
pub(crate) fn spawn_gpu(
    resources: CpuResources,
    spec: CpuExecutionSpec,
    gpu: orange_protocol::gpu_cleanup::GpuProfile,
) -> CpuWorkerHandle {
    spawn(
        resources,
        Plan {
            command_id: spec.command_id,
            profile_id: spec.profile_id,
            runtime_directory: spec.runtime_directory,
            capability_snapshot: spec.capability_snapshot,
            backend: Backend::Text(spec.profile),
            gpu: Some(gpu),
        },
    )
}
pub fn spawn_transcription(
    resources: CpuResources,
    spec: TranscriptionExecutionSpec,
) -> CpuWorkerHandle {
    spawn(
        resources,
        Plan {
            gpu: None,
            command_id: spec.command_id,
            profile_id: spec.profile_id,
            runtime_directory: spec.runtime_directory,
            capability_snapshot: spec.capability_snapshot,
            backend: Backend::Audio(spec.client, spec.qualification),
        },
    )
}
fn spawn(resources: CpuResources, spec: Plan) -> CpuWorkerHandle {
    let (cancel, receiver) = watch::channel(false);
    let (progress, phases) = watch::channel(CpuPhase::Preparing);
    let (send, result) = oneshot::channel();
    let stop = cancel.clone();
    // Dropping the public handle cancels, but never aborts the ownership task.
    // It retains Broker/journals until its model task and cleanup have settled.
    tokio::spawn(async move {
        let result = run(resources, spec, stop, receiver, progress).await;
        let _ = send.send(result);
    });
    CpuWorkerHandle {
        cancel,
        progress: phases,
        result: Some(result),
    }
}
struct EngineResult {
    transcript: Option<TranscriptionResult>,
    owned: Option<TranscriptionExit>,
    response: Option<(ResponseCandidate, orange_model_runtime::llama::StreamTiming)>,
    stopped: Option<ProcessRecord>,
    cancelled: bool,
    error: Option<&'static str>,
}
async fn engine(
    root: PathBuf,
    profile: CpuProfile,
    launch: (String, Option<Arc<crate::shared_gpu::Monitor>>),
    request: orange_protocol::model::GenerateRequest,
    cancel: watch::Receiver<bool>,
    ready: mpsc::Sender<()>,
    preview: Option<(crate::control::preview::Publisher, watch::Sender<String>)>,
) -> EngineResult {
    let (instance, gpu) = launch;
    let started = if let Some(m) = &gpu {
        ManagedCpuModel::launch_contributor_nvidia(
            &root,
            profile,
            cancel.clone(),
            &m.board.uuid,
            instance,
        )
        .await
    } else {
        ManagedCpuModel::launch_from_host(&root, profile, cancel.clone(), Some(instance)).await
    };
    let mut model = match started {
        Ok(model) => model,
        Err(_) => {
            return EngineResult {
                owned: None,
                transcript: None,
                response: None,
                stopped: None,
                cancelled: *cancel.borrow(),
                error: Some("STARTUP_FAILED"),
            };
        }
    };
    let pid = model.record().pid;
    if let Some(m) = &gpu
        && m.sample(pid).await.is_err()
    {
        let stopped = model
            .shutdown_cancelled()
            .await
            .is_ok()
            .then(|| model.record().clone());
        return EngineResult {
            owned: None,
            transcript: None,
            response: None,
            stopped,
            cancelled: true,
            error: Some("GPU_RESIDENCY_UNKNOWN"),
        };
    }
    let _ = ready.send(()).await;
    let (_publisher, sender) = preview.unzip();
    let (response, error) = match model.client() {
        Ok(client) => {
            let run = client.generate_observed(&request, cancel.clone(), sender);
            tokio::pin!(run);
            let result = loop {
                tokio::select! {
                  r=&mut run=>break r,
                  _=tokio::time::sleep(Duration::from_secs(2)),if gpu.is_some()=>{
                      if let Some(m)=&gpu && m.sample(pid).await.is_err(){
                         break Err(orange_model_runtime::ModelError::Cancelled);
                      }
                  }
                }
            };
            match result {
                Ok(response) => (Some(response), None),
                Err(orange_model_runtime::ModelError::Cancelled) => (None, Some("MODEL_CANCELLED")),
                Err(orange_model_runtime::ModelError::Limit) => (None, Some("MODEL_LIMIT")),
                Err(_) => (None, Some("MODEL_FAILED")),
            }
        }
        Err(_) => (None, Some("MODEL_UNAVAILABLE")),
    };
    let shutdown = if error == Some("MODEL_CANCELLED") {
        model.shutdown_cancelled().await
    } else {
        model.shutdown().await
    };
    let stopped = match shutdown {
        Ok(()) => Some(model.record().clone()),
        Err(_) => None,
    };
    EngineResult {
        owned: None,
        transcript: None,
        response,
        stopped,
        cancelled: *cancel.borrow(),
        error,
    }
}
async fn audio_engine(
    client: Arc<AsrClient>,
    fact: Arc<Qualification>,
    instance: String,
    input: Box<VerifiedTranscriptionInput>,
    cancel: watch::Receiver<bool>,
    ready: mpsc::Sender<()>,
) -> EngineResult {
    let mut out = EngineResult {
        response: None,
        transcript: None,
        owned: None,
        stopped: None,
        cancelled: false,
        error: Some("ASR_PROCESS_UNCONFIRMED"),
    };
    let Ok(id) = uuid::Uuid::parse_str(&instance) else {
        return out;
    };
    let attempt = orange_model_runtime::transcription::TranscriptionAttempt {
        instance: id,
        ready: Some(ready),
    };
    if let Ok(run) = client
        .transcribe_owned(
            &input.audio,
            &input.accepted,
            input.language.as_deref(),
            &fact,
            attempt,
            cancel.clone(),
        )
        .await
    {
        out.transcript = run
            .result
            .ok()
            .and_then(|v| input.output(v, &fact.profile.compute_type).ok());
        out.stopped = Some(run.exit.process.clone());
        out.error = if out.transcript.is_some() {
            None
        } else {
            Some("TRANSCRIPTION_FAILED")
        };
        out.owned = Some(run.exit);
    }
    out.cancelled = *cancel.borrow();
    out
}
async fn authority_cycle(
    connection: &mut ControlConnection,
    node: &mut NodeJournal,
    record: &ExecutionRecord,
    snapshot: &str,
    not_before: Instant,
    renewal: Option<PendingRenewal>,
) -> Result<(bool, Option<VerifiedRenewal>), ControlError> {
    tokio::time::sleep_until(tokio::time::Instant::from_std(not_before)).await;
    #[cfg(feature = "test-control-gates")]
    test_gates::wait(&record.command_id, test_gates::Stage::BeforeHeartbeat).await;
    let intents = connection.heartbeat_node_control(snapshot, node).await?;
    let stop = !intents.is_empty()
        || connection.policy_changed_since(record.assignment.node_policy_generation);
    #[cfg(feature = "test-control-gates")]
    test_gates::wait(&record.command_id, test_gates::Stage::AfterHeartbeat).await;
    if !stop {
        connection.check_cpu_authority(record).await?;
    }
    let renewed = if !stop {
        match renewal {
            Some(pending) => Some(connection.renew_execution(pending).await?),
            None => None,
        }
    } else {
        None
    };
    Ok((stop, renewed))
}
async fn run(
    mut r: CpuResources,
    spec: Plan,
    cancel: watch::Sender<bool>,
    mut user_cancel: watch::Receiver<bool>,
    progress: watch::Sender<CpuPhase>,
) -> Result<CpuWorkerExit, CpuError> {
    let record = r
        .journal
        .record(&spec.command_id)?
        .ok_or(CpuError::Invalid)?;
    let (profile_digest, model_sha, model_version, valid_input) = match &spec.backend {
        Backend::Text(p) => (
            if let Some(g) = &spec.gpu {
                if crate::shared_gpu::profile(p, &g.policy)? != *g {
                    return Err(CpuError::Invalid);
                }
                g.digest().ok_or(CpuError::Invalid)?
            } else {
                cpu_profile_digest(p)?
            },
            p.model_sha256.as_str(),
            p.model_version.as_str(),
            record.assignment.transcription_input.is_none()
                && record.assignment.input_artifacts.len() == 1,
        ),
        Backend::Audio(_, q) => (
            q.execution_profile_digest.clone(),
            q.profile.model_sha256.as_str(),
            q.profile.model_version,
            record.assignment.transcription_input.is_some()
                && record.assignment.input_artifacts.is_empty(),
        ),
    };
    if record.state != "received"
        || !valid_input
        || spec.profile_id != record.assignment.execution_profile_id
        || model_version != record.assignment.model_version_id
        || model_sha != record.assignment.model_sha256
        || profile_digest != record.assignment.execution_profile_digest
    {
        return Err(CpuError::Invalid);
    }
    if *user_cancel.borrow() {
        return Err(CpuError::Unavailable);
    }
    let device = spec.gpu.as_ref().map_or("cpu", |g| g.policy.uuid.as_str());
    let mut gpu_busy = false;
    let gpu = if let Some(profile) = &spec.gpu {
        match crate::shared_gpu::Reservation::acquire(profile.clone(), &spec.runtime_directory)
            .await
        {
            Ok(v) => Some(v),
            Err(error) => {
                // Probe failures and quarantine are not ordinary contention.
                gpu_busy = matches!(error, BrokerError::Occupied);
                // Use the existing durable negative-ACK path before reserving.
                r.broker.set_remote_allowed(false)?;
                None
            }
        }
    } else {
        None
    };
    let grant = match r.connection.prepare_execution(
        &mut r.journal,
        &mut r.broker,
        &r.supervisor,
        device,
        &spec.command_id,
    )? {
        ExecutionPreparation::Reserved(grant) => grant,
        ExecutionPreparation::Rejected(decision) => {
            let receipt = r
                .connection
                .send_rejection(&mut r.journal, &spec.command_id)
                .await?;
            let gpu_declined_before_start = if let Some(profile) = &spec.gpu
                && (gpu_busy || gpu.is_some())
                && decision.kind == RejectionKind::Resource
                && receipt.kind == decision.kind
                && receipt.receipt_id.is_some()
            {
                let slot = r.broker.slot(device)?;
                slot.state == "idle"
                    && slot.grant.is_none()
                    && r.journal.pending_gpu(profile)?.is_none()
                    && r.journal.record(&spec.command_id)?.is_some_and(|record| {
                        record.state == "rejected"
                            && record.grant.is_none()
                            && record.rejection.as_ref() == Some(&receipt)
                    })
            } else {
                false
            };
            let _ = progress.send(CpuPhase::Finished);
            return Ok(CpuWorkerExit {
                gpu_declined_before_start,
                report: CpuRunReport {
                    command_id: spec.command_id,
                    instance_id: String::new(),
                    outcome: match decision.kind {
                        RejectionKind::Resource => "resource_rejected",
                        RejectionKind::Protocol => "profile_rejected",
                    }
                    .into(),
                    response: None,
                    stream_timing: None,
                    transcript: None,
                    cleanup_confirmed: false,
                    authority_checks: 0,
                    supervision_renewals: 0,
                    cloud_renewals: 0,
                    node_policy: None,
                    node_policy_error: None,
                    cloud_completion: "not_started".into(),
                    error_code: None,
                },
                resources: r,
            });
        }
    };
    if spec.gpu.is_some() && gpu.is_none() {
        return Err(CpuError::Unavailable);
    }
    let authorized = match r
        .connection
        .authorize_execution(
            &mut r.journal,
            &mut r.node_journal,
            &spec.capability_snapshot,
            &spec.command_id,
        )
        .await
    {
        Ok(value) => value,
        Err(error) => {
            r.broker.begin_drain(&r.supervisor, &grant)?;
            return Err(error.into());
        }
    };
    let mut started = authorized.confirm(&mut r.journal, &mut r.broker, &r.supervisor)?;
    let _ = progress.send(CpuPhase::Fetching);
    let fetch = async {
        if matches!(&spec.backend, Backend::Text(_)) {
            return r
                .connection
                .fetch_model_input(&mut r.journal, &started, &spec.command_id)
                .await
                .map(Input::Text);
        }
        let mut download = TranscriptionDownload::for_record(&record)?;
        let mut next_renewal = Instant::now() + Duration::from_secs(3);
        loop {
            if *user_cancel.borrow() {
                return Err(ControlError::Stale);
            }
            if Instant::now() >= next_renewal {
                let notices = r
                    .connection
                    .heartbeat_node_control(&spec.capability_snapshot, &mut r.node_journal)
                    .await?;
                if !notices.is_empty()
                    || r.connection
                        .policy_changed_since(record.assignment.node_policy_generation)
                {
                    return Err(ControlError::Stale);
                }
                let ticket = r
                    .connection
                    .prepare_renewal(&mut r.journal, &spec.command_id)?;
                let renewed = r.connection.renew_execution(ticket).await?;
                r.connection.confirm_input_renewal(
                    &mut r.journal,
                    &mut r.broker,
                    &r.supervisor,
                    &mut started,
                    renewed,
                )?;
                next_renewal = Instant::now() + Duration::from_secs(3);
            }
            r.broker
                .renew(&r.supervisor, &grant, None)
                .map_err(|_| ControlError::Stale)?;
            if r.connection
                .read_transcription_chunk(&r.journal, &started, &spec.command_id, &mut download)
                .await?
            {
                return Ok(Input::Audio(Box::new(download.finish()?)));
            }
        }
    }
    .await;
    let request = match fetch {
        Ok(v) => v,
        Err(error) => {
            r.broker.begin_drain(&r.supervisor, &grant)?;
            return Err(error.into());
        }
    };
    r.journal.bind_cpu_root(&spec.runtime_directory)?;
    let instance = uuid::Uuid::new_v4().to_string();
    r.journal.begin_cpu(
        r.connection.identity(),
        &spec.command_id,
        &instance,
        &record.assignment.request_projection_digest,
        &profile_digest,
    )?;
    let record = r
        .journal
        .record(&spec.command_id)?
        .ok_or(CpuError::Invalid)?;
    let _ = progress.send(CpuPhase::Starting);
    if let Some(lease) = &gpu {
        lease.arm(&grant)?;
    }
    let (ready, mut readiness) = mpsc::channel(1);
    let mut task = match (spec.backend, request) {
        (Backend::Text(p), Input::Text(req)) => {
            let preview = if req.tools.is_empty() && req.messages.len() == 1 {
                r.connection.preview(&record)
            } else {
                None
            };
            tokio::spawn(engine(
                spec.runtime_directory.clone(),
                p,
                (
                    instance.clone(),
                    gpu.as_ref().map(|lease| lease.monitor.clone()),
                ),
                req,
                user_cancel.clone(),
                ready,
                preview,
            ))
        }
        (Backend::Audio(client, fact), Input::Audio(req)) => tokio::spawn(audio_engine(
            client,
            fact,
            instance.clone(),
            req,
            user_cancel.clone(),
            ready,
        )),
        _ => return Err(CpuError::Invalid),
    };
    let mut local_tick = tokio::time::interval(Duration::from_secs(1));
    local_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut completed: Option<(EngineResult, Instant)> = None;
    let mut checks = 0;
    let mut cloud_renewals = 0;
    let mut next_renewal = Instant::now();
    let mut renewals = 0;
    let mut authority_lost = false;
    let mut requested_cancel = false;
    let mut next_check = Instant::now();
    let mut generating = false;
    let mut node_policy = None;
    let mut node_policy_error = None;
    'owner: loop {
        let cycle_started = next_check;
        let pending = if r.connection.supports_renewal() && Instant::now() >= next_renewal {
            match r
                .connection
                .prepare_renewal(&mut r.journal, &spec.command_id)
            {
                Ok(pending) => Some(pending),
                Err(_) => {
                    authority_lost = true;
                    break 'owner;
                }
            }
        } else {
            None
        };
        let network = {
            let cycle = authority_cycle(
                &mut r.connection,
                &mut r.node_journal,
                &record,
                &spec.capability_snapshot,
                next_check,
                pending,
            );
            tokio::pin!(cycle);
            loop {
                tokio::select! {
                    biased;
                    _=user_cancel.changed()=>{requested_cancel=true;let _=cancel.send(true);break 'owner;}
                    _=local_tick.tick()=>{
                        if *user_cancel.borrow(){requested_cancel=true;break 'owner;}
                        if r.broker.renew(&r.supervisor,&grant,None).is_err(){authority_lost=true;let _=cancel.send(true);break 'owner;}
                        renewals+=1;
                    }
                    value=readiness.recv(),if !generating=>{
                        if value.is_some() {
                            if gpu.as_ref().is_some_and(|lease|lease.checkpoint(&mut r.journal,&spec.command_id,&instance,&grant).is_err())
                                || r.journal.cpu_phase(&spec.command_id,"generating").is_err() {
                                authority_lost=true;
                                let _=cancel.send(true);
                                break 'owner;
                            }
                            let _=progress.send(CpuPhase::Generating);
                        }
                        generating=true;
                    }
                    result=&mut task,if completed.is_none()=>{
                        match result {Ok(result)=>completed=Some((result,Instant::now())),Err(_)=>{completed=Some((EngineResult{transcript:None,owned:None,response:None,stopped:None,cancelled:true,error:Some("MODEL_TASK_FAILED")},Instant::now()));authority_lost=true;let _=cancel.send(true);break 'owner;}}
                    }
                    result=&mut cycle=>break result,
                }
            }
        };
        match network {
            Ok((false, renewed)) => {
                checks += 1;
                if let Some(renewed) = renewed {
                    if r.connection
                        .confirm_renewal(&mut r.journal, &mut r.broker, &r.supervisor, renewed)
                        .is_err()
                    {
                        authority_lost = true;
                        break;
                    }
                    cloud_renewals += 1;
                    next_renewal = Instant::now() + Duration::from_secs(10);
                }
            }
            Ok((true, _)) => {
                authority_lost = true;
                let _ = cancel.send(true);
                let _ = progress.send(CpuPhase::Stopping);
                // The model task is already cancelling. Quarantine/drain and
                // current policy authentication must never imply process exit.
                if r.broker.set_remote_allowed(false).is_err()
                    || r.broker.begin_drain(&r.supervisor, &grant).is_err()
                {
                    node_policy_error = Some("LOCAL_DRAIN_FAILED".into());
                } else {
                    match r
                        .connection
                        .authorize_latest_node_stop(&spec.capability_snapshot, &mut r.node_journal)
                        .await
                    {
                        Ok(authorization) => match authorization.apply(&mut r.broker) {
                            Ok(applied) => node_policy = Some(applied),
                            Err(_) => node_policy_error = Some("POLICY_APPLY_FAILED".into()),
                        },
                        Err(_) => node_policy_error = Some("POLICY_AUTHORITY_UNCONFIRMED".into()),
                    }
                }
                break;
            }
            Err(_) => {
                authority_lost = true;
                let _ = cancel.send(true);
                break;
            }
        }
        if let Some((_, finished)) = &completed {
            if cycle_started >= *finished {
                break;
            }
            next_check = Instant::now();
        } else {
            next_check = Instant::now() + Duration::from_secs(2);
        }
    }
    let _ = progress.send(CpuPhase::Stopping);
    let _ = cancel.send(true);
    let drained = r.broker.begin_drain(&r.supervisor, &grant).is_ok();
    let engine = if let Some((result, _)) = completed {
        result
    } else {
        task.await.unwrap_or(EngineResult {
            owned: None,
            transcript: None,
            response: None,
            stopped: None,
            cancelled: true,
            error: Some("MODEL_TASK_FAILED"),
        })
    };
    let cleanup = engine.stopped.as_ref().filter(|p| {
        p.instance_id == instance && p.phase == "stopped" && p.cpu_only == gpu.is_none()
    });
    let (mut response, stream_timing) =
        if !authority_lost && !engine.cancelled && !requested_cancel {
            engine.response
        } else {
            None
        }
        .unzip();
    let mut transcript = if !authority_lost && !engine.cancelled && !requested_cancel {
        engine.transcript
    } else {
        None
    };
    let mut outcome = if authority_lost {
        "authority_lost"
    } else if engine.cancelled || requested_cancel {
        "cancelled"
    } else if response.is_some() || transcript.is_some() {
        "computed_unsubmitted"
    } else {
        "failed"
    };
    let mut cleanup_digest = None;
    let mut gpu_evidence = None;
    if let Some(lease) = &gpu {
        if let Some(process) = cleanup.filter(|_| drained)
            && lease
                .checkpoint(&mut r.journal, &spec.command_id, &instance, &grant)
                .is_ok()
            && let Ok(report) = lease
                .release(
                    &mut r.broker,
                    &r.supervisor,
                    &mut r.journal,
                    &spec.runtime_directory,
                    &grant,
                    process,
                )
                .await
        {
            cleanup_digest = Some(report.local_cleanup_digest.clone());
            gpu_evidence = Some(report);
        }
    } else if let Some(record) = cleanup.filter(|_| drained) {
        let proof = CpuCleanupProof {
            grant: grant.clone(),
            record: record.clone(),
            root: spec.runtime_directory,
            audio: engine.owned.as_ref(),
        };
        if r.broker
            .release(&r.supervisor, &grant, &proof)
            .await
            .is_ok()
        {
            cleanup_digest = Some(proof.digest()?);
        }
    }
    if cleanup_digest.is_none() {
        outcome = "cleanup_unknown";
        response = None;
        transcript = None;
    }
    let response_digest = if let Some(t) = &transcript {
        Some(request_digest("worker.transcription.result.v1", t).map_err(|_| CpuError::Invalid)?)
    } else {
        response
            .as_ref()
            .map(|v| request_digest("worker.cpu.candidate.v1", v).map_err(|_| CpuError::Invalid))
            .transpose()?
    };
    let error_code = if outcome == "cleanup_unknown" {
        Some("CLEANUP_UNCONFIRMED")
    } else if authority_lost {
        Some("AUTHORITY_LOST")
    } else if requested_cancel {
        Some("USER_CANCELLED")
    } else {
        engine.error
    };
    if let (Some(lease), Some(report)) = (&gpu, gpu_evidence) {
        r.journal.finish_gpu(
            &spec.command_id,
            &report,
            outcome,
            response_digest.as_deref(),
            error_code,
        )?;
        lease.recorded(&grant)?;
        r.journal.clear_gpu(&spec.command_id, &grant)?;
    } else {
        r.journal.finish_cpu(
            &spec.command_id,
            outcome,
            response_digest.as_deref(),
            cleanup_digest.as_deref(),
            error_code,
        )?;
        if let (Some(process), Some(digest)) = (cleanup, cleanup_digest.as_deref()) {
            r.journal
                .record_cpu_cleanup(&spec.command_id, &grant, process, digest)?;
        }
    }
    let _ = progress.send(CpuPhase::Finished);
    Ok(CpuWorkerExit {
        gpu_declined_before_start: false,
        report: CpuRunReport {
            command_id: spec.command_id,
            instance_id: instance,
            outcome: outcome.into(),
            stream_timing: stream_timing.filter(|_| response.is_some()),
            response,
            transcript,
            cleanup_confirmed: cleanup_digest.is_some(),
            authority_checks: checks,
            supervision_renewals: renewals,
            cloud_renewals,
            node_policy,
            node_policy_error,
            cloud_completion: "pending_output_commit".into(),
            error_code: error_code.map(str::to_owned),
        },
        resources: r,
    })
}
struct CpuCleanupProof<'a> {
    audio: Option<&'a TranscriptionExit>,
    grant: Grant,
    record: ProcessRecord,
    root: PathBuf,
}
impl CpuCleanupProof<'_> {
    fn digest(&self) -> Result<String, CpuError> {
        request_digest(
            "worker.cpu.cleanup.v1",
            &serde_json::json!({"grant":self.grant,"process":self.record,"tasks_joined":true}),
        )
        .map_err(|_| CpuError::Invalid)
    }
}
impl ResourceProbe for CpuCleanupProof<'_> {
    fn inspect<'a>(&'a self, challenge: &'a ProbeChallenge) -> ProbeFuture<'a> {
        Box::pin(async move {
            if challenge.prior_grant.as_ref() != Some(&self.grant)
                || challenge.device_id != "cpu"
                || challenge.broker_epoch != self.grant.broker_epoch
                || challenge.slot_generation != self.grant.slot_generation
                || self.record.phase != "stopped"
                || !self.record.cpu_only
            {
                return Err(BrokerError::EvidenceRequired);
            }
            if let Some(witness) = self.audio {
                if !witness.holds_slot(&self.root) {
                    return Err(BrokerError::EvidenceRequired);
                }
            } else {
                use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
                let file = std::fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                    .open(self.root.join("engine.lease"))?;
                let metadata = file.metadata()?;
                if !metadata.is_file() || metadata.nlink() != 1 || metadata.mode() & 0o077 != 0 {
                    return Err(BrokerError::EvidenceRequired);
                }
                file.try_lock().map_err(|_| BrokerError::EvidenceRequired)?;
            }
            Ok(ProbeObservation {
                device_id: challenge.device_id.clone(),
                challenge_nonce: challenge.nonce.clone(),
                prior_grant_id: Some(self.grant.grant_id.clone()),
                all_managed_tasks_joined: true,
                all_managed_processes_exited: true,
                device_probe_available: true,
                device_healthy: true,
                evidence_digest: self.digest().map_err(|_| BrokerError::EvidenceRequired)?,
            })
        })
    }
}
