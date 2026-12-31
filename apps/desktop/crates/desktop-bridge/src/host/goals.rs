//! Durable text goals. Persist the intent before asking the local model.
//! Reopening is read-only. A pending call is never interpreted as retry permission.
use super::{BridgeError, Host, chat, failure, runs, studio};
use crate::api::goals::{GoalCheckpoint as Goal, GoalSummary};
use rusqlite::{Connection, OptionalExtension, params};
use std::path::Path;
use uuid::Uuid;
mod context;
pub(crate) mod delivery;
pub(crate) mod execution;
pub(crate) mod guide;
pub(crate) mod origin;
pub(crate) mod planning;

type Result<T> = std::result::Result<T, BridgeError>;
const LIMIT: i64 = 32;

fn storage<T>(_: T) -> BridgeError {
    failure("GOAL_STORAGE")
}
fn conflict() -> BridgeError {
    failure("GOAL_CHANGED")
}
fn invalid() -> BridgeError {
    failure("GOAL_INVALID")
}
fn key() -> String {
    Uuid::new_v4().to_string()
}
fn valid_text(s: &str, max: usize) -> bool {
    s.len() <= max && !s.trim().is_empty() && !s.contains('\0')
}
fn output_bytes(g: &Goal) -> usize {
    if g.model_id
        .as_deref()
        .is_some_and(super::gateway::external_model)
    {
        super::gateway::limits::GOAL_BYTES
    } else {
        16384
    }
}
fn validate(g: &Goal) -> Result<()> {
    if !delivery::valid(g)
        || !guide::valid(g)
        || !planning::valid(g)
        || !execution::valid(g)
        || Uuid::parse_str(&g.id).is_err()
        || Uuid::parse_str(&g.revision).is_err()
        || !valid_text(&g.objective, 600)
        || g.criterion.len() > 120
        || g.criterion.contains('\0')
        || g.proposal.len() > output_bytes(g)
        || g.proposal.contains('\0')
        || g.steps.len() > 12
        || g.steps
            .iter()
            .enumerate()
            .any(|(i, s)| !valid_text(s, 420) || s != s.trim() || g.steps[..i].contains(s))
        || g.outputs.len() > g.steps.len()
        || g.outputs.iter().any(|s| !valid_text(s, output_bytes(g)))
        || g.model_id.as_ref().is_some_and(|m| {
            !super::gateway::external_model(m)
                && !m
                    .strip_prefix("local-")
                    .is_some_and(orange_protocol::valid_digest)
        })
        || ((!g.outputs.is_empty() || (g.pending.is_some() && !planning::waiting(g)))
            && g.model_id.is_none()
            && g.guide.as_ref().and_then(|v| v.peer.as_ref()).is_none())
        || g.pending.as_ref().is_some_and(|id| {
            Uuid::parse_str(id).is_err()
                || (!g.steps.is_empty() && g.outputs.len() == g.steps.len())
        })
        || (g.accepted
            && (g.steps.is_empty()
                || g.outputs.len() != g.steps.len()
                || !g.outputs.last().is_some_and(|s| s.contains(&g.criterion))))
    {
        return Err(invalid());
    }
    Ok(())
}

pub(super) fn db(root: &Path) -> Result<Connection> {
    let conn = studio::db(root)?;
    conn.execute_batch(
        "PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL;
      CREATE TABLE IF NOT EXISTS local_text_goals_v1(
        id TEXT PRIMARY KEY, revision TEXT NOT NULL, updated INTEGER NOT NULL,
        body TEXT NOT NULL CHECK(length(CAST(body AS BLOB)) <= 655360)
      );",
    )
    .map_err(storage)?;
    origin::install(&conn)?;
    Ok(conn)
}

async fn local<T: Send + 'static>(
    handle: String,
    operation: impl FnOnce(&Host, &mut Connection) -> Result<T> + Send + 'static,
) -> Result<T> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let mut connection = db(&host.root)?;
        operation(host, &mut connection)
    })
    .await
}
fn decode(id: &str, rev: &str, body: &str) -> Result<Goal> {
    let goal: Goal = serde_json::from_str(body).map_err(storage)?;
    if goal.id != id || goal.revision != rev {
        return Err(conflict());
    }
    validate(&goal)?;
    Ok(goal)
}
pub(super) fn read(conn: &Connection, id: &str) -> Result<Goal> {
    let (rev, body): (String, String) = conn
        .query_row(
            "SELECT revision,body FROM local_text_goals_v1 WHERE id=?1",
            [id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(conflict)?;
    execution::hydrate(conn, decode(id, &rev, &body)?)
}
fn insert(conn: &mut Connection, objective: String, criterion: String) -> Result<Goal> {
    insert_with_origin(conn, objective, criterion, None)
}
fn insert_with_origin(
    conn: &Connection,
    objective: String,
    criterion: String,
    origin: Option<crate::api::goals::GoalOrigin>,
) -> Result<Goal> {
    let g = Goal {
        guide: None,
        execution: None,
        delivery: None,
        origin,
        id: key(),
        revision: key(),
        objective,
        criterion,
        proposal: String::new(),
        steps: vec![],
        outputs: vec![],
        model_id: None,
        pending: None,
        planning: None,
        accepted: false,
    };
    validate(&g)?;
    let body = serde_json::to_string(&g).map_err(storage)?;
    let n = conn
        .execute(
            "INSERT INTO local_text_goals_v1(id,revision,updated,body)
      SELECT ?1,?2,?3,?4 WHERE (SELECT count(*) FROM local_text_goals_v1) < ?5",
            params![g.id, g.revision, runs::now()?, body, LIMIT],
        )
        .map_err(storage)?;
    if n != 1 {
        return Err(failure("GOAL_LIMIT"));
    }
    Ok(g)
}
fn change(
    conn: &mut Connection,
    id: &str,
    revision: &str,
    edit: impl FnOnce(&mut Goal) -> Result<()>,
) -> Result<Goal> {
    let tx = conn.transaction().map_err(storage)?;
    let goal = change_in(&tx, id, revision, edit)?;
    tx.commit().map_err(storage)?;
    Ok(goal)
}
fn change_in(
    tx: &rusqlite::Transaction<'_>,
    id: &str,
    revision: &str,
    edit: impl FnOnce(&mut Goal) -> Result<()>,
) -> Result<Goal> {
    let mut goal = read(tx, id)?;
    if goal.revision != revision || goal.accepted {
        return Err(conflict());
    }
    edit(&mut goal)?;
    goal.revision = key();
    validate(&goal)?;
    let body = serde_json::to_string(&goal).map_err(storage)?;
    let n=tx.execute("UPDATE local_text_goals_v1 SET revision=?1,updated=?2,body=?3 WHERE id=?4 AND revision=?5",
        params![goal.revision,runs::now()?,body,id,revision]).map_err(storage)?;
    if n != 1 {
        return Err(conflict());
    }
    Ok(goal)
}
fn remove(conn: &Connection, id: &str, revision: &str) -> Result<()> {
    if conn
        .execute(
            "DELETE FROM local_text_goals_v1 WHERE id=?1 AND revision=?2",
            params![id, revision],
        )
        .map_err(storage)?
        != 1
    {
        return Err(conflict());
    }
    Ok(())
}

pub(crate) async fn create(handle: String, objective: String, criterion: String) -> Result<Goal> {
    local(handle, move |_, conn| insert(conn, objective, criterion)).await
}
pub(crate) async fn load(handle: String, id: String) -> Result<Goal> {
    origin::scoped(handle, id, |conn, id| read(conn, id)).await
}
/// Resolve a workbench selection only at the revision the user saw. Never
/// return a replacement record when a previous summary has gone stale.
pub(crate) async fn load_revision(handle: String, id: String, revision: String) -> Result<Goal> {
    origin::scoped(handle, id, move |conn, id| {
        let goal = read(conn, id)?;
        if goal.revision != revision {
            return Err(conflict());
        }
        Ok(goal)
    })
    .await
}
pub(crate) async fn list(handle: String) -> Result<Vec<GoalSummary>> {
    local(handle,|host,conn|{
        let mut stmt=conn.prepare("SELECT id,revision,updated,body FROM local_text_goals_v1 ORDER BY updated DESC,rowid DESC").map_err(storage)?;
        let mut rows=stmt.query([]).map_err(storage)?;
        let mut out=Vec::new();
        while let Some(row)=rows.next().map_err(storage)? {
            let id:String=row.get(0).map_err(storage)?;
            let rev:String=row.get(1).map_err(storage)?;
            let time:i64=row.get(2).map_err(storage)?;
            let body:String=row.get(3).map_err(storage)?;
            let g=execution::hydrate(conn,decode(&id,&rev,&body)?)?;
            if origin::authorize(host,conn,&g).is_ok(){out.push(origin::summary(g,time));}
        }
        Ok(out)
    }).await
}
pub(crate) async fn edit(
    handle: String,
    id: String,
    revision: String,
    proposal: String,
    steps: Option<Vec<String>>,
) -> Result<Goal> {
    origin::scoped(handle, id, move |conn, id| {
        change(conn, id, &revision, |g| {
            if !g.steps.is_empty() || g.pending.is_some() || planning::waiting(g) {
                return Err(conflict());
            }
            if let Some(items) = steps {
                if items.is_empty() {
                    return Err(invalid());
                }
                g.steps = items;
            }
            if let Some(link) = &g.execution {
                // Only a verified refusal before admission allows a fresh plan.
                if link.state != "not_admitted" || !g.steps.is_empty() {
                    return Err(conflict());
                }
                g.execution = None;
            }
            g.proposal = proposal;
            Ok(())
        })
    })
    .await
}

fn begin(g: &mut Goal, request: &str, model: String, retry: bool) -> Result<()> {
    if g.planning
        .as_ref()
        .is_some_and(|p| g.steps.is_empty() || p.task == request)
    {
        return Err(conflict());
    }
    if g.model_id.as_ref().is_some_and(|m| m != &model) {
        return Err(failure("CHAT_MODEL_CHANGED"));
    }
    // Once recorded, only a receipt for that request can advance this goal.
    // Even an explicit retry flag must not replace an unresolved reservation.
    if retry
        || g.guide.is_some()
        || g.execution.is_some()
        || g.pending.is_some()
        || (!g.steps.is_empty() && g.outputs.len() == g.steps.len())
        || (g.steps.is_empty() && !g.proposal.is_empty())
    {
        return Err(conflict());
    }
    g.model_id = Some(model);
    g.pending = Some(request.into());
    Ok(())
}
// Read the original revision inside the same transaction that records a
// device submission. Never borrow a checkpoint's local outputs or approval.
pub(super) fn device_draft(
    conn: &Connection,
    id: &str,
    revision: &str,
    limit: usize,
) -> Result<Vec<crate::api::owned_node::OwnedRunStep>> {
    let mut g = read(conn, id)?;
    if g.revision != revision
        || g.execution.is_some()
        || g.accepted
        || g.pending.is_some()
        || !g.steps.is_empty()
        || !g.outputs.is_empty()
    {
        return Err(conflict());
    }
    if g.delivery.as_ref().is_some_and(|d| d.rules.repair_once) {
        return Err(failure("GOAL_LOCAL_CORRECTION"));
    }
    // Same line grammar as TextGoal.parse, including optional list markers.
    for line in g.proposal.split('\n').map(str::trim) {
        let numbered = line.trim_start_matches(|c: char| c.is_ascii_digit());
        let value = line
            .strip_prefix(['-', '*', '•'])
            .or_else(|| {
                (numbered != line)
                    .then(|| numbered.strip_prefix(['.', '、', ')']))
                    .flatten()
            })
            .unwrap_or(line)
            .trim();
        if !value.is_empty() {
            g.steps.push(value.to_owned());
        }
    }
    if g.steps.is_empty()
        || g.steps.len() > limit
        || g.criterion.trim() != g.criterion
        || g.criterion.chars().any(char::is_control)
    {
        return Err(invalid());
    }
    validate(&g)?;
    g.steps
        .iter()
        .enumerate()
        .map(|(i, step)| {
            let text = step_prompt(&g, i, step, "")?;
            if text.len() > 1800 {
                return Err(invalid());
            }
            Ok(crate::api::owned_node::OwnedRunStep {
                text,
                previous: i > 0,
                required_text: if i + 1 == g.steps.len() {
                    g.criterion.clone()
                } else {
                    String::new()
                },
                delay_seconds: 0,
                max_tokens: 128,
            })
        })
        .collect()
}

fn prompt(g: &Goal) -> Result<String> {
    if g.steps.is_empty() {
        return Ok(format!(
            "Plan this writing task in the language of the task. Use only as many steps as the task needs (1 to 12), one concise numbered instruction per line. Each step uses the previous output. No tools, files or web. Last step produces the complete final text.\nTask: {}",
            g.objective
        ));
    }
    let i = g.outputs.len();
    let step = g.steps.get(i).ok_or_else(conflict)?;
    let base = step_prompt(g, i, step, "")?;
    let (previous, _) = context::assemble(g, step, context::MAX.saturating_sub(base.len()), "")?;
    step_prompt(g, i, step, &previous)
}

fn step_prompt(g: &Goal, i: usize, step: &str, previous: &str) -> Result<String> {
    let mut check = if i + 1 == g.steps.len() && !g.criterion.is_empty() {
        format!("\nInclude the exact text: {}", g.criterion)
    } else {
        String::new()
    };
    if i + 1 == g.steps.len() {
        check.push_str(&delivery::instruction(g)?);
    }
    let p = format!(
        "Perform one text-only writing step. Answer in the language of the task. Return only the requested text. No tools.\nTask: {}{previous}\nStep {} of {}: {step}{check}",
        g.objective,
        i + 1,
        g.steps.len()
    );
    if p.len() > 3000 {
        return Err(failure("CHAT_LIMIT"));
    }
    Ok(p)
}
fn finish(g: &mut Goal, request: &str, output: String) -> Result<()> {
    if g.pending.as_deref() != Some(request) {
        return Err(conflict());
    }
    let text = output.trim().to_string();
    if !valid_text(&text, output_bytes(g)) {
        return Err(invalid());
    }
    if g.steps.is_empty() {
        g.proposal = text;
    } else {
        delivery::finish(g, text);
    }
    g.pending = None;
    Ok(())
}

use super::gateway::ExternalWork;
use crate::api::gateway::{LoopbackReview, TextReceipt};
fn checked_external(g: &Goal) -> Result<String> {
    if g.planning.is_some() || g.guide.is_some() || g.execution.is_some() || g.accepted {
        return Err(conflict());
    }
    for s in [&g.objective, &g.criterion, &g.proposal]
        .into_iter()
        .chain(&g.steps)
        .chain(&g.outputs)
    {
        super::gateway::allow_outbound(s)?;
    }
    prompt(g)
}
pub(super) async fn external_prompt(handle: String, w: ExternalWork) -> Result<String> {
    origin::scoped(handle, w.record, move |c, id| {
        let mut g = read(c, id)?;
        if g.revision != w.revision {
            return Err(conflict());
        }
        let text = checked_external(&g)?;
        begin(&mut g, &key(), w.model, false)?;
        Ok(text)
    })
    .await
}
pub(super) async fn reserve_external(
    handle: String,
    w: ExternalWork,
    v: LoopbackReview,
) -> Result<String> {
    origin::scoped(handle, w.record, move |c, id| {
        super::resources::before_dispatch(c)?;
        Ok(change(c, id, &w.revision, |g| {
            if checked_external(g)? != v.question {
                return Err(conflict());
            }
            begin(g, &v.request_id, w.model, false)
        })?
        .revision)
    })
    .await
}
pub(super) async fn finish_external(
    handle: String,
    w: ExternalWork,
    rev: String,
    r: TextReceipt,
) -> Result<()> {
    origin::scoped(handle, w.record, move |c, id| {
        change(c, id, &rev, |g| finish(g, &r.request_id, r.text))?;
        Ok(())
    })
    .await
}
pub(crate) async fn run(
    handle: String,
    id: String,
    revision: String,
    request_id: String,
    model_id: String,
    retry: bool,
) -> Result<Goal> {
    let request = request_id.clone();
    let model = model_id.clone();
    let goal = origin::scoped(handle.clone(), id, move |conn, id| {
        super::resources::before_dispatch(conn)?;
        change(conn, id, &revision, |g| {
            prompt(g)?;
            begin(g, &request, model, retry)
        })
    })
    .await?;
    let output = chat::answer(
        handle.clone(),
        request_id.clone(),
        model_id,
        vec![],
        prompt(&goal)?,
    )
    .await?;
    origin::scoped(handle, goal.id, move |conn, id| {
        change(conn, id, &goal.revision, |g| finish(g, &request_id, output))
    })
    .await
}
pub(crate) async fn accept(handle: String, id: String, revision: String) -> Result<Goal> {
    origin::scoped(handle, id, move |conn, id| {
        change(conn, id, &revision, |g| {
            g.accepted = true;
            Ok(())
        })
    })
    .await
}
pub(crate) async fn delete(handle: String, id: String, revision: String) -> Result<()> {
    origin::scoped(handle, id, move |conn, id| remove(conn, id, &revision)).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn model() -> String {
        format!("local-{}", "1".repeat(64))
    }
    fn started(db: &mut Connection) -> Goal {
        let goal = insert(db, "write a note".into(), "OK".into()).expect("draft");
        let plan = change(db, &goal.id, &goal.revision, |g| {
            g.steps = vec!["draft".into(), "review".into()];
            Ok(())
        })
        .expect("plan");
        let first = key();
        let pending = change(db, &plan.id, &plan.revision, |g| {
            begin(g, &first, model(), false)
        })
        .expect("first intent");
        let saved = change(db, &pending.id, &pending.revision, |g| {
            finish(g, &first, "first output".into())
        })
        .expect("first output");
        change(db, &saved.id, &saved.revision, |g| {
            begin(g, &key(), model(), false)
        })
        .expect("second intent")
    }
    #[test]
    fn process_loss_retains_completed_prefix_but_never_authorizes_replay() {
        const ENV: &str = "ORANGE_GOAL_CHILD_DIRECTORY";
        if let Some(folder) = std::env::var_os(ENV) {
            let mut conn = db(Path::new(&folder)).expect("database");
            started(&mut conn);
            // Exit without unwinding the connection, between dispatch intent and output.
            std::process::exit(43);
        }
        let root = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("canonical temporary path"),
        )
        .expect("test directory");
        let status=std::process::Command::new(std::env::current_exe().expect("test executable"))
            .arg("--exact").arg("host::goals::tests::process_loss_retains_completed_prefix_but_never_authorizes_replay")
            .env(ENV,root.path()).status().expect("child");
        assert_eq!(status.code(), Some(43));
        let mut conn = db(root.path()).expect("reopen");
        let id: String = conn
            .query_row("SELECT id FROM local_text_goals_v1", [], |r| r.get(0))
            .expect("one goal");
        let prior = read(&conn, &id).expect("read");
        assert_eq!(prior.outputs, ["first output"]);
        assert!(prior.pending.is_some());
        assert!(prompt(&prior).expect("prompt").contains("Step 2 of 2"));
        assert!(
            change(&mut conn, &id, &prior.revision, |g| begin(
                g,
                &key(),
                model(),
                false
            ))
            .is_err()
        );
        let req = prior.pending.clone().expect("original reservation");
        let other = key();
        for attempt in [&req, &other] {
            assert!(
                change(&mut conn, &id, &prior.revision, |g| {
                    begin(g, attempt, model(), true)
                })
                .is_err()
            );
        }
        assert!(
            change(&mut conn, &id, &prior.revision, |g| {
                finish(g, &other, "wrong receipt".into())
            })
            .is_err()
        );
        let unchanged = read(&conn, &id).expect("still reserved");
        assert_eq!(unchanged.revision, prior.revision);
        assert_eq!(unchanged.pending, prior.pending);
        assert_eq!(unchanged.outputs, prior.outputs);
        let complete = change(&mut conn, &id, &prior.revision, |g| {
            finish(g, &req, "OK".into())
        })
        .expect("late receipt for the original request");
        for rev in [&prior.revision, &complete.revision] {
            assert!(change(&mut conn, &id, rev, |g| finish(g, &req, "duplicate".into())).is_err());
        }
        assert_eq!(complete.outputs, ["first output", "OK"]);
        assert!(
            change(&mut conn, &id, &complete.revision, |g| begin(
                g,
                &key(),
                model(),
                false
            ))
            .is_err()
        );
        assert!(remove(&conn, &id, &prior.revision).is_err());
        remove(&conn, &id, &complete.revision).expect("delete");
        drop(conn);
        let mut conn = db(root.path()).expect("reopen after delete");
        assert!(read(&conn, &id).is_err());
        assert!(
            change(&mut conn, &id, &complete.revision, |g| finish(
                g,
                &req,
                "ghost".into()
            ))
            .is_err()
        );
    }

    #[test]
    fn validation_blocks_invalid_approval_model_swap_and_cross_profile_reads() {
        let a = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("canonical temporary path"),
        )
        .expect("profile");
        let b = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("canonical temporary path"),
        )
        .expect("profile");
        let mut conn = db(a.path()).expect("db");
        let pending = started(&mut conn);
        assert!(read(&db(b.path()).expect("other"), &pending.id).is_err());
        let mut other = pending.clone();
        assert!(
            begin(
                &mut other,
                &key(),
                format!("local-{}", "2".repeat(64)),
                true
            )
            .is_err()
        );
        let mut invalid = pending.clone();
        invalid.steps[1] = invalid.steps[0].clone();
        assert!(validate(&invalid).is_err());
        let done = change(&mut conn, &pending.id, &pending.revision, |g| {
            finish(
                g,
                pending.pending.as_deref().expect("request"),
                "not a match".into(),
            )
        })
        .expect("result");
        assert!(
            change(&mut conn, &done.id, &done.revision, |g| {
                g.accepted = true;
                Ok(())
            })
            .is_err()
        );
        assert!(!read(&conn, &done.id).expect("unchanged").accepted);
    }

    #[test]
    fn full_store_does_not_evict_prior_goals() {
        let a = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("canonical temporary path"),
        )
        .expect("profile");
        let mut conn = db(a.path()).expect("db");
        let oldest = insert(&mut conn, "first".into(), String::new()).expect("first");
        for _ in 1..LIMIT {
            insert(&mut conn, "next".into(), String::new()).expect("room");
        }
        assert_eq!(
            insert(&mut conn, "additional".into(), String::new())
                .expect_err("full")
                .code,
            "GOAL_LIMIT"
        );
        assert_eq!(
            read(&conn, &oldest.id).expect("retained").objective,
            "first"
        );
    }
}
