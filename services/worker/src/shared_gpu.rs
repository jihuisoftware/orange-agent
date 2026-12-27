//! Single-board development contributor. The owner and contributor share
//! the account lock, but never share keys, brokers, jobs or model processes.
use crate::execution_journal::{ExecutionJournal, ExecutionJournalError, Residency};
use crate::{
    account_gpu,
    broker::{Broker, BrokerError, Grant, Supervisor},
    owned::resources::{Nvidia, Probe},
};
use orange_model_runtime::supervisor::{CpuProfile, ProcessRecord};
use orange_protocol::gpu_cleanup::{GpuCleanupEvidence, GpuPolicy, GpuProfile};
use std::{
    fs::File,
    os::unix::fs::MetadataExt,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
};
type Result<T> = std::result::Result<T, BrokerError>;

pub(crate) fn profile(p: &CpuProfile, policy: &GpuPolicy) -> Result<GpuProfile> {
    use orange_model_runtime::market_text;
    if !market_text::valid_profile(
        &p.model_version,
        &p.model_sha256,
        p.model_bytes,
        p.context_tokens,
    ) || (p.model_version == market_text::VERSION
        && (policy.minimum_free_mib < market_text::MINIMUM_FREE_MIB
            || policy.reserve_mib < 1024
            || u64::from(policy.maximum_model_mib) * 1024 * 1024 < p.model_bytes))
    {
        return Err(BrokerError::ProfileRejected);
    }
    let g = GpuProfile {
        policy: policy.clone(),
        executable_sha256: p.executable_sha256.clone(),
        model_sha256: p.model_sha256.clone(),
        model_bytes: p.model_bytes,
        model_version: p.model_version.clone(),
        context_tokens: p.context_tokens,
        startup_timeout_ms: u64::try_from(p.startup_timeout.as_millis())
            .map_err(|_| BrokerError::Invalid)?,
    };
    if !cfg!(target_os = "linux") || g.digest().is_none() {
        return Err(BrokerError::ProfileRejected);
    }
    Ok(g)
}
fn probe(p: &GpuProfile, root: &Path, baseline: Option<u32>) -> Probe {
    Probe {
        root: root.to_owned(),
        model: p.model_sha256.clone(),
        gpu: Some(board(&p.policy)),
        baseline,
    }
}
fn board(policy: &GpuPolicy) -> Nvidia {
    Nvidia {
        uuid: policy.uuid.clone(),
        min_free_mib: policy.minimum_free_mib,
    }
}

pub(crate) async fn idle(policy: &GpuPolicy) -> bool {
    let card = board(policy);
    if !policy.valid()
        || account_gpu::contribution_allowed().is_err()
        || account_gpu::account_lease()
            .and_then(account_gpu::available)
            .is_err()
    {
        return false;
    }
    let (mem, pids) = tokio::join!(card.memory(), card.processes());
    mem.is_ok_and(|m| m.free_mib >= policy.minimum_free_mib) && pids.is_ok_and(|p| p.is_empty())
}

fn scope(profile: &GpuProfile, root: &Path) -> Result<String> {
    let meta = root.symlink_metadata()?;
    orange_protocol::request_digest(
        "shared-gpu-engine.v1",
        &(
            meta.dev(),
            meta.ino(),
            profile.digest().ok_or(BrokerError::Invalid)?,
        ),
    )
    .map_err(|_| BrokerError::Invalid)
}

fn check_marker(file: &File, v: &Residency, expected_scope: &str, complete: bool) -> Result<bool> {
    if v.scope != expected_scope {
        return Err(BrokerError::RecoveryRequired);
    }
    match account_gpu::read(file)? {
        Some(m)
            if m.grant == v.grant.grant_id
                && m.scope == expected_scope
                && m.free_mib == v.before =>
        {
            Ok(true)
        }
        None if complete => Ok(false),
        _ => Err(BrokerError::RecoveryRequired),
    }
}
fn report(
    profile: &GpuProfile,
    v: &Residency,
    stopped: &ProcessRecord,
    after: u32,
) -> Result<GpuCleanupEvidence> {
    if stopped.instance_id != v.instance || stopped.pid != Some(v.pid) {
        return Err(BrokerError::EvidenceRequired);
    }
    let mut report: GpuCleanupEvidence = serde_json::from_value(serde_json::json!({
        "schema_version":1,"grant":v.grant,"process":stopped,"profile":profile,
        "recovery":v.memory(after),"local_cleanup_digest":""
    }))
    .map_err(|_| BrokerError::Invalid)?;
    report.local_cleanup_digest = report.digest().ok_or(BrokerError::EvidenceRequired)?;
    Ok(report)
}

pub(crate) async fn initialize(
    broker: &mut Broker,
    journal: &mut ExecutionJournal,
    p: &GpuProfile,
    root: &Path,
    file: File,
) -> Result<bool> {
    let interrupted = journal
        .pending_gpu(p)
        .map_err(|_| BrokerError::RecoveryRequired)?;
    let Some((v, previous)) = interrupted else {
        let _account = account_gpu::available(file)?;
        if broker.slot(&p.policy.uuid)?.grant.is_some() {
            return Err(BrokerError::RecoveryRequired);
        }
        broker
            .reconcile(&p.policy.uuid, &probe(p, root, None))
            .await?;
        return Ok(false);
    };
    let marked = check_marker(&file, &v, &scope(p, root)?, previous.is_some())?;
    broker.check_gpu_recovery(&v.grant)?;
    // No PID-based killing or generation retry. A live engine lock or an
    // unconfirmed exit is deliberately left quarantined.
    let local = probe(p, root, Some(v.before));
    let (lock, saved) = local.evidence()?;
    let stopped = saved.ok_or(BrokerError::EvidenceRequired)?;
    let card = board(&p.policy);
    let (mem, processes) = tokio::try_join!(card.memory(), card.processes())?;
    if mem.total_mib != v.total || !processes.is_empty() {
        return Err(BrokerError::EvidenceRequired);
    }
    let fresh = report(p, &v, &stopped, mem.free_mib)?;
    if let Some(e) = &previous
        && (e.process.exit_code != stopped.exit_code || e.process.pid != stopped.pid)
    {
        return Err(BrokerError::Stale);
    }
    drop(lock);
    broker.reconcile(&p.policy.uuid, &local).await?;
    if previous.is_none() {
        journal
            .finish_gpu(
                &v.command,
                &fresh,
                "authority_lost",
                None,
                Some("OWNER_RESTARTED"),
            )
            .map_err(|_| BrokerError::RecoveryRequired)?;
    }
    if marked {
        account_gpu::confirmed(&file, &v.scope, &v.grant.grant_id)?;
    }
    journal
        .clear_gpu(&v.command, &v.grant)
        .map_err(|_| BrokerError::RecoveryRequired)?;
    Ok(true)
}

pub(crate) struct Reservation {
    lease: File,
    scope: String,
    profile: GpuProfile,
    pub(crate) monitor: Arc<Monitor>,
}
pub(crate) struct Monitor {
    pub(crate) board: Nvidia,
    policy: GpuPolicy,
    total: u32,
    baseline: u32,
    pid: AtomicU32,
    lowest: AtomicU32,
}
impl Monitor {
    // Query only the selected physical card. Check that the sole compute
    // process is the child we launched, never just an observed PID list.
    pub(crate) async fn sample(&self, pid: Option<u32>) -> Result<()> {
        let pid = pid
            .filter(|v| *v > 0)
            .ok_or(BrokerError::EvidenceRequired)?;
        let (m, processes) = tokio::try_join!(self.board.memory(), self.board.processes())?;
        if processes != [pid]
            || self.total != m.total_mib
            || !self
                .policy
                .permits_residency(pid, self.total, self.baseline, m.free_mib)
        {
            return Err(BrokerError::EvidenceRequired);
        }
        if self
            .pid
            .compare_exchange(0, pid, Ordering::SeqCst, Ordering::SeqCst)
            .is_err_and(|v| v != pid)
        {
            return Err(BrokerError::EvidenceRequired);
        }
        self.lowest.fetch_min(m.free_mib, Ordering::SeqCst);
        Ok(())
    }
}
impl Reservation {
    pub(crate) async fn acquire(profile: GpuProfile, root: &Path) -> Result<Self> {
        account_gpu::contribution_allowed()?;
        let lease = account_gpu::available(account_gpu::account_lease()?)?;
        let local = probe(&profile, root, None);
        local.evidence()?;
        let scope = scope(&profile, root)?;
        let card = board(&profile.policy);
        let (memory, processes) = tokio::try_join!(card.memory(), card.processes())?;
        if !processes.is_empty() || memory.free_mib < profile.policy.minimum_free_mib {
            return Err(BrokerError::Occupied);
        }
        // A local request may arrive while the driver is sampling.
        account_gpu::contribution_allowed()?;
        let monitor = Arc::new(Monitor {
            board: card,
            policy: profile.policy.clone(),
            total: memory.total_mib,
            baseline: memory.free_mib,
            pid: AtomicU32::new(0),
            lowest: AtomicU32::new(memory.free_mib),
        });
        Ok(Self {
            lease,
            scope,
            profile,
            monitor,
        })
    }
    pub(crate) fn checkpoint(
        &self,
        journal: &mut ExecutionJournal,
        command: &str,
        instance: &str,
        grant: &Grant,
    ) -> std::result::Result<(), ExecutionJournalError> {
        let m = &self.monitor;
        let v = Residency {
            command: command.into(),
            instance: instance.into(),
            scope: self.scope.clone(),
            grant: grant.clone(),
            pid: m.pid.load(Ordering::SeqCst),
            total: m.total,
            before: m.baseline,
            lowest: m.lowest.load(Ordering::SeqCst),
        };
        journal.observe_gpu(&v, &self.profile)
    }
    pub(crate) fn arm(&self, grant: &Grant) -> Result<()> {
        if grant.device_id != self.profile.policy.uuid
            || grant.mode != crate::broker::Holder::Remote
        {
            return Err(BrokerError::Invalid);
        }
        account_gpu::begin(
            &self.lease,
            &self.scope,
            &grant.grant_id,
            self.monitor.baseline,
        )
    }
    pub(crate) async fn release(
        &self,
        broker: &mut Broker,
        supervisor: &Supervisor,
        journal: &mut ExecutionJournal,
        root: &Path,
        grant: &Grant,
        process: &ProcessRecord,
    ) -> Result<GpuCleanupEvidence> {
        let m = &self.monitor;
        let local = probe(&self.profile, root, Some(m.baseline));
        let (_lock, saved) = local.evidence()?;
        let saved = saved.ok_or(BrokerError::EvidenceRequired)?;
        if saved.instance_id != process.instance_id
            || saved.pid != process.pid
            || saved.executable_sha256 != process.executable_sha256
            || saved.model_version != process.model_version
            || saved.exit_code != process.exit_code
        {
            return Err(BrokerError::EvidenceRequired);
        }
        let (mem, processes) = tokio::try_join!(m.board.memory(), m.board.processes())?;
        if mem.total_mib != m.total || !processes.is_empty() {
            return Err(BrokerError::EvidenceRequired);
        }
        let (v, previous) = journal
            .pending_gpu(&self.profile)
            .map_err(|_| BrokerError::RecoveryRequired)?
            .ok_or(BrokerError::RecoveryRequired)?;
        if previous.is_some() || v.grant != *grant {
            return Err(BrokerError::Stale);
        }
        check_marker(&self.lease, &v, &scope(&self.profile, root)?, false)?;
        let report = report(&self.profile, &v, process, mem.free_mib)?;
        drop(_lock);
        // Broker issues its own fresh challenge and samples the stopped
        // engine and board again before advancing the slot generation.
        broker.release(supervisor, grant, &local).await?;
        Ok(report)
    }
    pub(crate) fn recorded(&self, grant: &Grant) -> Result<()> {
        account_gpu::confirmed(&self.lease, &self.scope, &grant.grant_id)
    }
}
