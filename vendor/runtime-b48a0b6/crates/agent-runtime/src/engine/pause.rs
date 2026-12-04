//! Cooperative, scope-bound pause and explicit resume at durable dispatch boundaries.
use super::{Phase, host_protocol, input_queue};
use crate::{Journal, workspace::WorkspaceGrant};
use orange_protocol::agent_host::{HostCode, HostPhase, PauseId, PauseReceipt, PauseState, RunRef};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};

pub struct PauseSender(input_queue::ScopedWriter);
impl PauseSender {
    /// Request a pause without acquiring execution authority or interrupting an in-flight effect.
    pub fn request(&self, id: &PauseId) -> Result<PauseReceipt, HostCode> {
        self.0.write(|db, owner, target, grant, nonce| {
            request(db, owner, target, grant, id, Some(nonce))
        })
    }
}
impl Journal {
    pub fn pause_sender(
        &self,
        owner: &str,
        target: &RunRef,
        grant: &WorkspaceGrant,
    ) -> Result<PauseSender, HostCode> {
        Ok(PauseSender(self.scoped_writer(owner, target, grant)?))
    }
}
pub(crate) fn preflight(db: &Connection) -> rusqlite::Result<()> {
    let ok:bool=db.query_row("SELECT (SELECT count(*) FROM sqlite_schema WHERE
      (type='table' AND name='agent_pause_receipts') OR (type='index' AND name='active_agent_pause') OR(type='view' AND name='agent_pause_busy_effects') OR
      (type='trigger' AND name IN('validate_agent_pause','transition_agent_pause','retain_agent_pause','publish_new_pause','publish_pause_transition','pause_after_run_boundary','pause_after_effect_receipt','pause_on_revocation','pause_model_barrier','pause_effect_barrier')))=13
      AND NOT EXISTS(SELECT 1 FROM agent_pause_receipts p LEFT JOIN agent_thread_runs t USING(run_id) LEFT JOIN runtime_runs r USING(run_id) LEFT JOIN runs a USING(run_id)
      WHERE t.run_id IS NULL OR substr(t.thread_id,1,7)!='thread:' OR
        (p.state IN('requested','paused') AND (a.active IS NOT 1 OR r.phase NOT IN('ready','model_pending','tools_pending','awaiting_user'))) OR
        (p.state='paused' AND EXISTS(SELECT 1 FROM agent_pause_busy_effects b WHERE b.run_id=p.run_id)))",[],|r|r.get(0))?;
    if !ok {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}
fn store(e: rusqlite::Error) -> HostCode {
    if matches!(
        e.sqlite_error_code(),
        Some(rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked)
    ) {
        HostCode::Busy
    } else {
        HostCode::StorageUnavailable
    }
}
fn format(db: &Connection) -> rusqlite::Result<i64> {
    db.query_row("PRAGMA user_version", [], |r| r.get(0))
}
pub(crate) fn held(db: &Connection, run: &str) -> rusqlite::Result<bool> {
    db.query_row("SELECT EXISTS(SELECT 1 FROM agent_pause_receipts WHERE run_id=? AND state IN('requested','paused'))",[run],|r|r.get(0))
}
fn active(db: &Connection, run: &str) -> rusqlite::Result<Option<String>> {
    db.query_row(
        "SELECT state FROM agent_pause_receipts WHERE run_id=? AND state IN('requested','paused')",
        [run],
        |r| r.get(0),
    )
    .optional()
}
pub(super) fn display_phase(
    db: &Connection,
    run: &str,
    underlying: Phase,
) -> rusqlite::Result<Phase> {
    if !matches!(
        underlying,
        Phase::Ready | Phase::ToolsPending | Phase::AwaitingUser | Phase::ModelPending
    ) || format(db)? < 45
    {
        return Ok(underlying);
    }
    Ok(match active(db, run)?.as_deref() {
        Some("requested") => Phase::PausePending,
        Some("paused") => Phase::Paused,
        _ => underlying,
    })
}
pub(super) fn wire_phase(
    db: &Connection,
    run: &str,
    underlying: HostPhase,
) -> Result<HostPhase, HostCode> {
    if !matches!(
        underlying,
        HostPhase::Ready
            | HostPhase::ToolsPending
            | HostPhase::AwaitingUser
            | HostPhase::ModelPending
    ) || format(db).map_err(store)? < 45
    {
        return Ok(underlying);
    }
    Ok(match active(db, run).map_err(store)?.as_deref() {
        Some("requested") => HostPhase::PausePending,
        Some("paused") => HostPhase::Paused,
        _ => underlying,
    })
}
pub(super) fn receipt(
    db: &Connection,
    target: &RunRef,
    id: &PauseId,
) -> Result<PauseReceipt, HostCode> {
    if format(db).map_err(store)? < 45 {
        return Err(HostCode::UnsupportedVersion);
    }
    let (state, reason): (String, Option<String>) = db
        .query_row(
            "SELECT state,end_reason FROM agent_pause_receipts WHERE run_id=? AND pause_id=?",
            params![target.run_id.as_str(), id.as_str()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(store)?
        .ok_or(HostCode::NotFound)?;
    let state = serde_json::from_value(state.into()).map_err(|_| HostCode::RecoveryRequired)?;
    Ok(PauseReceipt {
        target: target.clone(),
        pause_id: id.clone(),
        state,
        end_reason: reason,
    })
}
pub(super) fn current(db: &Connection, target: &RunRef) -> Result<Option<PauseReceipt>, HostCode> {
    if format(db).map_err(store)? < 45 {
        return Err(HostCode::UnsupportedVersion);
    }
    let id:Option<String>=db.query_row("SELECT pause_id FROM agent_pause_receipts WHERE run_id=? AND state IN('requested','paused')",[target.run_id.as_str()],|r|r.get(0)).optional().map_err(store)?;
    id.map(|s| {
        receipt(
            db,
            target,
            &s.try_into().map_err(|_| HostCode::RecoveryRequired)?,
        )
    })
    .transpose()
}
pub(super) fn check(
    db: &Connection,
    owner: &str,
    target: &RunRef,
    grant: &WorkspaceGrant,
    id: &PauseId,
    resume: bool,
) -> Result<Option<PauseReceipt>, HostCode> {
    host_protocol::access(db, owner, target, grant)?;
    if !target.thread_id.as_str().starts_with("thread:") {
        return Err(HostCode::UnsupportedAction);
    }
    if format(db).map_err(store)? < 45 {
        if resume {
            return Err(HostCode::NotFound);
        }
    } else {
        match receipt(db, target, id) {
            Ok(row) if resume && row.state == PauseState::Requested => return Err(HostCode::Busy),
            Ok(row) => return Ok(Some(row)),
            Err(HostCode::NotFound) if !resume => {}
            Err(e) => return Err(e),
        }
        if held(db, target.run_id.as_str()).map_err(store)? {
            return Err(HostCode::Conflict);
        }
        let n: i64 = db
            .query_row(
                "SELECT count(*) FROM agent_pause_receipts WHERE run_id=?",
                [target.run_id.as_str()],
                |r| r.get(0),
            )
            .map_err(store)?;
        if n >= 256 {
            return Err(HostCode::QueueFull);
        }
    }
    input_queue::require_open(db, owner, target.run_id.as_str())?;
    Ok(None)
}
pub(super) fn request(
    db: &mut Connection,
    owner: &str,
    target: &RunRef,
    grant: &WorkspaceGrant,
    id: &PauseId,
    nonce: Option<&str>,
) -> Result<PauseReceipt, HostCode> {
    let tx = db
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(store)?;
    if let Some(nonce) = nonce
        && input_queue::writer_nonce(&tx)? != nonce
    {
        return Err(HostCode::Forbidden);
    }
    if check(&tx, owner, target, grant, id, false)?.is_none() {
        let run = target.run_id.as_str();
        tx.execute("INSERT INTO agent_pause_receipts(run_id,pause_id,state) VALUES(?1,?2,CASE WHEN EXISTS(SELECT 1 FROM agent_pause_busy_effects WHERE run_id=?1) THEN 'requested' ELSE 'paused' END)",params![run,id.as_str()]).map_err(store)?;
    }
    let out = receipt(&tx, target, id)?;
    if grant.is_revoked() {
        return Err(HostCode::Forbidden);
    }
    tx.commit().map_err(store)?;
    Ok(out)
}
pub(super) fn resume(
    j: &mut Journal,
    owner: &str,
    target: &RunRef,
    grant: &WorkspaceGrant,
    id: &PauseId,
) -> Result<PauseReceipt, HostCode> {
    let tx = j
        .connection
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(store)?;
    let original = check(&tx, owner, target, grant, id, true)?.ok_or(HostCode::NotFound)?;
    if original.state != PauseState::Paused {
        if grant.is_revoked() {
            return Err(HostCode::Forbidden);
        }
        return Ok(original);
    }
    match input_queue::require_open(&tx, owner, target.run_id.as_str()) {
        Ok(()) => {}
        Err(HostCode::RunClosed) => {
            let expired:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM runtime_runs rr JOIN runs r USING(run_id) WHERE r.run_id=? AND r.owner=? AND r.active=1 AND rr.phase IN('ready','tools_pending','awaiting_user') AND json_extract(rr.config,'$.deadline_unix')<=unixepoch())",params![target.run_id.as_str(),owner],|r|r.get(0)).map_err(store)?;
            if !expired {
                return Err(HostCode::RunClosed);
            }
            drop(tx);
            j.stop_agent(target.run_id.as_str(), "limited", "deadline")
                .map_err(|_| HostCode::RecoveryRequired)?;
            return receipt(&j.connection, target, id);
        }
        Err(e) => return Err(e),
    }
    tx.execute("UPDATE agent_pause_receipts SET state='resumed' WHERE run_id=? AND pause_id=? AND state='paused'",params![target.run_id.as_str(),id.as_str()]).map_err(store)?;
    if grant.is_revoked() {
        return Err(HostCode::Forbidden);
    }
    let out = receipt(&tx, target, id)?;
    tx.commit().map_err(store)?;
    Ok(out)
}
