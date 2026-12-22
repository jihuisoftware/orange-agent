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

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum ForkLimit {
    #[error("the maximum fork depth is two")]
    Depth,
    #[error("this root already allocated eight child Runs")]
    Lifetime,
    #[error("this root already has four occupied child slots")]
    Concurrent,
    #[error("the earlier fork tree needs reconciliation")]
    Quarantined,
}
#[derive(Serialize, Debug, PartialEq, Eq)]
pub struct ForkFamily {
    pub schema_version: u32,
    pub root_run: String,
    pub depth: u32,
    pub children: u32,
    pub occupied: u32,
    pub quarantined: bool,
    pub maximum_depth: u32,
    pub maximum_children: u32,
    pub maximum_occupied: u32,
    pub remaining_steps: u32,
    pub remaining_invocations: u32,
}

pub(crate) fn validate_fork_family(db: &Connection) -> rusqlite::Result<()> {
    let objects:u8=db.query_row("SELECT count(*) FROM sqlite_schema WHERE
        (type='table' AND name IN ('runtime_fork_positions','runtime_fork_fences','runtime_fork_quarantines'))
        OR (type='index' AND name='runtime_fork_family')
        OR (type='view' AND name IN ('runtime_fork_capacity','runtime_fork_occupied'))
        OR (type='trigger' AND name IN ('guard_fork_capacity','index_fork_position','immutable_fork_position','retain_fork_position',
            'immutable_fork_fence','retain_fork_fence','immutable_fork_quarantine','retain_fork_quarantine','apply_fork_fence','propagate_fork_revocation'))",
        [],|row| row.get(0))?;
    if objects != 16 {
        return Err(rusqlite::Error::InvalidQuery);
    }
    let damaged:bool=db.query_row("SELECT EXISTS(
        SELECT 1 FROM runtime_forks f LEFT JOIN runtime_fork_positions c ON c.child_run=f.child_run
        LEFT JOIN runtime_fork_positions p ON p.child_run=f.parent_run
        WHERE c.root_run IS NULL OR c.root_run<>coalesce(p.root_run,f.parent_run) OR c.depth<>coalesce(p.depth,0)+1
        UNION ALL SELECT 1 FROM runtime_forks f JOIN runs p ON p.run_id=f.parent_run
        WHERE p.active=0 AND NOT EXISTS(SELECT 1 FROM runtime_fork_fences WHERE child_run=f.child_run)
        UNION ALL SELECT 1 FROM runtime_fork_positions p JOIN runtime_fork_quarantines q USING(root_run)
        WHERE NOT EXISTS(SELECT 1 FROM runtime_fork_fences WHERE child_run=p.child_run)
        UNION ALL SELECT 1 FROM runtime_fork_fences f JOIN runs r ON r.run_id=f.child_run WHERE r.active=1
        UNION ALL SELECT 1 FROM runtime_fork_positions p WHERE NOT EXISTS(SELECT 1 FROM runtime_forks f WHERE f.child_run=p.child_run)
        UNION ALL SELECT 1 FROM runtime_fork_positions p WHERE NOT EXISTS(SELECT 1 FROM runtime_fork_quarantines q WHERE q.root_run=p.root_run)
            GROUP BY p.root_run HAVING max(p.depth)>2 OR count(*)>8 OR (SELECT count(*) FROM runtime_fork_occupied a WHERE a.root_run=p.root_run)>4
        )",[],|r|r.get(0))?;
    if damaged {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}

fn family(db: &Connection, run: &str) -> Result<ForkFamily, EngineError> {
    let view=db.query_row(
        "SELECT root_run,depth,children,occupied,quarantined,remaining_steps,remaining_invocations FROM runtime_fork_capacity WHERE run_id=?",
        [run],
        |r|Ok(ForkFamily{
            schema_version:1,root_run:r.get(0)?,depth:r.get(1)?,children:r.get(2)?,occupied:r.get(3)?,quarantined:r.get(4)?,
            maximum_depth:2,maximum_children:8,maximum_occupied:4,remaining_steps:r.get(5)?,remaining_invocations:r.get(6)?,
        }),
    )?;
    Ok(view)
}
pub(crate) fn family_for_owner(
    db: &Connection,
    owner: &str,
    run: &str,
) -> Result<ForkFamily, EngineError> {
    let tx = db.unchecked_transaction()?;
    let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version < 39 {
        return Err(JournalError::UnsupportedVersion.into());
    }
    crate::checkpoints::owner_live(&tx, owner, run).map_err(origin_error)?;
    let view = family(&tx, run)?;
    tx.commit()?;
    Ok(view)
}
impl Journal {
    pub fn fork_family(&self, owner: &str, run: &str) -> Result<ForkFamily, EngineError> {
        family_for_owner(&self.connection, owner, run)
    }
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
    derived: bool,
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
    let (raw, phase, resource): (String,String,String) = db.query_row(
        "SELECT rr.config,rr.phase,w.resource FROM runtime_runs rr JOIN runtime_workspace_roots w USING(run_id)
        WHERE rr.run_id=?1 AND w.owner=?2 AND (w.workspace_id IS NULL OR EXISTS(
        SELECT 1 FROM local_workspaces l WHERE l.workspace_id=w.workspace_id AND l.owner=?2 AND l.active=1 AND l.version=w.consent_version))",
        params![origin.parent_run,child.owner],
        |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?)),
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
        UNION ALL SELECT 1 FROM runtime_skill_bindings WHERE run_id=?1 UNION ALL SELECT 1 FROM local_run_skills WHERE run_id=?1 UNION ALL SELECT 1 FROM runtime_runs WHERE run_id=?1 AND model_route IS NOT NULL AND NOT ?2)",
        params![parent.run_id,derived],
        |r| r.get(0),
    )?;
    if privileged || verbatim.is_some() || super::quoted::paths(db, &parent.run_id)?.is_some() {
        return Err(EngineError::Forbidden);
    }
    let capacity = family(db, &origin.parent_run)?;
    if capacity.quarantined {
        return Err(ForkLimit::Quarantined.into());
    }
    if replay {
        return Ok(());
    }
    if capacity.depth >= 2 {
        return Err(ForkLimit::Depth.into());
    }
    if capacity.children >= 8 {
        return Err(ForkLimit::Lifetime.into());
    }
    if capacity.occupied >= 4 {
        return Err(ForkLimit::Concurrent.into());
    }
    if !matches!(phase.as_str(), "ready" | "completed") {
        return Err(EngineError::RecoveryRequired);
    }
    if child.max_steps > capacity.remaining_steps
        || child.max_invocations > capacity.remaining_invocations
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
