//! Model-facing selection for the next dispatch. The original workspace grant remains authoritative.
use super::{EngineError, RunConfig, contracts, host_protocol, input_queue};
use crate::catalog::ToolCatalog;
use crate::workspace::WorkspaceGrant;
use orange_protocol::agent_host::{
    CapturedTool, CapturedToolView, HostCode, InvocationId, ReadTool, RunRef, ToolView,
    ToolViewChangeId,
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};

fn store(_: rusqlite::Error) -> HostCode {
    HostCode::StorageUnavailable
}
pub(crate) fn preflight(db: &Connection) -> rusqlite::Result<()> {
    let ok:bool=db.query_row("SELECT (SELECT count(*) FROM sqlite_schema WHERE (type='table' AND name IN('agent_tool_view_baseline','agent_tool_view_changes','agent_tool_view_snapshots')) OR (type='trigger' AND name IN('validate_tool_view_change','validate_tool_view_snapshot','keep_tool_view_change','retain_tool_view_change','keep_tool_view_snapshot','retain_tool_view_snapshot','keep_tool_view_baseline','retain_tool_view_baseline')))=11
        AND (SELECT count(*) FROM agent_tool_view_baseline WHERE singleton=1)=1
        AND NOT EXISTS(SELECT 1 FROM agent_tool_view_changes v LEFT JOIN agent_thread_runs t USING(run_id) WHERE t.run_id IS NULL OR substr(t.thread_id,1,7)!='thread:')
        AND NOT EXISTS(SELECT 1 FROM runtime_invocations i JOIN agent_thread_runs t USING(run_id) CROSS JOIN agent_tool_view_baseline b LEFT JOIN agent_tool_view_snapshots s USING(invocation)
            WHERE i.rowid>b.through_row AND substr(t.thread_id,1,7)='thread:' AND s.run_id IS NOT i.run_id)
        AND NOT EXISTS(SELECT 1 FROM agent_tool_view_snapshots s LEFT JOIN runtime_invocations i USING(invocation) LEFT JOIN agent_tool_view_changes v ON v.run_id=s.run_id AND v.revision=s.revision
            WHERE s.run_id IS NOT i.run_id OR(s.revision!=0 AND v.run_id IS NULL))",[],|r|r.get(0))?;
    if !ok {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}
fn format(db: &Connection) -> Result<i64, HostCode> {
    db.query_row("PRAGMA user_version", [], |r| r.get(0))
        .map_err(store)
}
pub(super) fn revision(db: &Connection, run: &str) -> rusqlite::Result<u32> {
    db.query_row(
        "SELECT coalesce(max(revision),0) FROM agent_tool_view_changes WHERE run_id=?",
        [run],
        |r| r.get(0),
    )
}
fn load(db: &Connection, run: &str, revision: u32) -> Result<Vec<ReadTool>, HostCode> {
    if revision == 0 {
        return Ok(ReadTool::ALL.to_vec());
    }
    let (raw,change,stored_digest,owner,thread):(String,String,String,String,String)=db.query_row(
        "SELECT v.tools,v.change_id,v.request_digest,t.owner,t.thread_id FROM agent_tool_view_changes v JOIN agent_thread_runs t USING(run_id) WHERE v.run_id=? AND v.revision=?",
        params![run,revision],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).map_err(store)?;
    let tools: Vec<ReadTool> =
        serde_json::from_str(&raw).map_err(|_| HostCode::RecoveryRequired)?;
    if tools.len() > 4 || !tools.windows(2).all(|v| v[0] < v[1]) {
        return Err(HostCode::RecoveryRequired);
    }
    let target = RunRef {
        run_id: run
            .to_owned()
            .try_into()
            .map_err(|_| HostCode::RecoveryRequired)?,
        thread_id: thread.try_into().map_err(|_| HostCode::RecoveryRequired)?,
    };
    let change = ToolViewChangeId::try_from(change).map_err(|_| HostCode::RecoveryRequired)?;
    let prior = (revision - 1).to_string();
    let expected = orange_protocol::request_digest(
        "agent.next-tool-view.v1",
        &(&owner, &target, change, prior, &tools),
    )
    .map_err(|_| HostCode::RecoveryRequired)?;
    if expected != stored_digest {
        return Err(HostCode::RecoveryRequired);
    }
    Ok(tools)
}
pub(super) fn current(db: &Connection, target: &RunRef) -> Result<ToolView, HostCode> {
    if !target.thread_id.as_str().starts_with("thread:") {
        return Err(HostCode::UnsupportedAction);
    }
    if format(db)? < 44 {
        return Err(HostCode::UnsupportedVersion);
    }
    let rev = revision(db, target.run_id.as_str()).map_err(store)?;
    Ok(ToolView {
        target: target.clone(),
        revision: rev.to_string(),
        tools: load(db, target.run_id.as_str(), rev)?,
    })
}

/// Validate a retry before taking a writer epoch, then again inside the transaction.
pub(super) fn check(
    db: &Connection,
    owner: &str,
    target: &RunRef,
    grant: &WorkspaceGrant,
    change: &ToolViewChangeId,
    expected: &str,
    tools: &[ReadTool],
) -> Result<Option<ToolView>, HostCode> {
    host_protocol::access(db, owner, target, grant)?;
    if !target.thread_id.as_str().starts_with("thread:") {
        return Err(HostCode::UnsupportedAction);
    }
    let mut normalized = tools.to_vec();
    normalized.sort_unstable();
    let digest = orange_protocol::request_digest(
        "agent.next-tool-view.v1",
        &(owner, target, change, expected, &normalized),
    )
    .map_err(|_| HostCode::InvalidRequest)?;
    let run = target.run_id.as_str();
    if format(db)? < 44 {
        input_queue::require_open(db, owner, run)?;
        return if expected == "0" {
            Ok(None)
        } else {
            Err(HostCode::Conflict)
        };
    }
    let old:Option<(u32,String)>=db.query_row("SELECT revision,request_digest FROM agent_tool_view_changes WHERE run_id=? AND change_id=?",params![run,change.as_str()],|r|Ok((r.get(0)?,r.get(1)?))).optional().map_err(store)?;
    if let Some((rev, old)) = old {
        if old != digest {
            return Err(HostCode::Conflict);
        }
        let saved = load(db, run, rev)?;
        if saved != normalized {
            return Err(HostCode::RecoveryRequired);
        }
        return Ok(Some(ToolView {
            target: target.clone(),
            revision: rev.to_string(),
            tools: saved,
        }));
    }
    input_queue::require_open(db, owner, run)?;
    let rev = revision(db, run).map_err(store)?;
    if rev.to_string() != expected {
        return Err(HostCode::Conflict);
    }
    if rev >= 256 {
        return Err(HostCode::QueueFull);
    }
    Ok(None)
}
pub(super) fn select(
    db: &mut Connection,
    owner: &str,
    target: &RunRef,
    grant: &WorkspaceGrant,
    change: &ToolViewChangeId,
    expected: &str,
    tools: &[ReadTool],
) -> Result<ToolView, HostCode> {
    let tx = db
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(store)?;
    let view = match check(&tx, owner, target, grant, change, expected, tools)? {
        Some(saved) => saved,
        None => {
            let mut tools = tools.to_vec();
            tools.sort_unstable();
            let digest = orange_protocol::request_digest(
                "agent.next-tool-view.v1",
                &(owner, target, change, expected, &tools),
            )
            .map_err(|_| HostCode::InvalidRequest)?;
            let rev = revision(&tx, target.run_id.as_str()).map_err(store)? + 1;
            let raw = serde_json::to_string(&tools).map_err(|_| HostCode::InvalidRequest)?;
            tx.execute(
                "INSERT INTO agent_tool_view_changes VALUES(?,?,?,?,?)",
                params![target.run_id.as_str(), rev, change.as_str(), digest, raw],
            )
            .map_err(store)?;
            tx.execute(
                "INSERT INTO events(run_id,kind) VALUES(?,'run.tool_view_changed')",
                [target.run_id.as_str()],
            )
            .map_err(store)?;
            ToolView {
                target: target.clone(),
                revision: rev.to_string(),
                tools,
            }
        }
    };
    if grant.is_revoked() {
        return Err(HostCode::Forbidden);
    }
    tx.commit().map_err(store)?;
    Ok(view)
}
pub(super) fn prepare(
    db: &Connection,
    run: &str,
    catalog: ToolCatalog,
) -> Result<(Option<u32>, ToolCatalog), EngineError> {
    let named:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM agent_thread_runs WHERE run_id=? AND substr(thread_id,1,7)='thread:')",[run],|r|r.get(0))?;
    if !named {
        return Ok((None, catalog));
    }
    let rev = revision(db, run)?;
    if rev == 0 {
        return Ok((Some(0), catalog));
    }
    let tools = load(db, run, rev).map_err(|_| EngineError::RecoveryRequired)?;
    let selected = catalog
        .document()
        .tools
        .into_iter()
        .filter(|s| tools.iter().any(|t| t.name() == s.name))
        .collect();
    Ok((
        Some(rev),
        ToolCatalog::new(selected).map_err(|_| EngineError::RecoveryRequired)?,
    ))
}
pub(super) fn captured(
    db: &Connection,
    owner: &str,
    target: &RunRef,
    id: &InvocationId,
) -> Result<CapturedToolView, HostCode> {
    let cfg: String = db
        .query_row(
            "SELECT config FROM runtime_runs WHERE run_id=?",
            [target.run_id.as_str()],
            |r| r.get(0),
        )
        .map_err(store)?;
    let cfg: RunConfig = serde_json::from_str(&cfg).map_err(|_| HostCode::RecoveryRequired)?;
    if cfg.owner != owner || cfg.run_id != target.run_id.as_str() {
        return Err(HostCode::Forbidden);
    }
    let (_, catalog) =
        contracts::frozen(db, &cfg, id.as_str()).map_err(|_| HostCode::RecoveryRequired)?;
    let cat = catalog.ok_or(HostCode::RecoveryRequired)?;
    let mut tools = Vec::new();
    for spec in &cat.document().tools {
        let pin = cat
            .pin(&spec.name)
            .map_err(|_| HostCode::RecoveryRequired)?;
        tools.push(CapturedTool {
            name: pin.name,
            version: pin.tool_version,
            execution_sha256: pin.execution_digest,
        });
    }
    let rev: Option<u32> = if format(db)? >= 44 {
        db.query_row(
            "SELECT revision FROM agent_tool_view_snapshots WHERE invocation=? AND run_id=?",
            params![id.as_str(), target.run_id.as_str()],
            |r| r.get(0),
        )
        .optional()
        .map_err(store)?
    } else {
        None
    };
    Ok(CapturedToolView {
        target: target.clone(),
        invocation_id: id.clone(),
        selection_revision: rev.map(|n| n.to_string()),
        catalogue_revision: cat.revision().to_owned(),
        document_sha256: cat.document().document_digest,
        tools,
    })
}
