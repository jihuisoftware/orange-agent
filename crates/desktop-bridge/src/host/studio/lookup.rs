//! One explicit device request can authorize one read-only symbol lookup.
//! Neither a chat reply nor a project file can mint an invocation. No model
//! output becomes a path, executable, patch, second request or approval.
use super::*;
use crate::api::owned_node::OwnedReview;
use crate::host::project_schema::{digest, safe_text};
use serde::Deserialize;

#[derive(Deserialize, Debug)]
#[serde(deny_unknown_fields)]
struct Decision {
    plan: String,
    tool: Tool,
    symbol: String,
}

#[derive(Deserialize, Debug, Clone, Copy)]
#[serde(rename_all = "snake_case")]
enum Tool {
    RustSymbol,
    DartSymbol,
    RustImports,
    DartImports,
}
impl Tool {
    fn name(self) -> &'static str {
        match self {
            Self::RustSymbol => "rust_symbol",
            Self::DartSymbol => "dart_symbol",
            Self::RustImports => "rust_imports",
            Self::DartImports => "dart_imports",
        }
    }
    fn language(self) -> &'static str {
        match self {
            Self::RustSymbol | Self::RustImports => "rust",
            Self::DartSymbol | Self::DartImports => "dart",
        }
    }
}

pub(super) fn prompt(question: &str, roots: &StudioLookupScope) -> Result<String> {
    if question.trim().is_empty()
        || question.len() > 800
        || !safe_text(question)
        || !source::search_path(&roots.rust)
        || !source::search_path(&roots.dart)
    {
        return Err(invalid());
    }
    Ok(format!(
        r#"Choose exactly one read-only code navigation tool for the user request below.
Return only one JSON object with keys "plan" (one short sentence in Chinese), "tool" (one of rust_symbol, dart_symbol, rust_imports, dart_imports), "symbol" (a single English code identifier; snake_case for Rust, lowerCamelCase for Dart).
Use *_symbol to locate references or *_imports to inspect dependencies of matching files. Prefer identifiers from the request. If none is given, pick a likely short keyword. No file paths, code blocks or extra fields.
User request:
{question}"#
    ))
}

fn binding(roots: &StudioLookupScope) -> Result<String> {
    let s = &roots.workspace;
    Ok(digest(
        serde_json::to_vec(&(
            "studio-lookup-v1",
            &roots.project,
            &s.workspace_id,
            &s.permission_version,
            &s.session_token,
            &roots.rust,
            &roots.dart,
        ))
        .map_err(storage)?,
    ))
}
fn authorize(
    host: &Host,
    db: &Connection,
    room: &StudioSession,
    roots: &StudioLookupScope,
) -> Result<()> {
    if room.head.archived || room.head.unconfirmed || room.head.project_id != roots.project {
        return Err(changed());
    }
    let s = &roots.workspace;
    let grant = selected_workspace_grant(
        host,
        &s.workspace_id,
        &s.permission_version,
        &s.session_token,
    )?;
    let linked:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM studio_projects_v1 WHERE id=? AND workspace=? AND version=?)",
        params![roots.project,s.workspace_id,s.permission_version],|r|r.get(0)).map_err(storage)?;
    if !linked || grant.is_revoked() {
        return Err(changed());
    }
    Ok(())
}
pub(super) fn reserve(
    host: &Host,
    c: &Connection,
    room: &StudioSession,
    review: &OwnedReview,
    roots: &StudioLookupScope,
) -> Result<()> {
    authorize(host, c, room, roots)?;
    c.execute(
        "INSERT INTO studio_lookups_v1(session,task,approval,binding,ordinal,expires,claimed)
      VALUES(?,?,?,?,?,?,0) ON CONFLICT(session) DO UPDATE SET task=excluded.task,
      approval=excluded.approval,binding=excluded.binding,ordinal=excluded.ordinal,
      expires=excluded.expires,claimed=0",
        params![
            room.head.id,
            review.review_id,
            review.digest,
            binding(roots)?,
            room.head.turn_count + 1,
            runs::now()? + 600
        ],
    )
    .map_err(storage)?;
    Ok(())
}

fn parse(answer: &str) -> Result<Decision> {
    let bad = || failure("STUDIO_TOOL_INVALID");
    let text = answer.trim();
    if text.len() > 2048 {
        return Err(bad());
    }
    let decision: Decision = serde_json::from_str(text).map_err(|_| bad())?;
    if decision.plan.trim().is_empty()
        || decision.plan.len() > 512
        || !safe_text(&decision.plan)
        || !index::identifier(&decision.symbol)
    {
        return Err(bad());
    }
    Ok(decision)
}

fn claim(
    db: &Connection,
    session: &str,
    task: &str,
    binding: &str,
    n: u32,
    now: i64,
) -> Result<()> {
    ensure(db.execute("UPDATE studio_lookups_v1 SET claimed=1 WHERE session=? AND task=? AND binding=? AND ordinal=? AND expires>=? AND claimed=0 AND EXISTS(
        SELECT 1 FROM owned_tasks t JOIN owned_peers p ON t.peer=p.peer
        WHERE t.id=studio_lookups_v1.task AND t.approval=studio_lookups_v1.approval
        AND t.phase='completed' AND p.state='ready')",params![session,task,binding,n,now]).map_err(storage)?)
}

pub(crate) async fn run(
    handle: String,
    id: String,
    revision: String,
    task: String,
    roots: StudioLookupScope,
) -> Result<StudioLookupResult> {
    let bound = binding(&roots)?;
    let (sid, rev, r) = (id.clone(), revision.clone(), roots.clone());
    let (decision, question) = local(handle.clone(), move |h, c| {
        let room = load(h, c, &sid)?;
        authorize(h, c, &room, &r)?;
        if room.head.revision != rev {
            return Err(changed());
        }
        let turn = room.turns.last().ok_or_else(changed)?;
        let decision = parse(&turn.answer)?;
        claim(c, &sid, &task, &bound, room.head.turn_count, runs::now()?)?;
        Ok((decision, turn.question.clone()))
    })
    .await?;
    let lang = decision.tool.language();
    let directory = if lang == "rust" {
        roots.rust.clone()
    } else {
        roots.dart.clone()
    };
    let (mut index, kind) = index::search(
        handle.clone(),
        roots.project.clone(),
        roots.workspace.clone(),
        directory,
        lang.into(),
        decision.symbol.clone(),
        Some(question),
    )
    .await?;
    local(handle, move |h, c| {
        let room = load(h, c, &id)?;
        authorize(h, c, &room, &roots)?;
        if room.head.revision != revision {
            return Err(changed());
        }
        Ok(())
    })
    .await?;
    let imports = matches!(decision.tool, Tool::RustImports | Tool::DartImports);
    let no_imports = imports && index.imports.is_empty();
    if kind == index::MatchKind::Exact && imports && !no_imports {
        index.matches.hits = std::mem::take(&mut index.imports);
        index.matches.incomplete |= index.imports_truncated;
    } else {
        index.imports.clear();
        index.imports_truncated = false;
    }
    Ok(StudioLookupResult {
        plan: decision.plan,
        tool: match kind {
            index::MatchKind::Related => format!("{lang}_candidates"),
            index::MatchKind::Literal => format!("{lang}_literal"),
            index::MatchKind::Exact if no_imports => format!("{lang}_symbol"),
            index::MatchKind::Exact => decision.tool.name().into(),
        },
        symbol: decision.symbol,
        index,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn decisions_are_data_not_commands() {
        let good = r#"{"plan":"查找设备函数","tool":"rust_symbol","symbol":"device_list"}"#;
        assert_eq!(parse(good).unwrap().symbol, "device_list");
        for text in [
            good.replace("rust_symbol", "shell"),
            good.replace("device_list", "../file"),
            good.replace("device_list", "do()"),
            good.replace("device_list", ""),
            good.replace('{', "{\"path\":\".git\","),
            good.replace('{', "{\"tool\":\"rust_symbol\","),
            format!("prefix {good}"),
            format!("{good}{good}"),
        ] {
            assert!(parse(&text).is_err());
        }
    }
    #[test]
    fn claims_are_bound_expire_and_cannot_replay() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch("CREATE TABLE studio_lookups_v1(session,task,approval,binding,ordinal,expires,claimed);
        CREATE TABLE owned_peers(peer,state);CREATE TABLE owned_tasks(id,peer,approval,phase);
        INSERT INTO studio_lookups_v1 VALUES('s','t','a','b',3,100,0);
        INSERT INTO owned_peers VALUES('p','revoked'); INSERT INTO owned_tasks VALUES('t','p','a','unconfirmed');").unwrap();
        let issue = || claim(&db, "s", "t", "b", 3, 99);
        assert!(issue().is_err());
        db.execute_batch("UPDATE owned_tasks SET phase='completed'")
            .unwrap();
        assert!(issue().is_err());
        db.execute_batch("UPDATE owned_peers SET state='ready'")
            .unwrap();
        assert!(claim(&db, "s", "t", "other", 3, 99).is_err());
        assert!(claim(&db, "s", "t", "b", 2, 99).is_err());
        assert!(claim(&db, "s", "t", "b", 3, 101).is_err());
        issue().unwrap();
        assert!(issue().is_err());
    }
}
