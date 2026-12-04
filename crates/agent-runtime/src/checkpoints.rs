//! Immutable checkpoints of already committed Agent state. No message, tool argument, result,
//! workspace path or credential is copied. A checkpoint cannot issue or renew a tool approval.
use crate::{Journal, skills};
use orange_protocol::{request_digest, valid_digest, valid_id};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Debug, thiserror::Error)]
pub enum CheckpointError {
    #[error("invalid checkpoint identifier")]
    Invalid,
    #[error("checkpoint unavailable to this owner or template")]
    Forbidden,
    #[error("checkpoint head changed")]
    Conflict,
    #[error("checkpoint differs from current committed state")]
    Stale,
    #[error("checkpoint format, template or lineage cannot be reconciled")]
    Incompatible,
    #[error("unfinished model or tool effects need separate reconciliation")]
    Unresolved,
    #[error("checkpoint database failure")]
    Storage(#[from] rusqlite::Error),
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct PendingDecision {
    pub operation_id: String,
    pub approval_recorded: bool,
    pub binding_hash: String,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Snapshot {
    pub schema_version: u32,
    pub projection_version: u32,
    pub journal_schema_version: u32,
    pub event_watermark: i64,
    pub template_hash: String,
    pub phase: String,
    pub steps: u32,
    pub invocations: u32,
    pub active_invocation: Option<String>,
    pub pending_approvals: Vec<PendingDecision>,
    pub pending_question_id: Option<String>,
    pub unresolved_effects: bool,
    pub state_hash: String,
}
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct Checkpoint {
    pub run_id: String,
    pub checkpoint_id: String,
    pub parent_checkpoint_id: Option<String>,
    pub depth: i64,
    pub record_hash: String,
    pub snapshot: Snapshot,
}
/// Identifies an immutable position in one Run's verified chain.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CheckpointRef {
    pub checkpoint_id: String,
    pub record_hash: String,
}
impl From<&Checkpoint> for CheckpointRef {
    fn from(row: &Checkpoint) -> Self {
        Self {
            checkpoint_id: row.checkpoint_id.clone(),
            record_hash: row.record_hash.clone(),
        }
    }
}

/// A continuation keeps its initial upper bound even if a newer checkpoint is saved.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CheckpointCursor {
    pub schema_version: u8,
    pub run_id: String,
    pub anchor: CheckpointRef,
    pub before: CheckpointRef,
}

#[derive(Debug, Serialize)]
pub struct CheckpointPage {
    pub schema_version: u8,
    pub run_id: String,
    pub anchor: Option<CheckpointRef>,
    pub checkpoints: Vec<Checkpoint>,
    pub next_cursor: Option<CheckpointCursor>,
}

type Result<T> = std::result::Result<T, CheckpointError>;

fn digest<T: Serialize>(kind: &str, value: &T) -> Result<String> {
    request_digest(kind, value).map_err(|_| CheckpointError::Incompatible)
}

pub(crate) fn owner_live(db: &Connection, owner: &str, run: &str) -> Result<()> {
    let found:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM runs r JOIN runtime_runs USING(run_id) WHERE r.run_id=? AND r.owner=? AND r.active=1)",
        params![run,owner],|r|r.get(0))?;
    if !found {
        return Err(CheckpointError::Forbidden);
    }
    let withdrawn: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM run_workspaces r JOIN local_workspaces w USING(workspace_id)
        WHERE r.run_id=?1 AND (w.active=0 OR w.owner<>?2))
        OR EXISTS(SELECT 1 FROM runtime_memory_capabilities c LEFT JOIN memory_scopes s USING(scope_id) WHERE c.run_id=?1 AND
            (s.scope_id IS NULL OR s.enabled=0 OR c.scope_revision<>s.revision OR (s.owner<>?2 AND NOT EXISTS(
            SELECT 1 FROM memory_members m WHERE m.scope_id=c.scope_id AND m.principal=?2 AND
            (m.access='write' OR (c.can_write=0 AND m.access='read'))))))",
        params![run, owner],
        |r| r.get(0),
    )?;
    if withdrawn
        || skills::for_run(db, run)
            .map_err(|_| CheckpointError::Incompatible)?
            .is_some_and(|s| !s.current)
    {
        return Err(CheckpointError::Forbidden);
    }
    Ok(())
}

pub(crate) fn fork_source(
    db: &Connection,
    owner: &str,
    run: &str,
    source: &CheckpointRef,
    expected: &CheckpointRef,
    replay: bool,
) -> Result<Checkpoint> {
    owner_live(db, owner, run)?;
    let latest = head(db, run)?.ok_or(CheckpointError::Conflict)?;
    if !replay && CheckpointRef::from(&latest) != *expected {
        return Err(CheckpointError::Conflict);
    }
    let selected = record(db, run, &source.checkpoint_id)?.ok_or(CheckpointError::Conflict)?;
    if CheckpointRef::from(&selected) != *source {
        return Err(CheckpointError::Conflict);
    }
    Ok(selected)
}

fn bound_template_hash(db: &Connection, run: &str) -> Result<String> {
    let mut q=db.prepare("SELECT b.digest,v.document,1 FROM runtime_skill_bindings b LEFT JOIN skill_versions v USING(digest) WHERE b.run_id=?1
        UNION ALL SELECT b.digest,p.document,p.installed FROM local_run_skills b LEFT JOIN local_skill_packages p USING(owner,package_id,digest) WHERE b.run_id=?1")?;
    let mut rs = q.query([run])?;
    let Some(row) = rs.next()? else {
        return digest(
            "orange.agent.checkpoint-template.v1",
            &"builtin.local-agent.v1",
        );
    };
    let hash: String = row.get(0)?;
    let doc: Option<String> = row.get(1)?;
    let installed: bool = row.get(2)?;
    if !valid_digest(&hash) || rs.next()?.is_some() {
        return Err(CheckpointError::Incompatible);
    }
    match doc {
        Some(body) => {
            let template: skills::SkillTemplate =
                serde_json::from_str(&body).map_err(|_| CheckpointError::Incompatible)?;
            if template
                .pin()
                .map_err(|_| CheckpointError::Incompatible)?
                .digest
                != hash
            {
                return Err(CheckpointError::Incompatible);
            }
        }
        None if installed => return Err(CheckpointError::Incompatible),
        None => {}
    }
    Ok(hash)
}

fn snapshot(db: &Connection, run: &str) -> Result<Snapshot> {
    let template = bound_template_hash(db, run)?;
    let mut query=db.prepare("SELECT o.operation_id,o.argument_digest,o.tool_version,o.environment,a.actor,a.argument_digest,a.policy,a.expires_at,a.environment,p.execution_digest,c.revision,c.document_digest
        FROM operations o LEFT JOIN approvals a USING(operation_id) LEFT JOIN runtime_tool_approvals p ON p.operation_id=o.operation_id
        LEFT JOIN runtime_tool_catalogs c ON c.invocation=o.invocation WHERE o.run_id=? AND o.state='intended' AND o.requires_approval=1 AND o.context_applied=0 ORDER BY o.operation_id")?;
    let mut pending = Vec::new();
    let mut rows = query.query([run])?;
    while let Some(r) = rows.next()? {
        let id: String = r.get(0)?;
        let actor: Option<String> = r.get(4)?;
        let hash = digest(
            "orange.agent.checkpoint-approval-binding.v1",
            &(
                &id,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                &actor,
                r.get::<_, Option<String>>(5)?,
                r.get::<_, Option<String>>(6)?,
                r.get::<_, Option<i64>>(7)?,
                r.get::<_, Option<String>>(8)?,
                r.get::<_, Option<String>>(9)?,
                r.get::<_, Option<String>>(10)?,
                r.get::<_, Option<String>>(11)?,
            ),
        )?;
        pending.push(PendingDecision {
            operation_id: id,
            approval_recorded: actor.is_some(),
            binding_hash: hash,
        });
    }
    let (phase,steps,invocations,active,question,unresolved,watermark,private_hash)=db.query_row(
        "SELECT phase,steps,invocations,active_invocation,(SELECT question_id FROM runtime_questions WHERE run_id=?1 AND state='pending'),
            EXISTS(SELECT 1 FROM operations WHERE run_id=?1 AND state IN ('dispatching','unknown') AND context_applied=0),
            coalesce((SELECT max(seq) FROM events WHERE run_id=?1),0),config_digest,config,messages,final_text,failure FROM runtime_runs WHERE run_id=?1",
        [run],|r|{
            // Hash exact stored projection bytes without persisting a second copy of their contents.
            let mut hash=Sha256::new();
            for column in 7..=11 {
                match r.get_ref(column)? {
                    rusqlite::types::ValueRef::Text(bytes)=>{hash.update([1]);hash.update((bytes.len() as u64).to_be_bytes());hash.update(bytes);}
                    rusqlite::types::ValueRef::Null=>hash.update([0]),
                    other=>return Err(rusqlite::Error::InvalidColumnType(column,"checkpoint projection".into(),other.data_type())),
                }
            }
            Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?,r.get(6)?,hex::encode(hash.finalize())))
        })?;
    Ok(Snapshot {
        schema_version: 1,
        journal_schema_version: crate::JOURNAL_SCHEMA_VERSION as u32,
        projection_version: 1,
        event_watermark: watermark,
        template_hash: template,
        phase,
        steps,
        invocations,
        active_invocation: active,
        pending_approvals: pending,
        pending_question_id: question,
        unresolved_effects: unresolved,
        state_hash: private_hash,
    })
}

// The journal container changed in v38. Both versions use exactly the same snapshot projection.
fn equivalent_snapshot(a: &Snapshot, b: &Snapshot) -> bool {
    let mut normalized = a.clone();
    normalized.journal_schema_version = b.journal_schema_version;
    normalized == *b
}

fn fingerprint(
    run: &str,
    id: &str,
    parent: Option<&str>,
    previous_hash: Option<&str>,
    depth: i64,
    raw: &str,
) -> Result<String> {
    digest(
        "orange.agent.checkpoint-record.v1",
        &(run, id, parent, previous_hash, depth, raw),
    )
}

fn checked_row(r: &rusqlite::Row<'_>) -> Result<Checkpoint> {
    let (run, id, parent, previous_hash, depth, record_hash, raw): (
        String,
        String,
        Option<String>,
        Option<String>,
        i64,
        String,
        String,
    ) = (
        r.get(0)?,
        r.get(1)?,
        r.get(2)?,
        r.get(3)?,
        r.get(4)?,
        r.get(5)?,
        r.get(6)?,
    );
    let contents: Snapshot =
        serde_json::from_str(&raw).map_err(|_| CheckpointError::Incompatible)?;
    if contents.schema_version != 1
        || contents.projection_version != 1
        || !(37..=crate::JOURNAL_SCHEMA_VERSION as u32).contains(&contents.journal_schema_version)
        || contents.event_watermark < 0
        || !valid_digest(&contents.template_hash)
        || !valid_digest(&contents.state_hash)
        || !valid_id(&id)
        || !valid_id(&run)
        || fingerprint(
            &run,
            &id,
            parent.as_deref(),
            previous_hash.as_deref(),
            depth,
            &raw,
        )? != record_hash
    {
        return Err(CheckpointError::Incompatible);
    }
    Ok(Checkpoint {
        run_id: run,
        checkpoint_id: id,
        parent_checkpoint_id: parent,
        depth,
        record_hash,
        snapshot: contents,
    })
}
const SELECT_RECORD: &str = "SELECT run_id,checkpoint_id,parent_id,parent_hash,depth,record_hash,snapshot FROM runtime_checkpoints";

/// This check runs before startup reconciliation on journals that already use this format.
pub(crate) fn preflight(db: &Connection) -> Result<()> {
    let format: (i64, i64) = db.query_row(
        "SELECT format,projection FROM runtime_checkpoint_format WHERE singleton=1",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if format != (1, 1) {
        return Err(CheckpointError::Incompatible);
    }
    let orphan:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM runtime_checkpoint_heads h LEFT JOIN runtime_runs r USING(run_id) WHERE r.run_id IS NULL)
        OR EXISTS(SELECT 1 FROM runtime_checkpoints c LEFT JOIN runtime_checkpoint_heads h USING(run_id) WHERE h.run_id IS NULL)",[],|r|r.get(0))?;
    if orphan {
        return Err(CheckpointError::Incompatible);
    }
    let mut runs = db.prepare("SELECT run_id FROM runtime_checkpoint_heads ORDER BY run_id")?;
    for run in runs.query_map([], |r| r.get::<_, String>(0))? {
        head(db, &run?)?.ok_or(CheckpointError::Incompatible)?;
    }
    Ok(())
}

fn record(db: &Connection, run: &str, id: &str) -> Result<Option<Checkpoint>> {
    let mut q = db.prepare_cached(&format!(
        "{SELECT_RECORD} WHERE run_id=? AND checkpoint_id=?"
    ))?;
    let mut rows = q.query(params![run, id])?;
    rows.next()?.map(checked_row).transpose()
}
fn head(db: &Connection, run: &str) -> Result<Option<Checkpoint>> {
    let saved: Option<(String, String, i64)> = db
        .query_row(
            "SELECT checkpoint_id,record_hash,depth FROM runtime_checkpoint_heads WHERE run_id=?",
            [run],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    let template = bound_template_hash(db, run)?;
    let mut q = db.prepare_cached(&format!("{SELECT_RECORD} WHERE run_id=? ORDER BY depth"))?;
    let mut rows = q.query([run])?;
    let mut last: Option<Checkpoint> = None;
    while let Some(row) = rows.next()? {
        let current = checked_row(row)?;
        if current.snapshot.template_hash != template {
            return Err(CheckpointError::Incompatible);
        }
        let parent_hash: Option<String> = row.get(3)?;
        if current.depth != last.as_ref().map_or(1, |p| p.depth.saturating_add(1))
            || current.parent_checkpoint_id.as_deref()
                != last.as_ref().map(|p| p.checkpoint_id.as_str())
            || parent_hash.as_deref() != last.as_ref().map(|p| p.record_hash.as_str())
        {
            return Err(CheckpointError::Incompatible);
        }
        last = Some(current);
    }
    if saved.as_ref().map(|(i, h, d)| (i, h, *d))
        != last
            .as_ref()
            .map(|p| (&p.checkpoint_id, &p.record_hash, p.depth))
    {
        return Err(CheckpointError::Incompatible);
    }
    Ok(last)
}

// Older-schema fixtures remove all later objects before reopening the journal.
#[cfg(test)]
macro_rules! historical_fixture_sql {
    ($sql:literal)=>{concat!(
        "DROP TRIGGER capture_invocation_attribution; DROP TABLE agent_invocation_attributions; DROP TABLE agent_derived_runs; DROP TABLE agent_invocation_baseline; ",
        "DROP TRIGGER keep_run_model_route; ALTER TABLE runtime_runs DROP COLUMN model_route; ",
        "DROP TABLE agent_quote_answers; DROP TRIGGER keep_quoted_paths; ALTER TABLE runtime_runs DROP COLUMN quoted_paths; ",
        "DROP TRIGGER pause_after_run_boundary; DROP TRIGGER pause_after_effect_receipt; DROP TRIGGER pause_on_revocation; DROP TRIGGER pause_model_barrier; DROP TRIGGER pause_effect_barrier; DROP TABLE agent_pause_receipts; DROP VIEW agent_pause_busy_effects; ",
        "DROP TABLE agent_tool_view_snapshots; DROP TABLE agent_tool_view_changes; DROP TABLE agent_tool_view_baseline; ",
        "DROP TRIGGER discard_workspace_agent_inputs; DROP TRIGGER discard_revoked_agent_inputs; DROP TRIGGER discard_terminal_agent_inputs; ",
        "DROP TABLE agent_run_inputs; DROP TABLE agent_input_host; ",
        "DROP INDEX agent_host_model_anchors; DROP TRIGGER retain_agent_event_baseline; DROP TRIGGER keep_agent_event_baseline; DROP TRIGGER retain_agent_model_link; DROP TRIGGER keep_agent_model_link; DROP TRIGGER guard_agent_model_event_link; DROP TABLE agent_model_event_links; DROP TABLE agent_host_event_baseline; DROP TRIGGER retain_thread_owner; DROP TRIGGER retain_thread_run; DROP TRIGGER keep_thread_run; DROP TRIGGER retain_agent_thread; DROP TRIGGER keep_agent_thread; DROP TRIGGER bind_legacy_run; DROP TRIGGER guard_thread_binding; DROP TABLE agent_thread_runs; DROP TABLE agent_threads; DROP INDEX local_schedule_linked_events; DROP TRIGGER fence_retired_schedule_runs; DROP VIEW local_schedule_manual_priority; DROP VIEW local_schedule_in_flight; DROP TABLE local_schedule_occurrences; DROP TABLE local_schedule_activations; DROP VIEW local_active_schedule_grants; DROP TRIGGER revoke_workspace_schedules; DROP TRIGGER change_skill_schedules; DROP TRIGGER remove_skill_schedules; DROP TABLE local_schedule_inputs; DROP TABLE local_schedule_heads; DROP TABLE local_schedule_consents; DROP TABLE local_schedule_clock; DROP TRIGGER propagate_fork_revocation; DROP TRIGGER guard_fork_capacity; DROP TRIGGER index_fork_position; DROP VIEW runtime_fork_capacity; DROP VIEW runtime_fork_occupied; DROP TABLE runtime_fork_fences; DROP TABLE runtime_fork_quarantines; DROP TABLE runtime_fork_positions; DROP INDEX runtime_fork_events; DROP TABLE runtime_forks; DROP TABLE runtime_checkpoint_heads; DROP TABLE runtime_checkpoints; DROP TABLE runtime_checkpoint_format; ",$sql)};
}
#[cfg(test)]
pub(crate) use historical_fixture_sql;

/// Exclusive inspection of a closed, current-format journal. Opening does not
/// start a host epoch, run migrations, or reconcile dispatched operations.
pub struct CheckpointReader {
    connection: Connection,
    _lock: crate::storage::HostLock,
}
impl CheckpointReader {
    pub fn open(path: &std::path::Path) -> std::result::Result<Self, crate::JournalError> {
        use rusqlite::OpenFlags;
        let (path, lock) = crate::storage::open_existing(path)?;
        let connection = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        let version = connection.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        if !(37..=crate::JOURNAL_SCHEMA_VERSION).contains(&version) {
            return Err(crate::JournalError::UnsupportedVersion);
        }
        crate::validate_runtime_policies(&connection, version)?;
        Ok(Self {
            connection,
            _lock: lock,
        })
    }
    pub fn check_derived_model(
        &self,
        child: &crate::engine::RunConfig,
        origin: &crate::engine::ForkOrigin,
        purpose: orange_protocol::agent_host::DerivedPurpose,
        grant: &crate::workspace::WorkspaceGrant,
        observed: &orange_protocol::provider_route::ProviderRoute,
    ) -> std::result::Result<(), crate::engine::EngineError> {
        let tx = self.connection.unchecked_transaction()?;
        crate::engine::derived::admit(&tx, child, origin, purpose, grant, Some(observed))?;
        tx.commit()?;
        Ok(())
    }
    pub fn check_host_write(
        &self,
        owner: &str,
        grant: Option<&crate::workspace::WorkspaceGrant>,
        request: &orange_protocol::agent_host::HostRequest,
    ) -> std::result::Result<(), orange_protocol::agent_host::HostCode> {
        crate::engine::host_protocol::check_write(&self.connection, owner, grant, request)
    }
    pub fn read_host_request(
        &self,
        owner: &str,
        grant: &crate::workspace::WorkspaceGrant,
        request: &orange_protocol::agent_host::HostRequest,
    ) -> std::result::Result<
        orange_protocol::agent_host::Outcome,
        orange_protocol::agent_host::HostCode,
    > {
        crate::engine::host_protocol::read_request(&self.connection, owner, grant, request)
    }
    pub fn local_schedule_inventory(
        &self,
        owner: &str,
        workspace: &str,
        access: &crate::workspace::WorkspaceGrant,
    ) -> std::result::Result<Vec<crate::schedules::LocalScheduleSummary>, crate::engine::EngineError>
    {
        crate::schedules::inventory(&self.connection, owner, workspace, access)
    }
    pub fn latest_local_occurrence(
        &self,
        owner: &str,
        schedule: &str,
        activation: &str,
    ) -> std::result::Result<Option<crate::schedules::OccurrenceReceipt>, crate::engine::EngineError>
    {
        crate::schedules::latest(&self.connection, owner, schedule, activation)
    }
    pub fn fork_family(
        &self,
        owner: &str,
        run: &str,
    ) -> std::result::Result<crate::engine::ForkFamily, crate::engine::EngineError> {
        crate::engine::family_for_owner(&self.connection, owner, run)
    }
    pub fn read_checkpoint(&self, owner: &str, run: &str, id: &str) -> Result<Option<Checkpoint>> {
        read_checkpoint(&self.connection, owner, run, id)
    }
    pub fn checkpoint_history(
        &self,
        owner: &str,
        run: &str,
        limit: u16,
        cursor: Option<&CheckpointCursor>,
    ) -> Result<CheckpointPage> {
        checkpoint_history(&self.connection, owner, run, limit, cursor)
    }
}

/// Recover an exact save receipt without writing or advancing the Run.
fn read_checkpoint(
    db: &Connection,
    owner: &str,
    run: &str,
    id: &str,
) -> Result<Option<Checkpoint>> {
    if !valid_id(id) {
        return Err(CheckpointError::Invalid);
    }
    let tx = db.unchecked_transaction()?;
    owner_live(&tx, owner, run)?;
    head(&tx, run)?;
    let value = record(&tx, run, id)?;
    tx.commit()?;
    Ok(value)
}

/// Return newest first, after rechecking ownership, template binding and complete lineage
/// in the same read transaction. Checkpoint references never confer execution authority.
fn checkpoint_history(
    db: &Connection,
    owner: &str,
    run: &str,
    limit: u16,
    cursor: Option<&CheckpointCursor>,
) -> Result<CheckpointPage> {
    if !(1..=50).contains(&limit) {
        return Err(CheckpointError::Invalid);
    }
    let tx = db.unchecked_transaction()?;
    owner_live(&tx, owner, run)?;
    let latest = head(&tx, run)?;
    let (anchor, upper) = match cursor {
        Some(c) => {
            if c.schema_version != 1 {
                return Err(CheckpointError::Incompatible);
            }
            if c.run_id != run {
                return Err(CheckpointError::Conflict);
            }
            let depth = |point: &CheckpointRef| -> Result<i64> {
                if !valid_id(&point.checkpoint_id) || !valid_digest(&point.record_hash) {
                    return Err(CheckpointError::Invalid);
                }
                tx.query_row("SELECT depth FROM runtime_checkpoints WHERE run_id=? AND checkpoint_id=? AND record_hash=?",
                        params![run,point.checkpoint_id,point.record_hash],|r|r.get(0)).optional()?.ok_or(CheckpointError::Conflict)
            };
            let anchor_depth = depth(&c.anchor)?;
            let before_depth = depth(&c.before)?;
            if before_depth > anchor_depth || before_depth <= 1 {
                return Err(CheckpointError::Conflict);
            }
            (Some(c.anchor.clone()), before_depth - 1)
        }
        None => match latest {
            Some(row) => (Some(CheckpointRef::from(&row)), row.depth),
            None => (None, 0),
        },
    };
    let mut entries = Vec::new();
    {
        let mut q = tx.prepare_cached(&format!(
            "{SELECT_RECORD} WHERE run_id=? AND depth<=? ORDER BY depth DESC LIMIT ?"
        ))?;
        let mut rows = q.query(params![run, upper, limit])?;
        while let Some(row) = rows.next()? {
            entries.push(checked_row(row)?);
        }
    }
    let next_cursor = entries
        .last()
        .filter(|last| last.depth > 1)
        .and_then(|last| {
            anchor.as_ref().map(|top| CheckpointCursor {
                schema_version: 1,
                run_id: run.into(),
                anchor: top.clone(),
                before: last.into(),
            })
        });
    tx.commit()?;
    Ok(CheckpointPage {
        schema_version: 1,
        run_id: run.into(),
        anchor,
        checkpoints: entries,
        next_cursor,
    })
}

impl Journal {
    pub fn latest_checkpoint(&self, owner: &str, run: &str) -> Result<Option<Checkpoint>> {
        let tx = self.connection.unchecked_transaction()?;
        owner_live(&tx, owner, run)?;
        let view = head(&tx, run)?;
        tx.commit()?;
        Ok(view)
    }
    pub fn read_checkpoint(&self, owner: &str, run: &str, id: &str) -> Result<Option<Checkpoint>> {
        read_checkpoint(&self.connection, owner, run, id)
    }
    pub fn checkpoint_history(
        &self,
        owner: &str,
        run: &str,
        limit: u16,
        cursor: Option<&CheckpointCursor>,
    ) -> Result<CheckpointPage> {
        checkpoint_history(&self.connection, owner, run, limit, cursor)
    }

    pub fn save_checkpoint(
        &mut self,
        owner: &str,
        run: &str,
        id: &str,
        expected_parent: Option<&str>,
    ) -> Result<Checkpoint> {
        if !valid_id(id) || expected_parent.is_some_and(|p| !valid_id(p) || p == id) {
            return Err(CheckpointError::Invalid);
        }
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        owner_live(&tx, owner, run)?;
        let before = head(&tx, run)?;
        if let Some(prior) = record(&tx, run, id)? {
            if prior.parent_checkpoint_id.as_deref() != expected_parent {
                return Err(CheckpointError::Conflict);
            }
            tx.commit()?;
            return Ok(prior);
        }
        if before.as_ref().map(|p| p.checkpoint_id.as_str()) != expected_parent {
            return Err(CheckpointError::Conflict);
        }
        let state = snapshot(&tx, run)?;
        if before
            .as_ref()
            .is_some_and(|p| equivalent_snapshot(&state, &p.snapshot))
        {
            return Err(CheckpointError::Conflict);
        }
        let depth = before
            .as_ref()
            .map_or(0, |p| p.depth)
            .checked_add(1)
            .ok_or(CheckpointError::Incompatible)?;
        let previous_hash = before.as_ref().map(|p| p.record_hash.as_str());
        let raw = serde_json::to_string(&state).map_err(|_| CheckpointError::Incompatible)?;
        let hash = fingerprint(run, id, expected_parent, previous_hash, depth, &raw)?;
        if tx.execute("INSERT INTO runtime_checkpoints(run_id,checkpoint_id,parent_id,parent_hash,depth,record_hash,snapshot)
            VALUES(?,?,?,?,?,?,?) ON CONFLICT(checkpoint_id) DO NOTHING",params![run,id,expected_parent,previous_hash,depth,hash,raw])?!=1{
            return Err(CheckpointError::Conflict);
        }
        tx.commit()?;
        Ok(Checkpoint {
            run_id: run.into(),
            checkpoint_id: id.into(),
            parent_checkpoint_id: expected_parent.map(str::to_owned),
            depth,
            record_hash: hash,
            snapshot: state,
        })
    }
    pub fn verify_checkpoint_resume(
        &self,
        owner: &str,
        run: &str,
        expected: &str,
    ) -> Result<Checkpoint> {
        let tx = self.connection.unchecked_transaction()?;
        owner_live(&tx, owner, run)?;
        let current = head(&tx, run)?.ok_or(CheckpointError::Conflict)?;
        if current.checkpoint_id != expected {
            return Err(CheckpointError::Conflict);
        }
        if !equivalent_snapshot(&snapshot(&tx, run)?, &current.snapshot) {
            return Err(CheckpointError::Stale);
        }
        if current.snapshot.unresolved_effects
            || matches!(
                current.snapshot.phase.as_str(),
                "model_pending" | "recovery_required"
            )
        {
            return Err(CheckpointError::Unresolved);
        }
        tx.commit()?;
        Ok(current)
    }
}
