//! Foreground analysis recipes. A journal entry is not permission. The
//! material and live results stay in memory. A final text commitment permits
//! an exact, user-supplied copy to be reviewed for the local summary only.
use super::*;
use orange_agent_adapter::Engine;
mod changes;
pub(crate) use changes::revise;

#[derive(Clone, serde::Serialize)]
pub(super) struct Step {
    run: String,
    ordinal: usize,
    generation: usize,
    commitment: String,
    summary_engine: Option<String>,
}

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch("CREATE TABLE IF NOT EXISTS studio_extension_flows_v1(
        id TEXT PRIMARY KEY, project TEXT NOT NULL REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
        session TEXT REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
        source TEXT NOT NULL, commitment TEXT NOT NULL, created INTEGER NOT NULL,
        state TEXT NOT NULL CHECK(state IN ('ready','unknown','completed','tool_error','cancelled')),
        record TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS studio_flows_scope_v1 ON studio_extension_flows_v1(project,session,state,created);
        CREATE TABLE IF NOT EXISTS studio_flow_summary_v1(
          flow TEXT PRIMARY KEY REFERENCES studio_extension_flows_v1(id) ON DELETE CASCADE,
          commitment TEXT NOT NULL);")
        .map_err(storage)
}

fn malformed() -> BridgeError {
    failure("MCP_FLOW_INVALID")
}
fn stale() -> BridgeError {
    failure("MCP_FLOW_CHANGED")
}
fn missing() -> BridgeError {
    failure("MCP_FLOW_INPUT")
}

fn total(run: &ExtensionFlow) -> usize {
    run.steps.len() + usize::from(run.skill_digest.is_some())
}
pub(in crate::host) fn decode(id: String, state: String, record: String) -> Result<ExtensionFlow> {
    let flow: ExtensionFlow = serde_json::from_str(&record).map_err(storage)?;
    let count = flow.completed as usize;
    let valid = match state.as_str() {
        "completed" => count == total(&flow) && count == flow.calls.len(),
        "cancelled" => {
            count < total(&flow) && (flow.calls.len() == count || flow.calls.len() == count + 1)
        }
        "ready" => count < total(&flow) && count == flow.calls.len(),
        "unknown" | "tool_error" => count < total(&flow) && count + 1 == flow.calls.len(),
        _ => false,
    };
    if flow.id != id
        || state != flow.state
        || !(1..=4).contains(&flow.steps.len())
        || flow.skill_digest.is_some() != flow.skill_revision.is_some()
        || !changes::valid(&flow)
        || !valid
    {
        return Err(stale());
    }
    Ok(flow)
}
fn load(
    c: &Connection,
    scope: &StudioToolScope,
    id: &str,
) -> Result<Option<(String, ExtensionFlow)>> {
    let row: Option<(String, String, String)> = c
        .query_row(
            "SELECT commitment,state,record FROM studio_extension_flows_v1
         WHERE id=? AND project=? AND session IS ?",
            params![id, scope.project_id, scope.session_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .map_err(storage)?;
    row.map(|(key, state, data)| Ok((key, decode(id.to_owned(), state, data)?)))
        .transpose()
}

fn update(c: &Connection, scope: &StudioToolScope, run: &ExtensionFlow, old: &str) -> Result<()> {
    let changed = c
        .execute(
            "UPDATE studio_extension_flows_v1 SET state=?,record=?
         WHERE id=? AND project=? AND session IS ? AND state=?",
            params![
                run.state,
                serde_json::to_string(run).map_err(storage)?,
                run.id,
                scope.project_id,
                scope.session_id,
                old
            ],
        )
        .map_err(storage)?;
    if changed != 1 {
        return Err(stale());
    }
    Ok(())
}

// A schema match is a local planning hint only. The transport still
// checks the exact descriptor and pairing at each actual invocation.
fn text_field<'a>(
    p: &ExtensionPlugin,
    entry: &'a Entry,
) -> std::result::Result<&'a str, &'static str> {
    let schema = &entry.raw["inputSchema"];
    let hints = &entry.raw["annotations"];
    if !p.enabled {
        return Err("disabled");
    }
    if !p.tool.read_only_hint
        || hints["openWorldHint"] != false
        || hints["destructiveHint"] != false
    {
        return Err("permissions");
    }
    let field = schema["required"]
        .get(0)
        .and_then(Value::as_str)
        .ok_or("schema")?;
    if p.tool.asset_type.is_some()
        || schema["additionalProperties"] != false
        || schema["properties"]
            .as_object()
            .is_none_or(|o| o.len() != 1)
        || schema["required"] != json!([field])
        || schema["properties"][field]["type"] != "string"
        || field.is_empty()
        || field.len() > 64
        || !field
            .bytes()
            .all(|v| v.is_ascii_alphanumeric() || v == b'_')
    {
        return Err("schema");
    }
    Ok(field)
}

pub(crate) async fn capabilities(
    handle: String,
    scope: StudioToolScope,
) -> Result<Vec<FlowCapability>> {
    local(&handle, move |h| {
        let mut c = db(h)?;
        let tx = c.transaction().map_err(storage)?;
        let authority = ToolAuthority::capture(h, &tx, Some(scope))?;
        let mut q = tx
            .prepare("SELECT pin FROM extension_inventory ORDER BY server,name,port")
            .map_err(storage)?;
        let mut rows = q.query([]).map_err(storage)?;
        let mut out = vec![];
        while let Some(row) = rows.next().map_err(storage)? {
            let pin: String = row.get(0).map_err(storage)?;
            let (plugin, entry) = read(&tx, &pin)?;
            let reason = text_field(&plugin, &entry)
                .err()
                .or_else(|| h.extensions.binding(&plugin.tool).err().map(|_| "pairing"))
                .map(str::to_owned);
            out.push(FlowCapability { plugin, reason });
        }
        authority.check(h, &tx)?;
        Ok(out)
    })
    .await
}

fn bindings(
    h: &Host,
    c: &Connection,
    flow: &ExtensionFlow,
) -> Result<Vec<(ExtensionPlugin, Entry, Option<pairing::Access>)>> {
    let mut items = vec![];
    let mut pins = std::collections::HashSet::new();
    for b in &flow.steps {
        let (p, entry) = read(c, &b.pin)?;
        if !pins.insert(&b.pin)
            || p.revision != b.revision
            || p.tool.name != b.name
            || text_field(&p, &entry) != Ok(b.field.as_str())
        {
            return Err(stale());
        }
        let session = h.extensions.binding(&p.tool)?;
        items.push((p, entry, session));
    }
    if let (Some(digest), Some(rev)) = (&flow.skill_digest, &flow.skill_revision) {
        let valid = h
            .journal
            .skills(super::super::LOCAL_OWNER)
            .map_err(runs::engine_error)?
            .into_iter()
            .any(|s| {
                s.enabled
                    && s.pin.digest == *digest
                    && s.revision.to_string() == *rev
                    && s.tools.is_empty()
                    && s.required_model_profile.is_none()
            });
        if !valid {
            return Err(failure("MCP_SKILL"));
        }
    }
    Ok(items)
}

fn pin(
    h: &Host,
    c: &Connection,
    step: &Step,
    scope: Option<&StudioToolScope>,
    state: &str,
) -> Result<ExtensionFlow> {
    let (commitment, run) = load(c, scope.ok_or_else(stale)?, &step.run)?.ok_or_else(stale)?;
    if run.state != state
        || commitment != step.commitment
        || run.adjustments.len() != step.generation
        || run.completed as usize != step.ordinal
    {
        return Err(stale());
    }
    bindings(h, c, &run)?;
    Ok(run)
}

pub(super) fn check(
    h: &Host,
    c: &Connection,
    step: &Step,
    scope: Option<&StudioToolScope>,
) -> Result<()> {
    pin(h, c, step, scope, "ready").map(|_| ())
}

// This is the same transaction as the normal MCP reservation, before dispatch.
pub(super) fn reserve(
    h: &Host,
    c: &rusqlite::Transaction<'_>,
    step: &Step,
    scope: Option<&StudioToolScope>,
    id: &str,
) -> Result<()> {
    let mut run = pin(h, c, step, scope, "ready")?;
    if step.summary_engine.is_some() != (step.ordinal == run.steps.len()) {
        return Err(stale());
    }
    run.summary_engine = step.summary_engine.clone();
    run.calls.push(id.to_owned());
    run.state = "unknown".into();
    update(c, scope.ok_or_else(stale)?, &run, "ready")
}

pub(super) fn finish(
    h: &Host,
    c: &rusqlite::Transaction<'_>,
    step: &Step,
    scope: Option<&StudioToolScope>,
    id: &str,
    state: &str,
    output: Option<&str>,
) -> Result<()> {
    let mut run = pin(h, c, step, scope, "unknown")?;
    if run.calls.last().is_none_or(|v| v != id) {
        return Err(stale());
    }
    run.state = match state {
        "completed" => {
            run.completed += 1;
            if run.skill_digest.is_some() && run.completed as usize == run.steps.len() {
                if let Some(text) = output.filter(|s| !s.trim().is_empty() && s.len() <= 2900) {
                    c.execute(
                        "INSERT INTO studio_flow_summary_v1(flow,commitment) VALUES(?,?)",
                        params![run.id, output_key(&run.id, id, text)?],
                    )
                    .map_err(storage)?;
                }
            }
            if run.completed as usize == total(&run) {
                "completed"
            } else {
                "ready"
            }
        }
        "tool_error" => "tool_error",
        _ => return Err(stale()),
    }
    .into();
    update(c, scope.ok_or_else(stale)?, &run, "unknown")
}

pub(crate) async fn list(handle: String, scope: StudioToolScope) -> Result<Vec<ExtensionFlow>> {
    local(&handle, move |h|{
        let mut c=db(h)?;
        let tx=c.transaction().map_err(storage)?;
        let authority=ToolAuthority::capture(h,&tx,Some(scope.clone()))?;
        let mut statement=tx.prepare("SELECT id,state,record FROM studio_extension_flows_v1
          WHERE project=? AND session IS ? ORDER BY state='unknown' DESC,state='ready' DESC,state='tool_error' DESC,rowid DESC LIMIT 80").map_err(storage)?;
        let mut rows=statement.query(params![scope.project_id,scope.session_id]).map_err(storage)?;
        let mut data=vec![];
        while let Some(row)=rows.next().map_err(storage)? {
            data.push(decode(row.get(0).map_err(storage)?,row.get(1).map_err(storage)?,row.get(2).map_err(storage)?)?);
        }
        authority.check(h,&tx)?;
        Ok(data)
    }).await
}

fn output_key(flow: &str, output: &str, text: &str) -> Result<String> {
    hash(&("local-flow-summary-v1", flow, output, text))
}

// A supplied copy is never inserted in Registry.output, so it cannot become
// a new tool response, attachment, marketplace transfer or generic skill input.
fn restored_prompt(
    h: &Host,
    c: &Connection,
    run: &ExtensionFlow,
    output: &str,
    text: &str,
) -> Result<String> {
    let (Some(digest), Some(revision)) = (&run.skill_digest, &run.skill_revision) else {
        return Err(stale());
    };
    if (run.completed as usize) < run.steps.len()
        || run.calls.get(run.steps.len() - 1).map(String::as_str) != Some(output)
        || text.len() > 2900
        || text.trim().is_empty()
    {
        return Err(stale());
    }
    let expected: Option<String> = c
        .query_row(
            "SELECT commitment FROM studio_flow_summary_v1 WHERE flow=?",
            [&run.id],
            |r| r.get(0),
        )
        .optional()
        .map_err(storage)?;
    if expected.ok_or_else(|| failure("MCP_FLOW_NO_COPY"))? != output_key(&run.id, output, text)? {
        return Err(failure("MCP_FLOW_COPY_MISMATCH"));
    }
    bindings(h, c, run)?;
    skill_prompt(h, digest, revision, text)
}

pub(crate) async fn visible(
    handle: String,
    scope: StudioToolScope,
    id: String,
    output: String,
    supplied: Option<String>,
) -> Result<()> {
    local(&handle, move |h| {
        let c = db(h)?;
        let (_, run) = load(&c, &scope, &id)?.ok_or_else(stale)?;
        if !matches!(run.state.as_str(), "completed" | "ready")
            || run.completed == 0
            || run
                .calls
                .get((run.completed as usize).min(run.steps.len()) - 1)
                != Some(&output)
        {
            return Err(stale());
        }
        if let Some(text) = supplied {
            let authority = ToolAuthority::capture(h, &c, Some(scope))?;
            restored_prompt(h, &c, &run, &output, &text)?;
            return authority.check(h, &c);
        }
        let out = h
            .extensions
            .output
            .as_ref()
            .filter(|v| {
                v.id == output
                    && v.authority.scope() == Some(&scope)
                    && v.exportable
                    && v.issued.elapsed() < Duration::from_secs(TTL)
            })
            .ok_or_else(stale)?;
        out.authority.check(h, &c)?;
        bindings(h, &c, &run)?;
        Ok(())
    })
    .await
}

pub(crate) async fn cancel(handle: String, scope: StudioToolScope, id: String) -> Result<()> {
    local(&handle, move |h| {
        let mut c = db(h)?;
        let tx = c
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        let authority = ToolAuthority::capture(h, &tx, Some(scope.clone()))?;
        let (_, mut run) = load(&tx, &scope, &id)?.ok_or_else(stale)?;
        if run.state == "cancelled" {
            return Ok(());
        }
        if !matches!(run.state.as_str(), "ready" | "tool_error") {
            return Err(stale());
        }
        let old = std::mem::replace(&mut run.state, "cancelled".into());
        update(&tx, &scope, &run, &old)?;
        authority.check(h, &tx)?;
        tx.commit().map_err(storage)?;
        if h.extensions
            .batch
            .iter()
            .any(|p| p.step.as_ref().is_some_and(|s| s.run == id))
        {
            h.extensions.batch.clear();
        }
        if h.extensions
            .output
            .as_ref()
            .is_some_and(|o| run.calls.contains(&o.id))
        {
            h.extensions.output = None;
        }
        Ok(())
    })
    .await
}

fn existing(
    c: &Connection,
    scope: &StudioToolScope,
    id: &str,
    commitment: &str,
) -> Result<Option<ExtensionFlow>> {
    let Some((saved, run)) = load(c, scope, id)? else {
        return Ok(None);
    };
    if saved != commitment {
        return Err(missing());
    }
    if run.state != "ready" || run.completed as usize >= run.steps.len() {
        return Err(stale());
    }
    Ok(Some(run))
}

pub(crate) async fn review(
    handle: String,
    scope: StudioToolScope,
    id: String,
    steps: Vec<FlowBinding>,
    skill_digest: Option<String>,
    skill_revision: Option<String>,
    material: String,
) -> Result<Vec<ExtensionReview>> {
    if id.len() != 32
        || !id
            .bytes()
            .all(|v| v.is_ascii_digit() || (b'a'..=b'f').contains(&v))
        || !(1..=4).contains(&steps.len())
        || material.trim().is_empty()
        || material.len() > 16000
        || material.contains('\0')
        || skill_digest.is_some() != skill_revision.is_some()
    {
        return Err(malformed());
    }
    if super::super::gateway::requires_local(&material) {
        return Err(failure("TEXT_LOCAL_ONLY"));
    }
    let source = hash(&(
        "flow-input",
        &scope.project_id,
        &scope.session_id,
        &material,
    ))?;
    let commitment = hash(&("flow-plan", &steps, &skill_digest, &skill_revision, &source))?;
    let key1 = commitment.clone();
    let origin = scope.clone();
    let (run, authority, items, new) = local(&handle, move |h| {
        let c = db(h)?;
        let authority = ToolAuthority::capture(h, &c, Some(origin.clone()))?;
        let prior = existing(&c, &origin, &id, &key1)?;
        let new = prior.is_none();
        let run = prior.unwrap_or(ExtensionFlow {
            id,
            steps,
            skill_digest,
            skill_revision,
            state: "ready".into(),
            completed: 0,
            calls: vec![],
            adjustments: vec![],
            summary_engine: None,
            created_unix: runs::now()?.to_string(),
        });
        let items = bindings(h, &c, &run)?;
        Ok((run, authority, items, new))
    })
    .await?;
    let mut queue = std::collections::VecDeque::new();
    let issued = Instant::now();
    let expires_unix = (runs::now()? + TTL as i64).to_string();
    for (ordinal, (plugin, entry, session)) in
        items.into_iter().enumerate().skip(run.completed as usize)
    {
        let binding = &run.steps[ordinal];
        let data = json!({(binding.field.clone()): &material});
        let (arguments, body, media) = entry.input(data.to_string(), vec![]).await?;
        let step = Step {
            run: run.id.clone(),
            generation: run.adjustments.len(),
            ordinal,
            summary_engine: None,
            commitment: commitment.clone(),
        };
        let id = key();
        let digest = hash(&(
            "flow-step",
            &step,
            &scope,
            session.as_ref().map(|s| &s.id),
            &binding,
            &id,
            &expires_unix,
            &body,
        ))?;
        let view = ExtensionReview {
            plugin,
            id,
            digest,
            arguments,
            expires_unix: expires_unix.clone(),
            media,
        };
        queue.push_back(Pending {
            step: Some(step),
            authority: authority.clone(),
            session,
            issued,
            view,
            body,
        });
    }
    local(&handle,move|h|{
        if h.extensions.flight.as_ref().is_some_and(|f|f.stop.receiver_count()!=0) {
            return Err(failure("MCP_BUSY"));
        }
        let mut c=db(h)?;
        let tx=c.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate).map_err(storage)?;
        authority.check(h,&tx)?;
        let current=existing(&tx,&scope,&run.id,&commitment)?;
        if current.is_none()!=new || current.is_some_and(|r|r!=run){return Err(stale());}
        let fresh=bindings(h,&tx,&run)?;
        for (pending,(_,_,access)) in queue.iter().zip(fresh.iter().skip(run.completed as usize)) {
            valid(pending)?;
            if pending.session.as_ref().map(|s|&s.id)!=access.as_ref().map(|s|&s.id){return Err(changed());}
        }
        if new {
            let (open,duplicate):(i64,bool)=tx.query_row(
                "SELECT count(*),coalesce(max(source=?1),0)
                 FROM studio_extension_flows_v1 WHERE project=?2 AND session IS ?3 AND state IN ('unknown','ready')",
                params![source,scope.project_id,scope.session_id],|r|Ok((r.get(0)?,r.get(1)?))).map_err(storage)?;
            if open>=64 || duplicate {return Err(failure("MCP_FLOW_EXISTS"));}
            let n=tx.execute(
                "INSERT OR IGNORE INTO studio_extension_flows_v1(id,project,session,source,commitment,created,state,record)
                 VALUES (?,?,?,?,?,?,'ready',?)",
                params![run.id,scope.project_id,scope.session_id,source,commitment,runs::now()?,serde_json::to_string(&run).map_err(storage)?]).map_err(storage)?;
            if n!=1{return Err(stale());}
        }
        tx.commit().map_err(storage)?;
        h.extensions.pending=None;
        h.extensions.output=None;
        h.extensions.batch=queue;
        Ok(h.extensions.batch.iter().map(|p|p.view.clone()).collect())
    }).await
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn summarize(
    handle: String,
    scope: StudioToolScope,
    id: String,
    output: String,
    digest: String,
    revision: String,
    request: String,
    model: String,
    codex: bool,
    supplied: Option<String>,
) -> Result<String> {
    let source = scope.clone();
    let args = (output, digest, revision);
    let receipt = request.clone();
    let (prompt, step, proof, renewed) = local(&handle, move |h| {
        let mut c = db(h)?;
        let (commitment, run) = load(&c, &source, &id)?.ok_or_else(stale)?;
        if run.state != "ready"
            || run.completed as usize != run.steps.len()
            || run.skill_digest.as_ref() != Some(&args.1)
            || run.skill_revision.as_ref() != Some(&args.2)
            || run.calls.last() != Some(&args.0)
        {
            return Err(stale());
        }
        let (prompt, renewed) = if let Some(text) = supplied {
            let grant = ToolAuthority::capture(h, &c, Some(source.clone()))?;
            let prompt = restored_prompt(h, &c, &run, &args.0, &text)?;
            (prompt, Some(grant))
        } else {
            (skill(h, &args.0, &args.1, &args.2, Some(&source))?, None)
        };
        let engine = if codex { Engine::Codex } else { Engine::Orange };
        let profile = engine.text_profile();
        engine
            .verify_text_profile(&profile)
            .map_err(|_| failure("CODEX_UNAVAILABLE"))?;
        let step = Step {
            run: id,
            summary_engine: Some(profile),
            generation: run.adjustments.len(),
            ordinal: run.steps.len(),
            commitment,
        };
        let tx = c
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        studio::tools::verify_scope(h, &tx, &source)?;
        if let Some(grant) = &renewed {
            grant.check(h, &tx)?;
        }
        reserve(h, &tx, &step, Some(&source), &receipt)?;
        tx.commit().map_err(storage)?;
        Ok((prompt, step, args, renewed))
    })
    .await?;
    let answer = if codex {
        chat::codex(
            handle.clone(),
            request.clone(),
            model,
            super::super::gateway::CHAT.into(),
            256,
            prompt,
        )
        .await?
        .text
    } else {
        chat::answer(handle.clone(), request.clone(), model, vec![], prompt).await?
    };
    local(&handle, move |h| {
        if renewed.is_none() {
            skill(h, &proof.0, &proof.1, &proof.2, Some(&scope))?;
        }
        let mut c = db(h)?;
        let tx = c
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        studio::tools::verify_scope(h, &tx, &scope)?;
        if let Some(grant) = renewed {
            grant.check(h, &tx)?;
        }
        finish(h, &tx, &step, Some(&scope), &request, "completed", None)?;
        tx.commit().map_err(storage)?;
        Ok(answer)
    })
    .await
}
