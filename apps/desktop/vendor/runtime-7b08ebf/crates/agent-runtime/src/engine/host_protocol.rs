//! Trusted host commands. None are advertised in the model's tool catalogue.
use super::*;
use orange_protocol::agent_host::{
    ApprovalBinding, Command, EventClass, EventCursor, EventPage, HostCode, HostEvent, HostPhase,
    HostRequest, InvocationId, OperationId, Outcome, RunRef,
};
use rusqlite::{Connection, OptionalExtension, params};

pub(crate) fn preflight(db: &Connection) -> rusqlite::Result<()> {
    let valid:bool=db.query_row("SELECT (SELECT count(*) FROM sqlite_schema WHERE
       (type='table' AND name IN('agent_threads','agent_thread_runs','agent_model_event_links','agent_host_event_baseline')) OR(type='index' AND name IN('agent_thread_members','agent_host_model_anchors'))
       OR(type='trigger' AND name IN('guard_thread_binding','bind_legacy_run','keep_agent_thread','retain_agent_thread','keep_thread_run','retain_thread_run','retain_thread_owner','guard_agent_model_event_link','keep_agent_model_link','retain_agent_model_link','keep_agent_event_baseline','retain_agent_event_baseline')))=18
       AND (SELECT count(*) FROM agent_host_event_baseline WHERE singleton=1)=1
       AND NOT EXISTS(SELECT 1 FROM events e CROSS JOIN agent_host_event_baseline m LEFT JOIN agent_model_event_links l USING(seq) WHERE e.seq>m.through_seq AND e.kind IN('model.dispatched','model.committed') AND l.seq IS NULL)
       AND NOT EXISTS(SELECT 1 FROM agent_model_event_links l LEFT JOIN events e USING(seq) LEFT JOIN runtime_invocations i ON i.invocation=l.invocation WHERE e.run_id IS NOT l.run_id OR i.run_id IS NOT l.run_id OR e.kind NOT IN('model.dispatched','model.committed') OR e.operation_id IS NOT NULL)
       AND NOT EXISTS(SELECT 1 FROM runs r LEFT JOIN agent_thread_runs b USING(run_id) LEFT JOIN agent_threads t ON t.owner=b.owner AND t.thread_id=b.thread_id
         WHERE b.owner IS NOT r.owner OR t.owner IS NULL OR (t.origin='legacy' AND t.thread_id<>'legacy:'||r.run_id))
       AND NOT EXISTS(SELECT 1 FROM agent_thread_runs b LEFT JOIN runs r USING(run_id) WHERE r.run_id IS NULL)",
        [],|r|r.get(0))?;
    if !valid {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}
pub(super) fn model_event(
    db: &Connection,
    run: &str,
    invocation: &str,
    kind: &str,
) -> Result<(), rusqlite::Error> {
    db.execute(
        "INSERT INTO events(run_id,kind) VALUES(?,?)",
        params![run, kind],
    )?;
    let seq = db.last_insert_rowid();
    db.execute(
        "INSERT INTO agent_model_event_links(seq,run_id,invocation) VALUES(?,?,?)",
        params![seq, run, invocation],
    )?;
    Ok(())
}
fn store(_: rusqlite::Error) -> HostCode {
    HostCode::StorageUnavailable
}
fn engine(e: EngineError) -> HostCode {
    match e {
        EngineError::Forbidden
        | EngineError::Workspace(_)
        | EngineError::Journal(JournalError::Revoked) => HostCode::Forbidden,
        EngineError::ApprovalRequired | EngineError::Journal(JournalError::ApprovalRequired) => {
            HostCode::ApprovalRequired
        }
        EngineError::RecoveryRequired | EngineError::Journal(JournalError::AlreadyDispatched) => {
            HostCode::RecoveryRequired
        }
        EngineError::Invalid | EngineError::Journal(JournalError::Invalid) => {
            HostCode::InvalidRequest
        }
        EngineError::Journal(JournalError::Conflict) => HostCode::Conflict,
        _ => HostCode::StorageUnavailable,
    }
}
pub(super) fn phase(p: Phase) -> HostPhase {
    match p {
        Phase::PausePending => HostPhase::PausePending,
        Phase::Paused => HostPhase::Paused,
        Phase::Ready => HostPhase::Ready,
        Phase::ModelPending => HostPhase::ModelPending,
        Phase::ToolsPending => HostPhase::ToolsPending,
        Phase::AwaitingUser => HostPhase::AwaitingUser,
        Phase::Completed => HostPhase::Completed,
        Phase::Cancelled => HostPhase::Cancelled,
        Phase::Limited => HostPhase::Limited,
        Phase::Failed => HostPhase::Failed,
        Phase::RecoveryRequired => HostPhase::RecoveryRequired,
    }
}
fn target(db: &Connection, owner: &str, r: &RunRef) -> Result<(), HostCode> {
    let v: i64 = db
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .map_err(store)?;
    let found: bool = if (42..=crate::JOURNAL_SCHEMA_VERSION).contains(&v) {
        db.query_row("SELECT EXISTS(SELECT 1 FROM agent_thread_runs b JOIN runs a USING(run_id) JOIN runtime_runs rr USING(run_id)
            WHERE b.run_id=? AND b.owner=? AND a.owner=b.owner AND b.thread_id=?)",params![r.run_id.as_str(),owner,r.thread_id.as_str()],|row|row.get(0)).map_err(store)?
    } else if (37..42).contains(&v) {
        *r==RunRef::legacy(r.run_id.clone()) && db.query_row("SELECT EXISTS(SELECT 1 FROM runs a JOIN runtime_runs rr USING(run_id) WHERE run_id=? AND owner=?)",
            params![r.run_id.as_str(),owner],|row|row.get(0)).map_err(store)?
    } else {
        return Err(HostCode::UnsupportedVersion);
    };
    if !found {
        return Err(HostCode::Forbidden);
    }
    Ok(())
}
pub(super) fn access(
    db: &Connection,
    owner: &str,
    r: &RunRef,
    g: &WorkspaceGrant,
) -> Result<(), HostCode> {
    target(db, owner, r)?;
    if g.is_revoked() || g.owner() != owner {
        return Err(HostCode::Forbidden);
    }
    let valid:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM runtime_workspace_roots w LEFT JOIN local_workspaces l ON l.workspace_id=w.workspace_id
        WHERE w.run_id=? AND w.owner=? AND w.environment=? AND w.policy=? AND w.resource=?
          AND (w.workspace_id IS NULL OR (l.owner=w.owner AND l.active=1 AND l.version=w.consent_version AND l.resource_identity=w.resource)))",
        params![r.run_id.as_str(),owner,g.environment(),g.policy(),g.resource_identity()],|row|row.get(0)).map_err(store)?;
    if !valid {
        return Err(HostCode::Forbidden);
    }
    Ok(())
}
fn classify(s: &str) -> EventClass {
    match s {
        "run.pause_requested"
        | "run.pause_paused"
        | "run.pause_ended"
        | "run.pause_resumed"
        | "run.tool_view_changed"
        | "input.queued"
        | "input.applied"
        | "run.started"
        | "run.cancelled"
        | "run.revoked"
        | "run.schedule_linked"
        | "run.schedule_deadline" => EventClass::Run,
        "model.committed"
        | "model.dispatched"
        | "model.quotation_mismatch"
        | "model.quotation_retry_dispatched" => EventClass::Model,
        "operation.intended"
        | "operation.dispatching"
        | "operation.succeeded"
        | "operation.failed"
        | "operation.unknown" => EventClass::Operation,
        _ => EventClass::Unrecognized,
    }
}
fn event_page(
    db: &Connection,
    owner: &str,
    r: &RunRef,
    c: Option<&EventCursor>,
    limit: u16,
) -> Result<EventPage, HostCode> {
    let id = r.run_id.as_str();
    let head: i64 = db
        .query_row(
            "SELECT coalesce(max(seq),0) FROM events WHERE run_id=?",
            [id],
            |row| row.get(0),
        )
        .map_err(store)?;
    let valid_seq = |n: i64| -> Result<(), HostCode> {
        if n == 0 {
            return Ok(());
        }
        let exists: bool = db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM events WHERE run_id=? AND seq=?)",
                params![id, n],
                |row| row.get(0),
            )
            .map_err(store)?;
        if n > head || !exists {
            Err(HostCode::InvalidCursor)
        } else {
            Ok(())
        }
    };
    let cursor =
        |value: &str| orange_protocol::events::parse_cursor(value).ok_or(HostCode::InvalidCursor);
    let (after, through) = if let Some(c) = c {
        if c.target != *r {
            return Err(HostCode::InvalidCursor);
        }
        let after = cursor(&c.after)?;
        let through = c
            .through
            .as_deref()
            .map(cursor)
            .transpose()?
            .unwrap_or(head);
        valid_seq(after)?;
        valid_seq(through)?;
        if after > through {
            return Err(HostCode::InvalidCursor);
        }
        (after, through)
    } else {
        (0, head)
    };
    let format: i64 = db
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .map_err(store)?;
    let (inv, join) = if format >= 42 {
        (
            "coalesce(o.invocation,l.invocation)",
            "LEFT JOIN agent_model_event_links l ON l.seq=e.seq AND l.run_id=e.run_id",
        )
    } else {
        ("o.invocation", "")
    };
    let sql=format!("SELECT e.seq,e.kind,e.operation_id,{inv} FROM events e LEFT JOIN operations o ON o.operation_id=e.operation_id AND o.run_id=e.run_id AND o.owner=?1 {join}
        WHERE e.run_id=?2 AND e.seq>?3 AND e.seq<=?4 ORDER BY e.seq LIMIT ?5");
    let mut stmt = db.prepare(&sql).map_err(store)?;
    let mut rows = stmt
        .query(params![owner, id, after, through, u32::from(limit) + 1])
        .map_err(store)?;
    let mut events = Vec::new();
    let mut next_page = None;
    let mut last = after;
    while let Some(row) = rows.next().map_err(store)? {
        if events.len() == usize::from(limit) {
            next_page = Some(EventCursor {
                target: r.clone(),
                after: last.to_string(),
                through: Some(through.to_string()),
            });
            break;
        }
        last = row.get(0).map_err(store)?;
        let name: String = row.get(1).map_err(store)?;
        if !orange_protocol::valid_id(&name) {
            return Err(HostCode::RecoveryRequired);
        }
        let op = row
            .get::<_, Option<String>>(2)
            .map_err(store)?
            .map(OperationId::try_from)
            .transpose()?;
        let inv = row
            .get::<_, Option<String>>(3)
            .map_err(store)?
            .map(InvocationId::try_from)
            .transpose()?;
        let step = match (&op, &inv) {
            (Some(o), Some(i)) => Some(r.operation_step(owner, i, o)?),
            (None, Some(i)) => Some(r.model_step(owner, i)?),
            (None, None) => None,
            _ => return Err(HostCode::RecoveryRequired),
        };
        events.push(HostEvent {
            seq: last.to_string(),
            class: classify(&name),
            event_name: name,
            operation_id: op,
            invocation_id: inv,
            step_id: step,
        });
    }
    Ok(EventPage {
        target: r.clone(),
        events,
        next_page,
        resume: EventCursor {
            target: r.clone(),
            after: last.to_string(),
            through: None,
        },
    })
}
type ReviewRow = (
    String,
    String,
    String,
    String,
    String,
    String,
    String,
    String,
    String,
    String,
);
fn review(
    db: &Connection,
    owner: &str,
    r: &RunRef,
    id: &OperationId,
) -> Result<(ApprovalBinding, serde_json::Value), HostCode> {
    let raw:Option<ReviewRow>=db.query_row("SELECT rr.config,o.invocation,o.request_json,o.argument_digest,o.tool_version,o.call_id,o.environment,c.revision,c.document_digest,c.document
        FROM operations o JOIN runs a USING(run_id) JOIN runtime_runs rr USING(run_id) JOIN runtime_invocations i ON i.invocation=o.invocation AND i.run_id=o.run_id
        JOIN runtime_tool_catalogs c ON c.invocation=i.invocation
        WHERE o.owner=? AND a.owner=o.owner AND o.run_id=? AND o.operation_id=? AND a.active=1 AND rr.phase='tools_pending' AND o.state='intended' AND o.context_applied=0
          AND i.state='committed' AND o.requires_approval=1",params![owner,r.run_id.as_str(),id.as_str()],|row|Ok((row.get(0)?,row.get(1)?,row.get(2)?,row.get(3)?,row.get(4)?,row.get(5)?,row.get(6)?,row.get(7)?,row.get(8)?,row.get(9)?))).optional().map_err(store)?;
    let (conf, inv, raw, args_hash, version, call, env, revision, doc_hash, raw_doc) = match raw {
        Some(row) => row,
        None => {
            let existing:Option<(String,bool)>=db.query_row("SELECT o.state,EXISTS(SELECT 1 FROM runtime_tool_catalogs c WHERE c.invocation=o.invocation)
                FROM operations o WHERE o.operation_id=? AND o.owner=? AND o.run_id=?",params![id.as_str(),owner,r.run_id.as_str()],|row|Ok((row.get(0)?,row.get(1)?))).optional().map_err(store)?;
            return Err(match existing {
                None => HostCode::NotFound,
                Some((state, false)) if state == "intended" => HostCode::RecoveryRequired,
                _ => HostCode::ApprovalRequired,
            });
        }
    };
    if raw_doc.len() > 2 * 1024 * 1024 || raw.len() > 256 * 1024 {
        return Err(HostCode::RecoveryRequired);
    }
    let conf: RunConfig = serde_json::from_str(&conf).map_err(|_| HostCode::RecoveryRequired)?;
    if conf.owner != owner || conf.run_id != r.run_id.as_str() || conf.environment != env {
        return Err(HostCode::RecoveryRequired);
    }
    let request: AgentRequest =
        serde_json::from_str(&raw).map_err(|_| HostCode::RecoveryRequired)?;
    if !matches!(
        &request,
        AgentRequest::Workspace(
            WorkspaceRequest::ReadFile(_)
                | WorkspaceRequest::ListDirectory(_)
                | WorkspaceRequest::SearchText(_)
                | WorkspaceRequest::SearchFiles(_)
        )
    ) {
        return Err(HostCode::UnsupportedAction);
    }
    let document: crate::catalog::CatalogDocument =
        serde_json::from_str(&raw_doc).map_err(|_| HostCode::RecoveryRequired)?;
    if document.revision != revision || document.document_digest != doc_hash {
        return Err(HostCode::RecoveryRequired);
    }
    let catalog =
        crate::catalog::ToolCatalog::restore(document).map_err(|_| HostCode::RecoveryRequired)?;
    let pin = catalog
        .pin(request.name())
        .map_err(|_| HostCode::RecoveryRequired)?;
    let op = StoredOperation {
        id: id.as_str().into(),
        invocation: inv.clone(),
        request,
        digest: args_hash.clone(),
        version: version.clone(),
        call_id: call,
        state: "intended".into(),
        model_result: None,
        environment: env.clone(),
    };
    contracts::verify_recorded_intent(db, &conf, &op, &catalog, &pin).map_err(engine)?;
    let args = serde_json::to_value(&op.request).map_err(|_| HostCode::RecoveryRequired)?;
    let invocation = InvocationId::try_from(inv)?;
    let binding = ApprovalBinding {
        target: r.clone(),
        step_id: r.operation_step(owner, &invocation, id)?,
        invocation_id: invocation,
        operation_id: id.clone(),
        argument_sha256: args_hash,
        tool_execution_sha256: pin.execution_digest,
        tool_name: pin.name,
        tool_version: version,
        environment: env,
        policy_id: conf.policy,
    };
    Ok((
        binding,
        args.get("arguments")
            .cloned()
            .ok_or(HostCode::RecoveryRequired)?,
    ))
}
fn status(
    tx: &Connection,
    owner: &str,
    r: &RunRef,
    g: &WorkspaceGrant,
) -> Result<Outcome, HostCode> {
    access(tx, owner, r, g)?;
    let raw: String = tx
        .query_row(
            "SELECT phase FROM runtime_runs WHERE run_id=?",
            [r.run_id.as_str()],
            |row| row.get(0),
        )
        .map_err(store)?;
    let current: Phase =
        serde_json::from_value(raw.into()).map_err(|_| HostCode::RecoveryRequired)?;
    Ok(Outcome::RunReceipt {
        target: r.clone(),
        phase: pause::wire_phase(tx, r.run_id.as_str(), phase(current))?,
    })
}
pub(crate) fn read_request(
    db: &Connection,
    owner: &str,
    g: &WorkspaceGrant,
    req: &HostRequest,
) -> Result<Outcome, HostCode> {
    req.validate()?;
    let tx = db.unchecked_transaction().map_err(store)?;
    let out =
        match &req.command {
            Command::ActivePause { target } => {
                access(&tx, owner, target, g)?;
                Outcome::ActivePause {
                    target: target.clone(),
                    receipt: pause::current(&tx, target)?,
                }
            }
            Command::PauseStatus { target, pause_id } => {
                access(&tx, owner, target, g)?;
                Outcome::Pause {
                    receipt: pause::receipt(&tx, target, pause_id)?,
                }
            }
            Command::ReadToolView { target } => {
                access(&tx, owner, target, g)?;
                Outcome::ToolView {
                    view: tool_views::current(&tx, target)?,
                }
            }
            Command::InvocationToolView {
                target,
                invocation_id,
            } => {
                access(&tx, owner, target, g)?;
                Outcome::InvocationToolView {
                    view: tool_views::captured(&tx, owner, target, invocation_id)?,
                }
            }
            Command::InputHistory {
                target,
                cursor,
                limit,
            } => {
                access(&tx, owner, target, g)?;
                Outcome::InputHistory {
                    page: input_queue::history(&tx, target, cursor.as_ref(), *limit)?,
                }
            }
            Command::InputStatus {
                target: r,
                input_id,
            } => {
                access(&tx, owner, r, g)?;
                input_queue::read_receipt(&tx, r, input_id)
                    .map(|receipt| Outcome::Input { receipt })?
            }
            Command::RunControl { target: r } => {
                access(&tx, owner, r, g)?;
                Outcome::Control {
                    snapshot: input_queue::control(&tx, r)?,
                }
            }
            Command::LocateRun { run_id } => {
                let version: i64 = tx
                    .query_row("PRAGMA user_version", [], |row| row.get(0))
                    .map_err(store)?;
                let target =
                    if (42..=crate::JOURNAL_SCHEMA_VERSION).contains(&version) {
                        let thread: String = tx.query_row(
                    "SELECT thread_id FROM agent_thread_runs WHERE owner=? AND run_id=?",
                    params![owner,run_id.as_str()], |row| row.get(0)
                ).optional().map_err(store)?.ok_or(HostCode::Forbidden)?;
                        RunRef {
                            thread_id: thread.try_into().map_err(|_| HostCode::RecoveryRequired)?,
                            run_id: run_id.clone(),
                        }
                    } else if (37..42).contains(&version) {
                        RunRef::legacy(run_id.clone())
                    } else {
                        return Err(HostCode::UnsupportedVersion);
                    };
                status(&tx, owner, &target, g)?
            }
            Command::InvocationAttribution {
                target,
                invocation_id,
            } => {
                access(&tx, owner, target, g)?;
                let receipt =
                    attribution::read(&tx, owner, target.run_id.as_str(), invocation_id.as_str())?;
                Outcome::InvocationAttribution {
                    target: target.clone(),
                    receipt,
                }
            }
            Command::ModelRoute { target } => {
                access(&tx, owner, target, g)?;
                let version: i64 = tx
                    .query_row("PRAGMA user_version", [], |r| r.get(0))
                    .map_err(store)?;
                if version < 47 {
                    return Err(HostCode::UnsupportedVersion);
                }
                let active: bool = tx
                    .query_row(
                        "SELECT active FROM runs WHERE run_id=?",
                        [target.run_id.as_str()],
                        |r| r.get(0),
                    )
                    .map_err(store)?;
                if !active {
                    return Err(HostCode::Forbidden);
                }
                Outcome::ModelRoute {
                    target: target.clone(),
                    route: routing::load(&tx, owner, target.run_id.as_str()).map_err(engine)?,
                }
            }
            Command::QuoteProof { target } => {
                access(&tx, owner, target, g)?;
                quoted::receipt(&tx, target)?
            }
            Command::Status { target: r } => status(&tx, owner, r, g)?,
            Command::Reconnect {
                target: r,
                cursor,
                limit,
            } => {
                access(&tx, owner, r, g)?;
                Outcome::Events {
                    page: event_page(&tx, owner, r, cursor.as_ref(), *limit)?,
                }
            }
            Command::ReviewTool {
                target: r,
                operation_id,
            } => {
                access(&tx, owner, r, g)?;
                let (binding, arguments) = review(&tx, owner, r, operation_id)?;
                Outcome::ToolReview { binding, arguments }
            }
            _ => return Err(HostCode::UnsupportedAction),
        };
    if g.is_revoked() {
        return Err(HostCode::Forbidden);
    }
    tx.commit().map_err(store)?;
    Ok(out)
}
pub(crate) fn check_write(
    db: &Connection,
    owner: &str,
    grant: Option<&WorkspaceGrant>,
    req: &HostRequest,
) -> Result<(), HostCode> {
    req.validate()?;
    let tx = db.unchecked_transaction().map_err(store)?;
    match &req.command {
        Command::PauseRun { target, pause_id } | Command::ResumeRun { target, pause_id } => {
            pause::check(
                &tx,
                owner,
                target,
                grant.ok_or(HostCode::Forbidden)?,
                pause_id,
                matches!(req.command, Command::ResumeRun { .. }),
            )?;
        }
        Command::SelectToolView {
            target,
            change_id,
            expected_revision,
            tools,
        } => {
            tool_views::check(
                &tx,
                owner,
                target,
                grant.ok_or(HostCode::Forbidden)?,
                change_id,
                expected_revision,
                tools,
            )?;
        }
        Command::QueueInput {
            target: r,
            input_id,
            text,
        } => {
            let g = grant.ok_or(HostCode::Forbidden)?;
            let format: i64 = tx
                .query_row("PRAGMA user_version", [], |row| row.get(0))
                .map_err(store)?;
            if format == 42 {
                access(&tx, owner, r, g)?;
                input_queue::require_open(&tx, owner, r.run_id.as_str())?;
            } else {
                input_queue::admission(&tx, owner, r, g, input_id, text)?;
            }
        }
        Command::CancelRun { target: r } => target(&tx, owner, r)?,
        Command::ApproveTool {
            binding,
            expires_unix,
        } => {
            access(
                &tx,
                owner,
                &binding.target,
                grant.ok_or(HostCode::Forbidden)?,
            )?;
            let (actual, _) = review(&tx, owner, &binding.target, &binding.operation_id)?;
            if &actual != binding {
                return Err(HostCode::Forbidden);
            }
            let deadline = orange_protocol::events::parse_cursor(expires_unix)
                .ok_or(HostCode::InvalidRequest)?;
            let valid:bool=tx.query_row("SELECT unixepoch()<?1 AND ?1<=json_extract(config,'$.deadline_unix') FROM runtime_runs WHERE run_id=?2",
              params![deadline,binding.target.run_id.as_str()],|r|r.get(0)).map_err(store)?;
            if !valid {
                return Err(HostCode::ApprovalRequired);
            }
        }
        Command::StartRoutedRun { target: r, .. }
        | Command::StartRun { target: r, .. }
        | Command::StartQuotedRun { target: r, .. } => {
            let format: i64 = tx
                .query_row("PRAGMA user_version", [], |row| row.get(0))
                .map_err(store)?;
            if !(42..=crate::JOURNAL_SCHEMA_VERSION).contains(&format) {
                return Err(HostCode::UnsupportedVersion);
            }
            if let Command::StartQuotedRun { paths, .. } = &req.command
                && !quoted::valid(paths)
            {
                return Err(HostCode::InvalidRequest);
            }
            let valid:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM agent_threads WHERE owner=? AND thread_id=? AND origin='explicit')",
                params![owner,r.thread_id.as_str()],|r|r.get(0)).map_err(store)?;
            if !valid {
                return Err(HostCode::Forbidden);
            }
        }
        _ => return Err(HostCode::UnsupportedAction),
    }
    tx.commit().map_err(store)?;
    Ok(())
}
impl Journal {
    /// The caller is a trusted local host, never the model. Known writes recheck the durable thread and original operation.
    pub fn host_request(
        &mut self,
        owner: &str,
        new_run: Option<&RunConfig>,
        grant: Option<&WorkspaceGrant>,
        req: &HostRequest,
    ) -> Result<Outcome, HostCode> {
        req.validate()?;

        if !orange_protocol::valid_id(owner)
            || new_run.is_some_and(|c| c.owner != owner)
            || grant.is_some_and(|g| g.owner() != owner)
        {
            return Err(HostCode::Forbidden);
        }
        let required = || grant.ok_or(HostCode::Forbidden);
        match &req.command {
            Command::ActivePause { .. }
            | Command::PauseStatus { .. }
            | Command::ReadToolView { .. }
            | Command::InvocationToolView { .. }
            | Command::InputHistory { .. }
            | Command::InputStatus { .. }
            | Command::RunControl { .. }
            | Command::LocateRun { .. }
            | Command::InvocationAttribution { .. }
            | Command::ModelRoute { .. }
            | Command::QuoteProof { .. }
            | Command::Status { .. }
            | Command::Reconnect { .. }
            | Command::ReviewTool { .. } => read_request(&self.connection, owner, required()?, req),
            Command::PauseRun { target, pause_id } => pause::request(
                &mut self.connection,
                owner,
                target,
                required()?,
                pause_id,
                None,
            )
            .map(|receipt| Outcome::Pause { receipt }),
            Command::ResumeRun { target, pause_id } => {
                pause::resume(self, owner, target, required()?, pause_id)
                    .map(|receipt| Outcome::Pause { receipt })
            }
            Command::SelectToolView {
                target,
                change_id,
                expected_revision,
                tools,
            } => tool_views::select(
                &mut self.connection,
                owner,
                target,
                required()?,
                change_id,
                expected_revision,
                tools,
            )
            .map(|view| Outcome::ToolView { view }),
            Command::QueueInput {
                target,
                input_id,
                text,
            } => input_queue::enqueue(
                &mut self.connection,
                owner,
                target,
                required()?,
                input_id,
                text,
                None,
            )
            .map(|receipt| Outcome::Input { receipt }),
            Command::CreateThread { thread_id } => {
                self.connection.execute("INSERT INTO agent_threads(owner,thread_id,origin) VALUES(?,?,'explicit') ON CONFLICT(owner,thread_id) DO NOTHING",
                    params![owner,thread_id.as_str()]).map_err(store)?;
                Ok(Outcome::ThreadCreated {
                    thread_id: thread_id.clone(),
                })
            }
            Command::StartRun {
                target: r,
                instruction,
            }
            | Command::StartRoutedRun {
                target: r,
                instruction,
                ..
            }
            | Command::StartQuotedRun {
                target: r,
                instruction,
                ..
            } => {
                let config = new_run.ok_or(HostCode::InvalidRequest)?;
                let paths = match &req.command {
                    Command::StartQuotedRun { paths, .. } => Some(paths.as_slice()),
                    _ => None,
                };
                if r.run_id.as_str() != config.run_id {
                    return Err(HostCode::Forbidden);
                }
                let result = self
                    .start_agent_protocol(
                        config,
                        quoted::start_messages(instruction, paths).map_err(engine)?,
                        AgentAuthority::read(required()?),
                        false,
                        1,
                        match &req.command {
                            Command::StartRoutedRun { route, .. } => {
                                StartBinding::RoutedThread(&r.thread_id, route)
                            }
                            _ => StartBinding::Thread(&r.thread_id, paths),
                        },
                    )
                    .map_err(engine)?;
                Ok(Outcome::RunReceipt {
                    target: r.clone(),
                    phase: phase(result.phase),
                })
            }
            Command::ApproveTool {
                binding,
                expires_unix,
            } => {
                let g = required()?;
                access(&self.connection, owner, &binding.target, g)?;
                let (actual, _) = review(
                    &self.connection,
                    owner,
                    &binding.target,
                    &binding.operation_id,
                )?;
                if &actual != binding {
                    return Err(HostCode::Forbidden);
                }
                let expiry = orange_protocol::events::parse_cursor(expires_unix)
                    .ok_or(HostCode::InvalidRequest)?;
                self.approve_agent_tool(
                    owner,
                    binding.target.run_id.as_str(),
                    binding.operation_id.as_str(),
                    expiry,
                    g,
                )
                .map_err(engine)?;
                Ok(Outcome::ToolApproved { binding: actual })
            }
            Command::CancelRun { target: r } => {
                target(&self.connection, owner, r)?;
                let result = self
                    .cancel_agent_run(owner, r.run_id.as_str())
                    .map_err(engine)?;
                Ok(Outcome::CancellationRecorded {
                    target: r.clone(),
                    phase: phase(result.phase),
                })
            }
        }
    }
}
