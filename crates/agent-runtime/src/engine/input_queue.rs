//! User input can only enter a running agent at the next model dispatch boundary.
use super::{EngineError, Phase, RunConfig, forks, host_protocol};
use crate::{Journal, workspace::WorkspaceGrant};
use orange_protocol::agent_host::{
    HostCode, InputHistoryCursor, InputHistoryPage, InputId, InputReceipt, InputState,
    InvocationId, RunControl, RunRef,
};
use rusqlite::{
    Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior, params,
};
use std::sync::{Arc, Mutex, RwLock, Weak};

pub(crate) struct WriterLifetime {
    active: Arc<RwLock<bool>>,
    connection: std::cell::OnceCell<Arc<Mutex<Connection>>>,
}
impl Default for WriterLifetime {
    fn default() -> Self {
        Self {
            active: Arc::new(RwLock::new(true)),
            connection: std::cell::OnceCell::new(),
        }
    }
}
impl Drop for WriterLifetime {
    fn drop(&mut self) {
        *self.active.write().unwrap_or_else(|e| e.into_inner()) = false;
    }
}

/// A live, already-authorized local sender. No journal ownership or model execution is acquired.
pub struct InputSender(ScopedWriter);
pub(super) struct ScopedWriter {
    connection: Weak<Mutex<Connection>>,
    lifetime: Weak<RwLock<bool>>,
    writer_nonce: String,
    owner: String,
    target: RunRef,
    grant: WorkspaceGrant,
}
impl InputSender {
    pub fn queue(&self, id: &InputId, text: &str) -> Result<InputReceipt, HostCode> {
        self.0.write(|db, owner, target, grant, nonce| {
            enqueue(db, owner, target, grant, id, text, Some(nonce))
        })
    }
}
impl ScopedWriter {
    pub(super) fn write<T>(
        &self,
        action: impl FnOnce(
            &mut Connection,
            &str,
            &RunRef,
            &WorkspaceGrant,
            &str,
        ) -> Result<T, HostCode>,
    ) -> Result<T, HostCode> {
        let life = self.lifetime.upgrade().ok_or(HostCode::Forbidden)?;
        let live = life.read().map_err(|_| HostCode::StorageUnavailable)?;
        if !*live {
            return Err(HostCode::Forbidden);
        }
        let connection = self.connection.upgrade().ok_or(HostCode::Forbidden)?;
        let mut db = connection
            .lock()
            .map_err(|_| HostCode::StorageUnavailable)?;
        action(
            &mut db,
            &self.owner,
            &self.target,
            &self.grant,
            &self.writer_nonce,
        )
    }
}
impl Journal {
    pub fn input_sender(
        &self,
        owner: &str,
        target: &RunRef,
        grant: &WorkspaceGrant,
    ) -> Result<InputSender, HostCode> {
        Ok(InputSender(self.scoped_writer(owner, target, grant)?))
    }
    pub(super) fn scoped_writer(
        &self,
        owner: &str,
        target: &RunRef,
        grant: &WorkspaceGrant,
    ) -> Result<ScopedWriter, HostCode> {
        if !target.thread_id.as_str().starts_with("thread:") {
            return Err(HostCode::UnsupportedAction);
        }
        host_protocol::access(&self.connection, owner, target, grant)?;
        let nonce = writer_nonce(&self.connection)?;
        let channel = &self.input_lifetime.connection;
        if channel.get().is_none() {
            let db = Connection::open_with_flags(
                self.connection.path().ok_or(HostCode::StorageUnavailable)?,
                OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
            )
            .map_err(storage)?;
            db.execute_batch("PRAGMA foreign_keys=ON;PRAGMA synchronous=FULL;")
                .map_err(storage)?;
            db.busy_timeout(std::time::Duration::from_secs(2))
                .map_err(storage)?;
            if writer_nonce(&db)? != nonce {
                return Err(HostCode::Forbidden);
            }
            channel
                .set(Arc::new(Mutex::new(db)))
                .map_err(|_| HostCode::StorageUnavailable)?;
        }
        let connection = channel.get().ok_or(HostCode::StorageUnavailable)?;
        Ok(ScopedWriter {
            connection: Arc::downgrade(connection),
            lifetime: Arc::downgrade(&self.input_lifetime.active),
            writer_nonce: nonce,
            owner: owner.to_owned(),
            target: target.clone(),
            grant: grant.clone(),
        })
    }
}

pub(crate) fn preflight(db: &Connection) -> rusqlite::Result<()> {
    let valid:bool=db.query_row("SELECT (SELECT count(*) FROM sqlite_schema WHERE
        (type='table' AND name IN('agent_input_host','agent_run_inputs')) OR (type='index' AND name='pending_agent_inputs') OR
        (type='trigger' AND name IN('validate_agent_input','transition_agent_input','keep_agent_input','discard_terminal_agent_inputs','discard_revoked_agent_inputs','discard_workspace_agent_inputs')))=9
        AND (SELECT count(*) FROM agent_input_host WHERE singleton=1 AND length(writer_nonce)=32)=1
        AND NOT EXISTS(SELECT 1 FROM agent_run_inputs q LEFT JOIN agent_thread_runs t USING(run_id) LEFT JOIN runtime_runs rr USING(run_id)
            LEFT JOIN runtime_invocations i ON i.invocation=q.invocation
            WHERE t.owner IS NOT q.owner OR t.thread_id IS NOT q.thread_id OR rr.run_id IS NULL
            OR(q.state='applied' AND i.run_id IS NOT q.run_id)
            OR(q.state='queued' AND rr.phase NOT IN('ready','model_pending','tools_pending','awaiting_user')))",[],|r|r.get(0))?;
    if !valid {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}
fn storage(error: rusqlite::Error) -> HostCode {
    match error.sqlite_error_code() {
        Some(rusqlite::ErrorCode::DatabaseLocked | rusqlite::ErrorCode::DatabaseBusy) => {
            HostCode::Busy
        }
        _ => HostCode::StorageUnavailable,
    }
}
fn supported(db: &Connection) -> Result<(), HostCode> {
    let version: i64 = db
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .map_err(storage)?;
    if !(43..=crate::JOURNAL_SCHEMA_VERSION).contains(&version) {
        return Err(HostCode::UnsupportedVersion);
    }
    Ok(())
}
pub(super) fn writer_nonce(db: &Connection) -> Result<String, HostCode> {
    db.query_row(
        "SELECT writer_nonce FROM agent_input_host WHERE singleton=1",
        [],
        |r| r.get(0),
    )
    .map_err(storage)
}
fn phase(raw: String) -> Result<orange_protocol::agent_host::HostPhase, HostCode> {
    let value: Phase =
        serde_json::from_value(raw.into()).map_err(|_| HostCode::RecoveryRequired)?;
    Ok(host_protocol::phase(value))
}
pub(super) fn read_receipt(
    db: &Connection,
    target: &RunRef,
    id: &InputId,
) -> Result<InputReceipt, HostCode> {
    supported(db)?;
    let (state,inv,terminal):(String,Option<String>,Option<String>)=db.query_row(
        "SELECT state,invocation,disposition FROM agent_run_inputs WHERE run_id=? AND thread_id=? AND input_id=?",
        params![target.run_id.as_str(),target.thread_id.as_str(),id.as_str()],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional().map_err(storage)?.ok_or(HostCode::NotFound)?;
    decode_receipt(target, id, state, inv, terminal)
}
fn decode_receipt(
    target: &RunRef,
    id: &InputId,
    state: String,
    inv: Option<String>,
    terminal: Option<String>,
) -> Result<InputReceipt, HostCode> {
    let state: InputState =
        serde_json::from_value(state.into()).map_err(|_| HostCode::RecoveryRequired)?;
    Ok(InputReceipt {
        target: target.clone(),
        input_id: id.clone(),
        state,
        invocation_id: inv.map(InvocationId::try_from).transpose()?,
        terminal_phase: terminal.map(phase).transpose()?,
    })
}

pub(super) fn history(
    db: &Connection,
    target: &RunRef,
    cursor: Option<&InputHistoryCursor>,
    limit: u16,
) -> Result<InputHistoryPage, HostCode> {
    supported(db)?;
    let before = match cursor {
        Some(c) => Some(
            db.query_row(
                "SELECT seq FROM agent_run_inputs WHERE run_id=? AND thread_id=? AND input_id=?",
                params![
                    target.run_id.as_str(),
                    target.thread_id.as_str(),
                    c.before.as_str()
                ],
                |r| r.get::<_, i64>(0),
            )
            .optional()
            .map_err(storage)?
            .ok_or(HostCode::InvalidCursor)?,
        ),
        None => None,
    };
    let mut query=db.prepare("SELECT input_id,state,invocation,disposition FROM agent_run_inputs WHERE run_id=?1 AND thread_id=?2 AND (?3 IS NULL OR seq<?3) ORDER BY seq DESC LIMIT ?4").map_err(storage)?;
    let mut rows = query
        .query(params![
            target.run_id.as_str(),
            target.thread_id.as_str(),
            before,
            u32::from(limit) + 1
        ])
        .map_err(storage)?;
    let mut receipts = Vec::new();
    while let Some(row) = rows.next().map_err(storage)? {
        let id = InputId::try_from(row.get::<_, String>(0).map_err(storage)?)?;
        receipts.push(decode_receipt(
            target,
            &id,
            row.get(1).map_err(storage)?,
            row.get(2).map_err(storage)?,
            row.get(3).map_err(storage)?,
        )?);
    }
    let more = receipts.len() > usize::from(limit);
    receipts.truncate(usize::from(limit));
    let next = if more {
        Some(InputHistoryCursor {
            target: target.clone(),
            before: receipts
                .last()
                .ok_or(HostCode::RecoveryRequired)?
                .input_id
                .clone(),
        })
    } else {
        None
    };
    Ok(InputHistoryPage {
        target: target.clone(),
        receipts,
        next,
    })
}

pub(super) fn require_open(tx: &Connection, owner: &str, run: &str) -> Result<(), HostCode> {
    let format: i64 = tx
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .map_err(storage)?;
    if format >= 48
        && tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM agent_derived_runs WHERE run_id=?)",
                [run],
                |r| r.get::<_, bool>(0),
            )
            .map_err(storage)?
    {
        return Err(HostCode::UnsupportedAction);
    }
    let active:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM runs r JOIN runtime_runs rr USING(run_id) WHERE r.run_id=? AND r.owner=? AND r.active=1 AND rr.phase IN('ready','model_pending','tools_pending','awaiting_user') AND json_extract(rr.config,'$.deadline_unix')>unixepoch())",params![run,owner],|r|r.get(0)).map_err(storage)?;
    if !active {
        return Err(HostCode::RunClosed);
    }
    Ok(())
}
/// Return the content digest only when a new row may be inserted.
pub(super) fn admission(
    tx: &Connection,
    owner: &str,
    target: &RunRef,
    grant: &WorkspaceGrant,
    id: &InputId,
    text: &str,
) -> Result<Option<String>, HostCode> {
    host_protocol::access(tx, owner, target, grant)?;
    let digest = orange_protocol::request_digest("agent.run-input.v1", &(owner, target, id, text))
        .map_err(|_| HostCode::InvalidRequest)?;
    let run = target.run_id.as_str();
    let existing: Option<String> = tx
        .query_row(
            "SELECT content_digest FROM agent_run_inputs WHERE run_id=? AND input_id=?",
            params![run, id.as_str()],
            |r| r.get(0),
        )
        .optional()
        .map_err(storage)?;
    if let Some(existing) = existing {
        if existing != digest {
            return Err(HostCode::Conflict);
        }
        return Ok(None);
    }
    require_open(tx, owner, run)?;
    let (all,pending):(u32,u32)=tx.query_row("SELECT count(*),count(*) FILTER(WHERE state='queued') FROM agent_run_inputs WHERE run_id=?",[run],|r|Ok((r.get(0)?,r.get(1)?))).map_err(storage)?;
    if all >= 256 || pending >= 8 {
        return Err(HostCode::QueueFull);
    }
    Ok(Some(digest))
}
pub(super) fn enqueue(
    db: &mut Connection,
    owner: &str,
    target: &RunRef,
    grant: &WorkspaceGrant,
    id: &InputId,
    text: &str,
    expected_nonce: Option<&str>,
) -> Result<InputReceipt, HostCode> {
    if text.trim().is_empty() || text.len() > 8192 {
        return Err(HostCode::InvalidRequest);
    }
    if !target.thread_id.as_str().starts_with("thread:") {
        return Err(HostCode::UnsupportedAction);
    }
    let tx = db
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(storage)?;
    supported(&tx)?;
    if let Some(nonce) = expected_nonce
        && writer_nonce(&tx)? != nonce
    {
        return Err(HostCode::Forbidden);
    }
    let run = target.run_id.as_str();
    if let Some(digest) = admission(&tx, owner, target, grant, id, text)? {
        tx.execute("INSERT INTO agent_run_inputs(run_id,owner,thread_id,input_id,content_digest,body,state) VALUES(?,?,?,?,?,?,'queued')",params![run,owner,target.thread_id.as_str(),id.as_str(),digest,text]).map_err(storage)?;
        tx.execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'input.queued')",
            [run],
        )
        .map_err(storage)?;
    }
    let receipt = read_receipt(&tx, target, id)?;
    if grant.is_revoked() {
        return Err(HostCode::Forbidden);
    }
    tx.commit().map_err(storage)?;
    Ok(receipt)
}

pub(super) fn pending(
    db: &Connection,
    run: &str,
    owner: &str,
) -> Result<Vec<(i64, String)>, EngineError> {
    let mut query = db.prepare(
        "SELECT q.seq,q.body,q.content_digest,q.input_id,t.thread_id,t.owner,q.thread_id,q.owner
        FROM agent_run_inputs q LEFT JOIN agent_thread_runs t ON t.run_id=q.run_id
        WHERE q.run_id=? AND q.state='queued' ORDER BY q.seq LIMIT 9",
    )?;
    let mut rows = query.query([run])?;
    let mut inputs = Vec::new();
    while let Some(row) = rows.next()? {
        let seq: i64 = row.get(0)?;
        let text: String = row.get(1)?;
        let digest: String = row.get(2)?;
        let input_id: InputId = row
            .get::<_, String>(3)?
            .try_into()
            .map_err(|_| EngineError::RecoveryRequired)?;
        let thread: String = row.get(4)?;
        if row.get::<_, String>(5)? != owner
            || row.get::<_, String>(6)? != thread
            || row.get::<_, String>(7)? != owner
        {
            return Err(EngineError::RecoveryRequired);
        }
        let target = RunRef {
            run_id: run
                .to_owned()
                .try_into()
                .map_err(|_| EngineError::RecoveryRequired)?,
            thread_id: thread
                .try_into()
                .map_err(|_| EngineError::RecoveryRequired)?,
        };
        let expected = orange_protocol::request_digest(
            "agent.run-input.v1",
            &(owner, target, input_id, &text),
        )
        .map_err(|_| EngineError::RecoveryRequired)?;
        if digest != expected || inputs.len() == 8 || text.trim().is_empty() || text.len() > 8192 {
            return Err(EngineError::RecoveryRequired);
        }
        inputs.push((seq, text));
    }
    Ok(inputs)
}
pub(super) fn consume(
    tx: &Transaction<'_>,
    run: &str,
    invocation: &str,
    inputs: &[(i64, String)],
) -> Result<(), EngineError> {
    for (seq, _) in inputs {
        if tx.execute("UPDATE agent_run_inputs SET state='applied',invocation=?,body=NULL WHERE seq=? AND run_id=? AND state='queued'",params![invocation,seq,run])?!=1{return Err(EngineError::RecoveryRequired);}
        tx.execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'input.applied')",
            [run],
        )?;
    }
    Ok(())
}
pub(super) fn control(db: &Connection, target: &RunRef) -> Result<RunControl, HostCode> {
    supported(db)?;
    let run = target.run_id.as_str();
    let (cfg, raw, steps, invocations, reason): (String, String, u32, u32, Option<String>) = db
        .query_row(
            "SELECT config,phase,steps,invocations,failure FROM runtime_runs WHERE run_id=?",
            [run],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .map_err(storage)?;
    let cfg: RunConfig = serde_json::from_str(&cfg).map_err(|_| HostCode::RecoveryRequired)?;
    let (max_steps, max_invocations) =
        forks::effective_limits(db, &cfg).map_err(|_| HostCode::RecoveryRequired)?;
    let (committed,queued)=db.query_row("SELECT (SELECT count(*) FROM runtime_invocations WHERE run_id=? AND state='committed'),(SELECT count(*) FROM agent_run_inputs WHERE run_id=? AND state='queued')",params![run,run],|r|Ok((r.get(0)?,r.get(1)?))).map_err(storage)?;
    let stop_reason = match raw.as_str() {
        "completed" => Some("completed"),
        "cancelled" => Some("cancelled"),
        "failed" => Some("failed"),
        "recovery_required" => Some("recovery_required"),
        "limited" => Some(match reason.as_deref() {
            Some("deadline") => "deadline",
            Some("execution_budget") => "execution_budget",
            Some("context_budget") => "context_budget",
            _ => "resource_limit",
        }),
        _ => None,
    }
    .map(str::to_owned);
    Ok(RunControl {
        target: target.clone(),
        phase: super::pause::wire_phase(db, run, phase(raw)?)?,
        deadline_unix: cfg.deadline_unix.to_string(),
        steps,
        max_steps,
        model_invocations: invocations,
        max_model_invocations: max_invocations,
        committed_model_responses: committed,
        queued_inputs: queued,
        stop_reason,
    })
}
