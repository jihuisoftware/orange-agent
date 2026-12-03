use super::*;
use crate::checkpoints::{CheckpointError, CheckpointRef};
use rusqlite::Connection;

/// An explicit immutable source and the current head the caller reviewed.
/// A fork inherits only numeric checkpoint metadata and a separately supplied instruction.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ForkOrigin {
    pub schema_version: u8,
    pub parent_run: String,
    pub source: CheckpointRef,
    pub expected_head: CheckpointRef,
}

fn origin_error(error: CheckpointError) -> EngineError {
    match error {
        CheckpointError::Storage(e) => e.into(),
        CheckpointError::Forbidden => EngineError::Forbidden,
        CheckpointError::Conflict => JournalError::Conflict.into(),
        CheckpointError::Unresolved => EngineError::RecoveryRequired,
        _ => EngineError::Invalid,
    }
}

pub(crate) fn validate_fork_schema(db: &Connection) -> rusqlite::Result<()> {
    let count: u8 = db.query_row(
        "SELECT count(*) FROM sqlite_schema WHERE
        (type='table' AND name='runtime_forks') OR (type='index' AND name IN('runtime_forks_parent','runtime_fork_events'))
        OR (type='trigger' AND name IN ('immutable_fork','retain_fork','validate_fork'))",
        [],
        |r| r.get(0),
    )?;
    if count != 6 {
        return Err(rusqlite::Error::InvalidQuery);
    }
    // Verify both sides of the transaction before starting a new host epoch.
    let damaged: bool = db.query_row(
        "SELECT EXISTS(
        SELECT run_id FROM events WHERE kind='run.forked' GROUP BY run_id
        HAVING count(*)<>1 OR NOT EXISTS(SELECT 1 FROM runtime_forks WHERE child_run=events.run_id)
        UNION ALL SELECT f.child_run FROM runtime_forks f WHERE
         NOT EXISTS(SELECT 1 FROM events WHERE kind='run.forked' AND run_id=f.child_run)
         OR NOT EXISTS(SELECT 1 FROM runtime_checkpoints WHERE run_id=f.parent_run AND checkpoint_id=f.source_id AND record_hash=f.source_hash)
         OR NOT EXISTS(SELECT 1 FROM runtime_checkpoints WHERE run_id=f.parent_run AND checkpoint_id=f.reviewed_head_id AND record_hash=f.reviewed_head_hash)
         OR NOT EXISTS(SELECT 1 FROM runtime_runs WHERE run_id=f.child_run AND json_extract(config,'$.max_steps')=f.reserved_steps AND json_extract(config,'$.max_invocations')=f.reserved_invocations)
        UNION ALL SELECT parent_run FROM runtime_forks GROUP BY parent_run
        HAVING count(*)<>(SELECT count(*) FROM events WHERE kind='run.fork_budget_allocated' AND run_id=parent_run)
        UNION ALL SELECT run_id FROM events WHERE kind='run.fork_budget_allocated'
          AND NOT EXISTS(SELECT 1 FROM runtime_forks WHERE parent_run=events.run_id))",
        [],
        |row| row.get(0),
    )?;
    if damaged {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}

pub(super) fn effective_limits(
    db: &Connection,
    config: &RunConfig,
) -> Result<(u32, u32), EngineError> {
    let (steps, calls): (u32, u32) = db.query_row(
        "SELECT coalesce(sum(reserved_steps),0), coalesce(sum(reserved_invocations),0)
         FROM runtime_forks WHERE parent_run=?",
        [&config.run_id],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    Ok((
        config
            .max_steps
            .checked_sub(steps)
            .ok_or(EngineError::Invalid)?,
        config
            .max_invocations
            .checked_sub(calls)
            .ok_or(EngineError::Invalid)?,
    ))
}

pub(super) fn authorize(
    db: &Connection,
    child: &RunConfig,
    origin: &ForkOrigin,
    grant: &WorkspaceGrant,
    replay: bool,
) -> Result<(), EngineError> {
    crate::checkpoints::fork_source(
        db,
        &child.owner,
        &origin.parent_run,
        &origin.source,
        &origin.expected_head,
        replay,
    )
    .map_err(origin_error)?;
    let (raw, phase, steps, calls, resource): (String,String,u32,u32,String) = db.query_row(
        "SELECT rr.config,rr.phase,rr.steps,rr.invocations,w.resource FROM runtime_runs rr JOIN runtime_workspace_roots w USING(run_id)
        WHERE rr.run_id=?1 AND w.owner=?2 AND (w.workspace_id IS NULL OR EXISTS(
        SELECT 1 FROM local_workspaces l WHERE l.workspace_id=w.workspace_id AND l.owner=?2 AND l.active=1 AND l.version=w.consent_version))",
        params![origin.parent_run,child.owner],
        |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?)),
    ).optional()?.ok_or(EngineError::Forbidden)?;
    let (parent, verbatim) = verbatim::decode_config(&raw)?;
    if child.run_id == parent.run_id
        || child.owner != parent.owner
        || child.environment != parent.environment
        || child.policy != parent.policy
        || child.model_version != parent.model_version
        || child.max_output_tokens > parent.max_output_tokens
        || child.deadline_unix > parent.deadline_unix
        || resource != grant.resource_identity()
    {
        return Err(EngineError::Forbidden);
    }
    let privileged: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM runtime_memory_capabilities WHERE run_id=?1
        UNION ALL SELECT 1 FROM runtime_creation_capabilities WHERE run_id=?1 UNION ALL SELECT 1 FROM runtime_edit_capabilities WHERE run_id=?1
        UNION ALL SELECT 1 FROM runtime_skill_bindings WHERE run_id=?1 UNION ALL SELECT 1 FROM local_run_skills WHERE run_id=?1)",
        [&parent.run_id],
        |r| r.get(0),
    )?;
    if privileged || verbatim.is_some() {
        return Err(EngineError::Forbidden);
    }
    if replay {
        return Ok(());
    }
    if !matches!(phase.as_str(), "ready" | "completed") {
        return Err(EngineError::RecoveryRequired);
    }
    let (max_steps, max_calls) = effective_limits(db, &parent)?;
    if child.max_steps > max_steps.saturating_sub(steps)
        || child.max_invocations > max_calls.saturating_sub(calls)
    {
        return Err(JournalError::Conflict.into());
    }
    Ok(())
}

pub(super) fn record(
    tx: &Connection,
    child: &RunConfig,
    origin: &ForkOrigin,
) -> Result<(), EngineError> {
    tx.execute(
        "INSERT INTO runtime_forks(child_run,parent_run,source_id,source_hash,reviewed_head_id,reviewed_head_hash,
         reserved_steps,reserved_invocations) VALUES(?,?,?,?,?,?,?,?)",
        params![child.run_id,origin.parent_run,origin.source.checkpoint_id,origin.source.record_hash,origin.expected_head.checkpoint_id,origin.expected_head.record_hash,child.max_steps,child.max_invocations],
    )?;
    tx.execute(
        "INSERT INTO events(run_id,kind) VALUES(?,'run.fork_budget_allocated'),(?,'run.forked')",
        params![origin.parent_run, child.run_id],
    )?;
    Ok(())
}

impl Journal {
    /// Start a separate read-only-tool Run with a new identity, independent approvals and a portion of the parent's remaining budget.
    pub async fn fork_agent(
        &mut self,
        child: &RunConfig,
        origin: &ForkOrigin,
        instruction: String,
        grant: &WorkspaceGrant,
    ) -> Result<RunView, EngineError> {
        check_grant(child, grant)?;
        if origin.schema_version != 1
            || instruction.trim().is_empty()
            || !valid_id(&origin.parent_run)
        {
            return Err(EngineError::Invalid);
        }
        let point = self
            .read_checkpoint(
                &child.owner,
                &origin.parent_run,
                &origin.source.checkpoint_id,
            )
            .map_err(origin_error)?
            .ok_or(JournalError::Conflict)?;
        if CheckpointRef::from(&point) != origin.source {
            return Err(JournalError::Conflict.into());
        }
        let context = format!(
            "The user forked checkpoint {}. The parent had recorded {} steps and {} model invocations at that point.",
            point.depth, point.snapshot.steps, point.snapshot.invocations
        );
        let messages = vec![
            Message::plain(Role::System, context),
            Message::plain(Role::User, instruction),
        ];
        self.start_agent_protocol(
            child,
            messages,
            AgentAuthority::read(grant),
            false,
            1,
            StartBinding::Fork(origin),
        )?;
        self.agent_view_authorized(&child.owner, &child.run_id, grant)
            .await
    }
}
