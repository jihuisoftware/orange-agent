//! Durable foreground assistant tasks. A saved plan grants no access and
//! loading it never invokes a model, a file picker, or a previously used job.
use super::super::gateway;
use super::*;
use crate::api::studio::{AssistantRun, AssistantStage};

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch("
    CREATE TABLE IF NOT EXISTS assistant_runs_v1(
      id TEXT PRIMARY KEY,session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      version INTEGER NOT NULL CHECK(version>=1),revision TEXT NOT NULL,
      objective TEXT NOT NULL,location TEXT NOT NULL CHECK(location IN ('local','owned','external')),
      target TEXT NOT NULL,budget INTEGER NOT NULL CHECK(budget BETWEEN 64 AND 2048),
      phase TEXT NOT NULL CHECK(phase IN ('planning','planned','invalid')),
      created INTEGER NOT NULL,UNIQUE(session,version));
    CREATE TABLE IF NOT EXISTS assistant_stages_v1(
      run TEXT NOT NULL REFERENCES assistant_runs_v1(id) ON DELETE CASCADE,
      slot INTEGER NOT NULL CHECK(slot BETWEEN 0 AND 5),tool TEXT NOT NULL,query TEXT NOT NULL,
      phase TEXT NOT NULL CHECK(phase IN ('ready','started','observed','waiting','unknown','reserved')),
      attempt TEXT UNIQUE,proof TEXT,report TEXT,
      PRIMARY KEY(run,slot));
    CREATE TABLE IF NOT EXISTS assistant_code_v1(
      session TEXT PRIMARY KEY REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      run TEXT NOT NULL,slot INTEGER NOT NULL,scope TEXT NOT NULL,
      FOREIGN KEY(run,slot) REFERENCES assistant_stages_v1(run,slot) ON DELETE CASCADE);
    CREATE TABLE IF NOT EXISTS assistant_sales_basis_v1(
      session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      report TEXT NOT NULL,sources TEXT NOT NULL,PRIMARY KEY(session,report));
    CREATE UNIQUE INDEX IF NOT EXISTS assistant_report_v1 ON assistant_stages_v1(run,report) WHERE report IS NOT NULL AND tool='sales';
    ").map_err(storage)
}

fn session(scope: &StudioToolScope) -> Result<&str> {
    scope.session_id.as_deref().ok_or_else(changed)
}
fn conflict() -> BridgeError {
    failure("AGENT_TASK_CHANGED")
}
fn blocked() -> BridgeError {
    failure("AGENT_TASK_PENDING")
}

fn read_run(c: &Connection, sid: &str, id: &str) -> Result<AssistantRun> {
    let mut run=c.query_row("SELECT id,version,revision,objective,location,target,budget,phase FROM assistant_runs_v1 WHERE session=? AND id=?",
        params![sid,id],|r| Ok(AssistantRun{id:r.get(0)?,version:r.get(1)?,revision:r.get(2)?,objective:r.get(3)?,
        location:r.get(4)?,target:r.get(5)?,budget:r.get(6)?,phase:r.get(7)?,stages:vec![]})).optional().map_err(storage)?.ok_or_else(conflict)?;
    let mut stmt=c.prepare("SELECT a.slot,a.tool,a.query,a.phase,a.proof,a.report,r.confirmed,d.state
        FROM assistant_stages_v1 a LEFT JOIN studio_sales_outputs_v1 r ON r.session=? AND r.report=a.report
        LEFT JOIN studio_deliveries_v1 d ON d.session=?1 AND (
          (a.tool='code' AND d.kind='repair' AND d.digest=a.report) OR
          (a.tool IN ('web','document','browser') AND d.kind='markdown' AND d.id=a.report))
        WHERE a.run=?2 ORDER BY a.slot").map_err(storage)?;
    let mut rows = stmt.query(params![sid, id]).map_err(storage)?;
    while let Some(row) = rows.next().map_err(storage)? {
        let slot: u32 = row.get(0).map_err(storage)?;
        let name: String = row.get(1).map_err(storage)?;
        let (title, permission) = assistant::tool(&name)?;
        let mut phase: String = row.get(3).map_err(storage)?;
        if slot as usize != run.stages.len() {
            return Err(conflict());
        }
        if phase == "reserved" {
            let confirmed: Option<bool> = row.get(6).map_err(storage)?;
            let status: Option<String> = row.get(7).map_err(storage)?;
            phase = match name.as_str() {
                "code" => status.unwrap_or_else(|| "superseded".into()),
                "sales" if confirmed == Some(true) => "verified".into(),
                "web" | "document" | "browser" if status.as_deref() == Some("completed") => {
                    "verified".into()
                }
                _ => "unknown".into(),
            };
        }
        run.stages.push(AssistantStage {
            slot,
            step: AssistantStep {
                tool: name,
                title: title.into(),
                permission: permission.into(),
                query: row.get(2).map_err(storage)?,
            },
            phase,
            proof: row.get(4).map_err(storage)?,
            report: row.get(5).map_err(storage)?,
        });
    }
    Ok(run)
}

fn runs_for(c: &Connection, sid: &str) -> Result<Vec<AssistantRun>> {
    let mut stmt = c
        .prepare("SELECT id FROM assistant_runs_v1 WHERE session=? ORDER BY version DESC")
        .map_err(storage)?;
    let ids = stmt
        .query_map([sid], |r| r.get::<_, String>(0))
        .map_err(storage)?;
    ids.map(|id| read_run(c, sid, &id.map_err(storage)?))
        .collect()
}

pub(crate) async fn list(handle: String, scope: StudioToolScope) -> Result<Vec<AssistantRun>> {
    local(handle, move |h, c| {
        let auth = tools::ToolAuthority::capture(h, c, Some(scope.clone()))?;
        let out = runs_for(c, session(&scope)?)?;
        auth.check(h, c)?;
        Ok(out)
    })
    .await
}

/// Keep assistant work inside the same ownership boundary as queued turns
/// and delegated missions. All three admission checks run in the allocating
/// transaction. Reading a receipt is always allowed under a live scope.
fn foreground(c: &Connection, sid: &str) -> Result<()> {
    let room = read(c, sid)?;
    if orange_agent_host::journal::active(c, sid)
        .map_err(storage)?
        .is_some()
    {
        return Err(failure("STUDIO_JOB_BUSY"));
    }
    service::ensure_free(c, &room, &room.draft)
}

pub(super) fn before_background(c: &Connection, room: &StudioSession) -> Result<()> {
    let objective = room.draft.trim();
    let mut seen = false;
    for item in runs_for(c, &room.head.id)? {
        if item.objective.trim() != objective {
            continue;
        }
        let pending = item.stages.iter().any(|s| {
            s.phase == "unknown"
                || s.phase == "started" && !matches!(s.step.permission.as_str(), "read" | "files")
        });
        if pending || (!seen && item.phase == "planning") {
            return Err(failure("AGENT_TASK_PENDING"));
        }
        seen = true;
    }
    Ok(())
}

fn begin(
    c: &Connection,
    sid: &str,
    expected: Option<&str>,
    location: &str,
    target: &str,
    budget: u32,
) -> Result<AssistantRun> {
    if !matches!(location, "external" | "owned" | "local")
        || !orange_protocol::valid_digest(target)
        || !(64..=2048).contains(&budget)
        || location != "external" && budget > 512
    {
        return Err(invalid());
    }
    foreground(c, sid)?;
    let existing = runs_for(c, sid)?;
    if existing.first().map(|r| r.revision.as_str()) != expected {
        return Err(conflict());
    }
    if existing.len() >= 32 {
        return Err(failure("AGENT_TASK_LIMIT"));
    }
    let draft: String = c
        .query_row(
            "SELECT draft FROM studio_sessions_v1 WHERE id=? AND archived=0 AND pending IS NULL",
            [sid],
            |r| r.get(0),
        )
        .map_err(storage)?;
    if draft.trim().is_empty() || draft.len() > 1800 || draft.contains('\0') {
        return Err(invalid());
    }
    if location != "local" {
        gateway::allow_outbound(&draft)?;
    }
    let id = key();
    c.execute(
        "INSERT INTO assistant_runs_v1 VALUES(?,?,?,?,?,?,?,?,'planning',?)",
        params![
            id,
            sid,
            existing.len() as u32 + 1,
            key(),
            draft,
            location,
            target,
            budget,
            runs::now()?
        ],
    )
    .map_err(storage)?;
    read_run(c, sid, &id)
}

pub(crate) async fn start(
    handle: String,
    scope: StudioToolScope,
    expected: Option<String>,
    location: String,
    target: String,
    budget: u32,
) -> Result<AssistantRun> {
    local(handle, move |h, c| {
        verify_scope(h, c, &scope)?;
        super::super::resources::before_dispatch(c)?;
        begin(
            c,
            session(&scope)?,
            expected.as_deref(),
            &location,
            &target,
            budget,
        )
    })
    .await
}

fn advance(c: &Connection, sid: &str, id: &str, rev: &str) -> Result<String> {
    let next = key();
    let n=c.execute("UPDATE assistant_runs_v1 SET revision=? WHERE id=? AND session=? AND revision=? AND
       objective=(SELECT draft FROM studio_sessions_v1 WHERE id=? AND archived=0 AND pending IS NULL)",
        params![next,id,sid,rev,sid]).map_err(storage)?;
    if n != 1 {
        return Err(conflict());
    }
    Ok(next)
}

fn adopt(
    c: &Connection,
    sid: &str,
    id: &str,
    rev: &str,
    proposal: &str,
    workspace: bool,
) -> Result<AssistantRun> {
    foreground(c, sid)?;
    let r = read_run(c, sid, id)?;
    if r.phase != "planning"
        || runs_for(c, sid)?
            .iter()
            .any(|later| later.version > r.version && later.objective.trim() == r.objective.trim())
    {
        return Err(conflict());
    }
    advance(c, sid, id, rev)?;
    let steps = match assistant::decode(proposal, workspace) {
        Ok(plan) => plan,
        Err(_) => {
            c.execute(
                "UPDATE assistant_runs_v1 SET phase='invalid' WHERE id=?",
                [id],
            )
            .map_err(storage)?;
            return read_run(c, sid, id);
        }
    };
    for (slot, step) in steps.into_iter().enumerate() {
        c.execute(
            "INSERT INTO assistant_stages_v1(run,slot,tool,query,phase) VALUES(?,?,?,?,'ready')",
            params![id, slot as u32, step.tool, step.query],
        )
        .map_err(storage)?;
    }
    c.execute(
        "UPDATE assistant_runs_v1 SET phase='planned' WHERE id=?",
        [id],
    )
    .map_err(storage)?;
    read_run(c, sid, id)
}

pub(crate) async fn planned(
    handle: String,
    scope: StudioToolScope,
    id: String,
    revision: String,
    proposal: String,
) -> Result<AssistantRun> {
    local(handle, move |h, c| {
        let workspace = verify_scope(h, c, &scope)?.is_some();
        adopt(c, session(&scope)?, &id, &revision, &proposal, workspace)
    })
    .await
}

fn revise(
    c: &Connection,
    sid: &str,
    original: &AssistantRun,
    stage: &AssistantStage,
    expected: Option<&str>,
) -> Result<AssistantRun> {
    if stage.phase != "verified"
        || stage.step.tool != "sales"
        || stage.report.is_none()
        || stage.report.as_deref() != expected
    {
        return Err(blocked());
    }
    // Only branch from an actual confirmed receipt in this session. Neither
    // the model nor a client can supply prior totals or an arbitrary plan.
    let parent = stage.report.as_deref().ok_or_else(blocked)?;
    let current = runs_for(c, sid)?;
    if current.iter().flat_map(|r| &r.stages).any(|s| {
        s.step.tool == "sales" && s.proof.as_deref() == Some(parent) && s.phase != "verified"
    }) {
        return Err(blocked());
    }
    let item = begin(
        c,
        sid,
        current.first().map(|r| r.revision.as_str()),
        &original.location,
        &original.target,
        original.budget,
    )?;
    if item.objective != original.objective {
        return Err(conflict());
    }
    let run = adopt(
        c,
        sid,
        &item.id,
        &item.revision,
        r#"{"steps":[{"tool":"sales"}]}"#,
        false,
    )?;
    ensure(
        c.execute(
            "UPDATE assistant_stages_v1 SET proof=? WHERE run=? AND slot=0",
            params![parent, run.id],
        )
        .map_err(storage)?,
    )?;
    read_run(c, sid, &run.id)
}

fn transition(
    c: &Connection,
    sid: &str,
    id: &str,
    revision: &str,
    slot: u32,
    command: &str,
    proof: Option<&str>,
) -> Result<AssistantRun> {
    if command == "claim" {
        foreground(c, sid)?;
    }
    let run = read_run(c, sid, id)?;
    if run.revision != revision || run.phase != "planned" {
        return Err(conflict());
    }
    let stage = run.stages.get(slot as usize).ok_or_else(conflict)?;
    let read = stage.step.permission == "read";
    let recoverable = read
        || matches!(
            stage.step.tool.as_str(),
            "sales" | "document" | "code" | "terminal"
        );
    if proof.is_some_and(|v| !orange_protocol::valid_digest(v)) {
        return Err(invalid());
    }
    if command == "revise" {
        return revise(c, sid, &run, stage, proof);
    }
    let proof = if stage.step.tool == "sales" {
        if proof.is_some() {
            return Err(invalid());
        }
        stage.proof.as_deref()
    } else {
        proof
    };
    let next = match command {
        "claim"
            if (proof.is_none() || stage.step.tool == "sales")
                && (stage.phase == "ready"
                    || stage.phase == "waiting"
                    || (recoverable && stage.phase == "started" && stage.report.is_none())) =>
        {
            "started"
        }
        "read" if read && stage.phase == "started" && proof.is_some() => "observed",
        "waiting"
            if (recoverable || matches!(stage.step.tool.as_str(), "web" | "browser"))
                && stage.phase == "started"
                && stage.report.is_none() =>
        {
            "waiting"
        }
        "observed"
            if !read
                && !matches!(stage.step.tool.as_str(), "sales" | "terminal")
                && stage.phase == "started"
                && proof.is_some() =>
        {
            "observed"
        }
        "unknown" if !read && stage.phase == "started" && stage.report.is_none() => "unknown",
        _ => return Err(blocked()),
    };
    let new_rev = advance(c, sid, id, revision)?;
    if next == "started" && stage.step.tool == "code" {
        c.execute(
            "DELETE FROM assistant_code_v1 WHERE session=? AND run=? AND slot=?",
            params![sid, id, slot],
        )
        .map_err(storage)?;
    }
    let attempt = (next == "started").then_some(new_rev);
    let n=c.execute("UPDATE assistant_stages_v1 SET phase=?,attempt=?,proof=? WHERE run=? AND slot=? AND report IS NULL",
        params![next,attempt,proof,id,slot]).map_err(storage)?;
    if n != 1 {
        return Err(conflict());
    }
    read_run(c, sid, id)
}

pub(crate) async fn step(
    handle: String,
    scope: StudioToolScope,
    id: String,
    revision: String,
    slot: u32,
    command: String,
    proof: Option<String>,
) -> Result<AssistantRun> {
    local(handle, move |h, c| {
        verify_scope(h, c, &scope)?;
        transition(
            c,
            session(&scope)?,
            &id,
            &revision,
            slot,
            &command,
            proof.as_deref(),
        )
    })
    .await
}

/// Part of the same transaction as sales::receipts::reserve. A lost
/// acknowledgement must always resolve to this exact workbook/document pair.
pub(super) fn bind_sales(
    c: &Connection,
    scope: &StudioToolScope,
    attempt: &str,
    report: &str,
) -> Result<()> {
    let sid = session(scope)?;
    let id = c
        .query_row(
            "SELECT a.run FROM assistant_stages_v1 a JOIN assistant_runs_v1 t ON t.id=a.run
        WHERE t.session=? AND t.revision=? AND a.attempt=? AND a.tool='sales' AND a.phase='started'
        AND a.report IS NULL",
            params![sid, attempt, attempt],
            |r| r.get::<_, String>(0),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(conflict)?;
    advance(c, sid, &id, attempt)?;
    ensure(c.execute("UPDATE assistant_stages_v1 SET report=?,phase='reserved',attempt=NULL WHERE run=? AND attempt=?",
        params![report,id,attempt]).map_err(storage)?)
}

/// Attach the Markdown intent before the native writer can receive bytes.
/// The session receipt (not a model or the UI) resolves the final state.
pub(super) fn bind_research(
    c: &Connection,
    scope: &StudioToolScope,
    attempt: &str,
    receipt: &str,
) -> Result<()> {
    let sid = session(scope)?;
    let run=c.query_row("SELECT a.run FROM assistant_stages_v1 a JOIN assistant_runs_v1 t ON t.id=a.run
        WHERE t.session=? AND t.revision=? AND a.attempt=? AND a.tool IN ('web','document','browser') AND a.phase='started'
        AND a.report IS NULL",params![sid,attempt,attempt],|r|r.get::<_,String>(0)).optional().map_err(storage)?.ok_or_else(conflict)?;
    advance(c, sid, &run, attempt)?;
    ensure(c.execute("UPDATE assistant_stages_v1 SET report=?,phase='reserved',attempt=NULL WHERE run=? AND attempt=?",
      params![receipt,run,attempt]).map_err(storage)?)
}

#[cfg(target_os = "macos")]
pub(in crate::host) fn attach_code(
    c: &Connection,
    scope: &StudioToolScope,
    attempt: Option<&str>,
    review: Option<&str>,
) -> Result<()> {
    let sid = session(scope)?;
    if let Some(identity) = review {
        if attempt.is_some() {
            return Err(conflict());
        }
        // Review can continue an existing binding only for that exact diff.
        c.execute("DELETE FROM assistant_code_v1 WHERE session=? AND NOT EXISTS (
             SELECT 1 FROM assistant_stages_v1 a WHERE a.run=assistant_code_v1.run AND a.slot=assistant_code_v1.slot AND a.report=?)",params![sid,identity]).map_err(storage)?;
        return Ok(());
    }
    c.execute("DELETE FROM assistant_code_v1 WHERE session=?", [sid])
        .map_err(storage)?;
    let Some(token) = attempt else {
        return Ok(());
    };
    let (run, slot) = c
        .query_row(
            "SELECT a.run,a.slot FROM assistant_stages_v1 a JOIN assistant_runs_v1 t ON t.id=a.run
        WHERE t.session=? AND t.revision=? AND a.attempt=? AND a.tool='code' AND a.phase='started'
        AND a.report IS NULL",
            params![sid, token, token],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, u32>(1)?)),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(conflict)?;
    advance(c, sid, &run, token)?;
    ensure(
        c.execute(
            "INSERT INTO assistant_code_v1(session,run,slot,scope) VALUES(?,?,?,?)",
            params![
                sid,
                run,
                slot,
                work::digest(serde_json::to_vec(scope).map_err(storage)?)
            ],
        )
        .map_err(storage)?,
    )
}

#[cfg(target_os = "macos")]
pub(super) fn record_code(c: &Connection, scope: &StudioToolScope, digest: &str) -> Result<()> {
    let sid = session(scope)?;
    let link = c
        .query_row(
            "SELECT run,slot FROM assistant_code_v1 WHERE session=? AND scope=?",
            params![
                sid,
                work::digest(serde_json::to_vec(scope).map_err(storage)?)
            ],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, u32>(1)?)),
        )
        .optional()
        .map_err(storage)?;
    if let Some((run, slot)) = link {
        ensure(c.execute("UPDATE assistant_stages_v1 SET phase='reserved',attempt=NULL,report=? WHERE run=? AND slot=? AND tool='code' AND phase IN ('started','reserved')",params![digest,run,slot]).map_err(storage)?)?;
        ensure(
            c.execute(
                "UPDATE assistant_runs_v1 SET revision=? WHERE session=? AND id=?",
                params![key(), sid, run],
            )
            .map_err(storage)?,
        )?;
    }
    Ok(())
}

pub(super) struct FilterRun {
    id: String,
    slot: u32,
    revision: String,
}
pub(super) fn take_filter(
    c: &Connection,
    scope: &StudioToolScope,
    token: &str,
) -> Result<FilterRun> {
    let sid = session(scope)?;
    foreground(c, sid)?;
    let (id,slot)=c.query_row("SELECT a.run,a.slot FROM assistant_stages_v1 a JOIN assistant_runs_v1 r ON r.id=a.run
       WHERE r.session=? AND r.revision=? AND a.tool='terminal' AND a.attempt=? AND a.phase='started'",
       params![sid,token,token],|r|Ok((r.get::<_,String>(0)?,r.get::<_,u32>(1)?))).optional().map_err(storage)?.ok_or_else(conflict)?;
    let revision = advance(c, sid, &id, token)?;
    ensure(
        c.execute(
            "UPDATE assistant_stages_v1 SET attempt=NULL WHERE run=? AND slot=? AND attempt=?",
            params![id, slot, token],
        )
        .map_err(storage)?,
    )?;
    Ok(FilterRun { id, slot, revision })
}
pub(super) fn settle_filter(
    c: &Connection,
    scope: &StudioToolScope,
    job: FilterRun,
    digest: Option<&str>,
) -> Result<()> {
    advance(c, session(scope)?, &job.id, &job.revision)?;
    ensure(c.execute("UPDATE assistant_stages_v1 SET phase=?,proof=? WHERE run=? AND slot=? AND tool='terminal' AND phase='started' AND attempt IS NULL",
      params![if digest.is_some(){"observed"}else{"waiting"},digest,job.id,job.slot]).map_err(storage)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn setup() -> (tempfile::TempDir, Connection, String) {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        let c = db(dir.path()).unwrap();
        let sid = insert(&c, "personal", "报告").unwrap();
        c.execute(
            "UPDATE studio_sessions_v1 SET draft='月报' WHERE id=?",
            [&sid],
        )
        .unwrap();
        (dir, c, sid)
    }
    #[test]
    fn recovery_does_not_replay_or_confuse_another_report() {
        let (dir, c, sid) = setup();
        let r = begin(&c, &sid, None, "external", &"1".repeat(64), 2048).unwrap();
        assert!(begin(&c, &sid, None, "local", &"1".repeat(64), 512).is_err());
        let r = adopt(
            &c,
            &sid,
            &r.id,
            &r.revision,
            r#"{"steps":[{"tool":"sales"}]}"#,
            false,
        )
        .unwrap();
        let first = transition(&c, &sid, &r.id, &r.revision, 0, "claim", None).unwrap();
        drop(c);
        let c = db(dir.path()).unwrap();
        let r = runs_for(&c, &sid).unwrap().remove(0);
        assert_eq!(r.revision, first.revision);
        let now = transition(&c, &sid, &r.id, &r.revision, 0, "claim", None).unwrap();
        let scope = StudioToolScope {
            project_id: "personal".into(),
            project_revision: "v".into(),
            session_id: Some(sid.clone()),
            session_revision: None,
        };
        let report = "a".repeat(64);
        assert!(bind_sales(&c, &scope, &first.revision, &report).is_err());
        c.execute("INSERT INTO studio_sales_outputs_v1 VALUES('personal',?,?,'w','d',1,0),('personal',?,'other','w','d',1,1)",params![sid,report,sid]).unwrap();
        bind_sales(&c, &scope, &now.revision, &report).unwrap();
        drop(c);
        let c = db(dir.path()).unwrap();
        let unknown = read_run(&c, &sid, &r.id).unwrap();
        assert_eq!(unknown.stages[0].phase, "unknown");
        assert!(transition(&c, &sid, &r.id, &unknown.revision, 0, "claim", None).is_err());
        c.execute(
            "UPDATE studio_sales_outputs_v1 SET confirmed=1 WHERE report=?",
            [&report],
        )
        .unwrap();
        assert_eq!(
            read_run(&c, &sid, &r.id).unwrap().stages[0].phase,
            "verified"
        );
        let fork = || {
            transition(
                &c,
                &sid,
                &r.id,
                &unknown.revision,
                0,
                "revise",
                Some(&report),
            )
        };
        let child = fork().unwrap();
        assert_eq!(child.version, 2);
        assert!(fork().is_err());
        let claim = transition(&c, &sid, &child.id, &child.revision, 0, "claim", None).unwrap();
        assert_eq!(claim.stages[0].proof.as_ref(), Some(&report));
        assert!(claim.stages[0].report.is_none());
        assert_eq!(
            read_run(&c, &sid, &r.id).unwrap().stages[0].phase,
            "verified"
        );
        c.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [&sid])
            .unwrap();
        assert!(runs_for(&c, &sid).unwrap().is_empty());
        assert_eq!(
            c.query_row("SELECT count(*) FROM assistant_stages_v1", [], |row| row
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
    }
    #[test]
    fn assistant_and_delegation_exclude_duplicate_submissions() {
        let (_dir, c, sid) = setup();
        let room = read(&c, &sid).unwrap();
        let r = begin(&c, &sid, None, "local", &"a".repeat(64), 512).unwrap();
        assert!(before_background(&c, &room).is_err());
        let next = begin(&c, &sid, Some(&r.revision), "local", &"a".repeat(64), 512).unwrap();
        let payload = r#"{"steps":[{"tool":"write"}]}"#;
        assert!(adopt(&c, &sid, &r.id, &r.revision, payload, false).is_err());
        let next = adopt(&c, &sid, &next.id, &next.revision, payload, false).unwrap();
        assert!(before_background(&c, &room).is_ok());
        let fingerprint = orange_agent_host::journal::fingerprint(&[
            "studio-service-turn-v1",
            &sid,
            "0",
            room.draft.trim(),
        ]);
        c.execute("INSERT INTO studio_service_links_v1 VALUES('job','scope',?,?,'mission:uncertain',0,0,256)",params![sid,fingerprint]).unwrap();
        let claim = || transition(&c, &sid, &next.id, &next.revision, 0, "claim", None);
        assert!(claim().is_err());
        assert!(
            begin(
                &c,
                &sid,
                Some(&next.revision),
                "local",
                &"a".repeat(64),
                512
            )
            .is_err()
        );
        c.execute(
            "UPDATE studio_service_links_v1 SET phase='mission:cancelled'",
            [],
        )
        .unwrap();
        assert!(claim().is_ok());
        assert!(before_background(&c, &room).is_err());
    }

    #[test]
    fn only_the_matching_research_intent_can_resolve() {
        let (_dir, c, sid) = setup();
        let r = begin(&c, &sid, None, "local", &"1".repeat(64), 512).unwrap();
        let r = adopt(
            &c,
            &sid,
            &r.id,
            &r.revision,
            r#"{"steps":[{"tool":"document"}]}"#,
            false,
        )
        .unwrap();
        let r = transition(&c, &sid, &r.id, &r.revision, 0, "claim", None).unwrap();
        let scope = StudioToolScope {
            project_id: "personal".into(),
            project_revision: "v".into(),
            session_id: Some(sid.clone()),
            session_revision: None,
        };
        c.execute("INSERT INTO studio_deliveries_v1 VALUES('note','personal',?,'markdown','digest','unknown',0)",[&sid]).unwrap();
        assert!(bind_research(&c, &scope, "old", "note").is_err());
        bind_research(&c, &scope, &r.revision, "note").unwrap();
        let item = read_run(&c, &sid, &r.id).unwrap();
        assert_eq!(item.stages[0].phase, "unknown");
        assert!(transition(&c, &sid, &r.id, &item.revision, 0, "claim", None).is_err());
        c.execute(
            "UPDATE studio_deliveries_v1 SET state='completed' WHERE id='note'",
            [],
        )
        .unwrap();
        assert_eq!(
            read_run(&c, &sid, &r.id).unwrap().stages[0].phase,
            "verified"
        );
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn a_new_desk_cannot_replace_a_previous_assistant_diff() {
        let (_dir, c, sid) = setup();
        let r = begin(&c, &sid, None, "local", &"1".repeat(64), 512).unwrap();
        let r = adopt(
            &c,
            &sid,
            &r.id,
            &r.revision,
            r#"{"steps":[{"tool":"code"}]}"#,
            true,
        )
        .unwrap();
        let r = transition(&c, &sid, &r.id, &r.revision, 0, "claim", None).unwrap();
        let scope = StudioToolScope {
            project_id: "personal".into(),
            project_revision: "v".into(),
            session_id: Some(sid.clone()),
            session_revision: None,
        };
        assert!(attach_code(&c, &scope, Some("old"), None).is_err());
        attach_code(&c, &scope, Some(&r.revision), None).unwrap();
        delivery::record_repair(&c, &scope, "diff", "proposed").unwrap();
        let item = read_run(&c, &sid, &r.id).unwrap();
        assert_eq!(item.stages[0].phase, "proposed");
        assert!(transition(&c, &sid, &r.id, &item.revision, 0, "claim", None).is_err());
        attach_code(&c, &scope, None, Some("diff")).unwrap();
        delivery::record_repair(&c, &scope, "diff", "unknown").unwrap();
        assert_eq!(
            read_run(&c, &sid, &r.id).unwrap().stages[0].phase,
            "unknown"
        );
        delivery::record_repair(&c, &scope, "result", "applied").unwrap();
        assert_eq!(
            read_run(&c, &sid, &r.id).unwrap().stages[0].phase,
            "applied"
        );
        attach_code(&c, &scope, None, None).unwrap();
        delivery::record_repair(&c, &scope, "new", "proposed").unwrap();
        let stale = read_run(&c, &sid, &r.id).unwrap();
        assert_eq!(stale.stages[0].phase, "superseded");
        assert_eq!(stale.stages[0].report.as_deref(), Some("result"));
    }
    #[test]
    fn filters_consume_exactly_one_attempt_and_never_accept_a_ui_receipt() {
        let (_dir, c, sid) = setup();
        let scope = StudioToolScope {
            project_id: "personal".into(),
            project_revision: "v".into(),
            session_id: Some(sid.clone()),
            session_revision: None,
        };
        let r = begin(&c, &sid, None, "local", &"a".repeat(64), 64).unwrap();
        let planned = adopt(
            &c,
            &sid,
            &r.id,
            &r.revision,
            r#"{"steps":[{"tool":"terminal"}]}"#,
            false,
        )
        .unwrap();
        let run = transition(&c, &sid, &r.id, &planned.revision, 0, "claim", None).unwrap();
        assert!(
            transition(
                &c,
                &sid,
                &r.id,
                &run.revision,
                0,
                "observed",
                Some(&"b".repeat(64))
            )
            .is_err()
        );
        let token = take_filter(&c, &scope, &run.revision).unwrap();
        assert!(take_filter(&c, &scope, &run.revision).is_err());
        settle_filter(&c, &scope, token, None).unwrap();
        let next = read_run(&c, &sid, &r.id).unwrap();
        assert_eq!(next.stages[0].phase, "waiting");
        let retry = transition(&c, &sid, &r.id, &next.revision, 0, "claim", None).unwrap();
        let token = take_filter(&c, &scope, &retry.revision).unwrap();
        settle_filter(&c, &scope, token, Some(&"c".repeat(64))).unwrap();
        let receipt = read_run(&c, &sid, &r.id).unwrap();
        assert_eq!(receipt.stages[0].phase, "observed");
        assert!(transition(&c, &sid, &r.id, &receipt.revision, 0, "claim", None).is_err());
        for tool in ["browser", "terminal"] {
            assert!(
                assistant::decode(
                    &format!(r#"{{"steps":[{{"tool":"{tool}","query":"untrusted"}}]}}"#),
                    true
                )
                .is_err()
            );
        }
    }
    #[test]
    fn stale_draft_and_uncertain_writes_cannot_run() {
        let (_dir, c, sid) = setup();
        let r = begin(&c, &sid, None, "local", &"1".repeat(64), 512).unwrap();
        let r = adopt(
            &c,
            &sid,
            &r.id,
            &r.revision,
            r#"{"steps":[{"tool":"write"},{"tool":"database"}]}"#,
            false,
        )
        .unwrap();
        let r = transition(&c, &sid, &r.id, &r.revision, 0, "claim", None).unwrap();
        assert!(transition(&c, &sid, &r.id, &r.revision, 0, "claim", None).is_err());
        let r = transition(&c, &sid, &r.id, &r.revision, 0, "unknown", None).unwrap();
        assert!(transition(&c, &sid, &r.id, &r.revision, 0, "claim", None).is_err());
        c.execute(
            "UPDATE studio_sessions_v1 SET draft='changed' WHERE id=?",
            [&sid],
        )
        .unwrap();
        assert!(transition(&c, &sid, &r.id, &r.revision, 1, "claim", None).is_err());
        assert!(read_run(&c, "other", &r.id).is_err());
    }
}
