//! Durable personal schedules. Only the independent daemon can create offers.
//! The journal holds the finite calendar, target and file fingerprints, not
//! document bodies. A dispatched occurrence uses the normal single-turn job.
use super::*;
use orange_agent_host::digest::{Mode, Schedule, Window};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::time::{Duration, Instant};
mod inbox;

const MAX_PLANS: usize = 12;
const MAX_PERIODS: usize = 64;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Plan {
    schedule: Schedule,
    folder: String,
    hashes: Vec<String>,
    model: String,
    engine: String,
}

pub struct DigestOffer {
    id: String,
    plan: Plan,
    expires: Instant,
}

/// Only the owner of this specific journal may turn this claim into a job.
#[derive(Clone)]
pub struct DueDigest {
    id: String,
    revision: String,
    pub target: String,
}
pub struct DaemonDigest;

struct Row {
    id: String,
    revision: String,
    phase: String,
    issue: Option<String>,
    cursor: usize,
    last: Option<String>,
    plan: Plan,
}

fn install(c: &Connection) -> Result<()> {
    c.execute_batch("CREATE TABLE IF NOT EXISTS digest_plans_v1(
      id TEXT PRIMARY KEY, revision TEXT NOT NULL, body TEXT NOT NULL, approval TEXT NOT NULL UNIQUE,
      phase TEXT NOT NULL CHECK(phase IN ('active','paused','review','completed','revoked')),
      issue TEXT,cursor INTEGER NOT NULL CHECK(cursor BETWEEN 0 AND 30),last TEXT);
      CREATE TABLE IF NOT EXISTS digest_runs_v1(
      plan TEXT NOT NULL REFERENCES digest_plans_v1(id) ON DELETE CASCADE,
      slot INTEGER NOT NULL, due INTEGER NOT NULL, recorded INTEGER NOT NULL,source TEXT,
      job TEXT UNIQUE,skip TEXT, PRIMARY KEY(plan,slot),
      CHECK((job IS NULL)!=(skip IS NULL))) WITHOUT ROWID;").map_err(storage)
}
fn state(c: &Connection, id: &str) -> Result<Row> {
    let (revision, phase, issue, cursor, last, body, proof): (
        String,
        String,
        Option<String>,
        u32,
        Option<String>,
        String,
        String,
    ) = c
        .query_row(
            "SELECT revision,phase,issue,cursor,last,body,approval FROM digest_plans_v1 WHERE id=?",
            [id],
            |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                ))
            },
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(changed)?;
    let cursor = cursor as usize;
    let plan: Plan = serde_json::from_str(&body).map_err(storage)?;
    let len = if plan.schedule.mode == Mode::Series {
        plan.schedule.files.len()
    } else {
        1
    };
    if !plan.schedule.valid()
        || cursor > plan.schedule.times.len()
        || plan.hashes.len() != len
        || proof != hash(&["digest-plan-v1", &body])
        || plan.engine != Engine::Orange.text_profile()
    {
        return Err(failure("DIGEST_INVALID"));
    }
    Ok(Row {
        id: id.to_owned(),
        revision,
        phase,
        issue,
        cursor,
        last,
        plan,
    })
}
fn all(c: &Connection) -> Result<Vec<String>> {
    install(c)?;
    let mut stmt = c
        .prepare("SELECT id FROM digest_plans_v1 ORDER BY rowid DESC")
        .map_err(storage)?;
    stmt.query_map([], |r| r.get(0))
        .map_err(storage)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(storage)
}

fn transition(c: &Connection, row: &Row, phase: &str, issue: Option<&str>) -> Result<()> {
    ensure(
        c.execute(
            "UPDATE digest_plans_v1 SET phase=?,issue=?,revision=? WHERE id=? AND revision=?",
            params![phase, issue, key(), row.id, row.revision],
        )
        .map_err(storage)?,
    )
}
fn commit_plan(c: &Connection, offer: DigestOffer, now: i64) -> Result<String> {
    let s = &offer.plan.schedule;
    if !s.approvable(now) || offer.expires <= Instant::now() {
        return Err(failure("DIGEST_EXPIRED"));
    }
    let ids = all(c)?;
    let mut capacity = s.times.len();
    for id in &ids {
        capacity += state(c, id)?.plan.schedule.times.len();
    }
    if ids.len() >= MAX_PLANS || capacity > MAX_PERIODS {
        return Err(failure("DIGEST_LIMIT"));
    }
    let body = serde_json::to_string(&offer.plan).map_err(storage)?;
    let proof = hash(&["digest-plan-v1", &body]);
    if c.execute("INSERT OR IGNORE INTO digest_plans_v1(id,revision,body,approval,phase,cursor) VALUES(?,?,?,?,'active',0)",
        params![offer.id,key(),body,proof]).map_err(storage)?!=1{return Err(failure("DIGEST_DUPLICATE"));}
    Ok(offer.id)
}

/// The cursor and job advance in one transaction. No 'in progress' marker
/// is ever interpreted as permission to run an occurrence a second time.
fn record(
    c: &Connection,
    row: &Row,
    at: i64,
    job: Option<&str>,
    source: Option<&str>,
    skip: Option<&str>,
) -> Result<()> {
    let due = *row
        .plan
        .schedule
        .times
        .get(row.cursor)
        .ok_or_else(changed)?;
    ensure(
        c.execute(
            "INSERT INTO digest_runs_v1(plan,slot,due,recorded,source,job,skip)
        VALUES(?,?,?,?,?,?,?)",
            params![row.id, row.cursor as u32, due, at, source, job, skip],
        )
        .map_err(storage)?,
    )?;
    ensure(
        c.execute(
            "UPDATE digest_plans_v1 SET revision=?,cursor=cursor+1,last=coalesce(?,last),issue=NULL
        WHERE id=? AND revision=? AND phase='active' AND cursor=?",
            params![key(), source, row.id, row.revision, row.cursor as u32],
        )
        .map_err(storage)?,
    )
}

fn last_job(c: &Connection, id: &str) -> Result<Option<String>> {
    c.query_row("SELECT coalesce(j.phase,'removed') FROM digest_runs_v1 r LEFT JOIN studio_jobs_v1 j ON j.id=r.job
        WHERE r.plan=? AND r.job IS NOT NULL ORDER BY r.slot DESC LIMIT 1",[id],|r|r.get(0)).optional().map_err(storage)
}
fn advance_calendar(c: &Connection, id: &str, now: i64) -> Result<Option<DueDigest>> {
    let mut row = state(c, id)?;
    if row.phase != "active" {
        return Ok(None);
    }
    match last_job(c, id)?.as_deref() {
        None | Some("done") => {}
        Some("failed" | "cancelled" | "removed") => {
            transition(c, &row, "review", Some("DIGEST_PREVIOUS_FAILED"))?;
            return Ok(None);
        }
        // Includes unknown and paused jobs. Never overlap or retry them.
        Some(_) => return Ok(None),
    }
    loop {
        match row.plan.schedule.window(row.cursor, now) {
            Window::Waiting => return Ok(None),
            Window::Finished => {
                transition(c, &row, "completed", None)?;
                return Ok(None);
            }
            Window::Missed => {
                record(c, &row, now, None, None, Some("missed"))?;
                row = state(c, id)?;
            }
            Window::Due { .. } => {
                return Ok(Some(DueDigest {
                    id: row.id,
                    revision: row.revision,
                    target: row.plan.schedule.target,
                }));
            }
        }
    }
}

/// Recheck the exact material at queue validation and again immediately
/// before committing the device request. A renewed job must also match.
pub(in crate::host::studio) fn verify_input(
    root: &std::path::Path,
    c: &Connection,
    id: &str,
    text: &str,
) -> Result<()> {
    let installed:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='digest_runs_v1')",[],|r|r.get(0)).map_err(storage)?;
    if !installed {
        return Ok(());
    }
    let run: Option<(String, u32, String)> = c
        .query_row(
            "SELECT plan,slot,source FROM digest_runs_v1 WHERE job=?",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .map_err(storage)?;
    if let Some((plan, index, expected)) = run {
        let row = state(c, &plan)?;
        if !matches!(row.phase.as_str(), "active" | "paused")
            || row.cursor != index as usize + 1
            || hash(&["digest-material-v1", text]) != expected
        {
            return Err(failure("DIGEST_CHANGED"));
        }
        let current = inbox::snapshot(root, &row.plan.schedule, Some(index as usize))?;
        if row.plan.folder != current.folder || current.hashes.first() != Some(&expected) {
            return Err(failure("DIGEST_CHANGED"));
        }
    }
    Ok(())
}

fn control(c: &Connection, id: &str, rev: &str, action: &str) -> Result<()> {
    let row = state(c, id)?;
    if row.revision != rev {
        return Err(changed());
    }
    match (row.phase.as_str(), action) {
        ("active", "pause") => transition(c, &row, "paused", None),
        ("paused", "resume") => transition(c, &row, "active", None),
        ("active" | "paused" | "review", "revoke") => {
            // Fence dispatch alongside revocation. A request with a ticket
            // has already crossed the dispatch boundary; keep its receipt.
            c.execute("UPDATE studio_jobs_v1 SET phase='cancelled',issue='DIGEST_REVOKED'
                WHERE id IN (SELECT job FROM digest_runs_v1 WHERE plan=?) AND request IS NULL AND phase IN ('queued','paused','running')",[id]).map_err(storage)?;
            transition(c, &row, "revoked", None)
        }
        ("completed" | "revoked", "delete") => {
            let busy:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM digest_runs_v1 r JOIN studio_jobs_v1 j ON j.id=r.job
              WHERE r.plan=? AND j.phase NOT IN ('done','failed','cancelled'))",[id],|r|r.get(0)).map_err(storage)?;
            if busy {
                return Err(failure("DIGEST_JOB_PENDING"));
            }
            // Only remove the dedicated one-turn copies. Fail if the session
            // was repurposed or another job refers to it.
            let mut stmt = c
                .prepare(
                    "SELECT j.session,r.source FROM digest_runs_v1 r JOIN studio_jobs_v1 j ON j.id=r.job
                WHERE r.plan=?",
                )
                .map_err(storage)?;
            let sessions = stmt
                .query_map([id], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
                })
                .map_err(storage)?
                .collect::<rusqlite::Result<Vec<_>>>()
                .map_err(storage)?;
            drop(stmt);
            for (sid, expected) in sessions {
                let room = read(c, &sid)?;
                let content = match room.turns.as_slice() {
                    [] => room.draft.as_str(),
                    [turn] if room.draft.is_empty() => turn.question.as_str(),
                    _ => return Err(changed()),
                };
                if hash(&["digest-material-v1", content]) != expected {
                    return Err(changed());
                }
                ensure(c.execute("DELETE FROM studio_sessions_v1 WHERE id=?1 AND project='personal' AND pending IS NULL
                   AND (SELECT count(*) FROM studio_jobs_v1 WHERE session=?1)=1
                   AND (SELECT count(*) FROM studio_turns_v1 WHERE session=?1)<=1
                   AND NOT EXISTS(SELECT 1 FROM studio_jobs_v1 WHERE dependency IN (SELECT id FROM studio_jobs_v1 WHERE session=?1))",
                   [&sid]).map_err(storage)?)?;
            }
            ensure(
                c.execute(
                    "DELETE FROM digest_plans_v1 WHERE id=? AND revision=?",
                    params![id, rev],
                )
                .map_err(storage)?,
            )
        }
        _ => Err(changed()),
    }
}
fn view(c: &Connection, row: Row) -> Result<Value> {
    let mut stmt=c.prepare("SELECT r.slot,r.due,r.recorded,r.source,r.job,r.skip,j.phase,j.issue
        FROM digest_runs_v1 r LEFT JOIN studio_jobs_v1 j ON r.job=j.id WHERE r.plan=? ORDER BY r.slot DESC").map_err(storage)?;
    let mut rows = stmt.query([&row.id]).map_err(storage)?;
    let mut entries = vec![];
    let mut calls = 0;
    while let Some(r) = rows.next().map_err(storage)? {
        let job: Option<String> = r.get(4).map_err(storage)?;
        let skip: Option<String> = r.get(5).map_err(storage)?;
        let phase: Option<String> = r.get(6).map_err(storage)?;
        if job.is_some() {
            calls += 1;
        }
        entries.push(json!({"slot":r.get::<_,u32>(0).map_err(storage)?,
            "due":r.get::<_,i64>(1).map_err(storage)?,"recorded":r.get::<_,i64>(2).map_err(storage)?,
            "source":r.get::<_,Option<String>>(3).map_err(storage)?,"job":job,
            "phase":skip.or(phase).as_deref().unwrap_or("removed"),"issue":r.get::<_,Option<String>>(7).map_err(storage)?}));
    }
    let s = row.plan.schedule;
    if entries.len() != row.cursor {
        return Err(storage(()));
    }
    Ok(
        json!({"id":row.id,"revision":row.revision,"phase":row.phase,"issue":row.issue,
        "next":s.times.get(row.cursor),"reserved":calls*s.limit,"budget":s.budget(),"occurrences":entries,
        "name":row.plan.model,"schedule":s}),
    )
}

impl DaemonDigest {
    pub async fn inbox(handle: String, create: bool) -> Result<Value> {
        local(handle, move |h, _| inbox::names(&h.root, create)).await
    }
    pub async fn preview(
        handle: String,
        schedule: Schedule,
        model: String,
    ) -> Result<(DigestOffer, Vec<String>)> {
        local(handle, move |h, _| {
            if !schedule.approvable(runs::now()?) {
                return Err(failure("DIGEST_CALENDAR"));
            }
            let snapshot = inbox::snapshot(&h.root, &schedule, None)?;
            let offer = DigestOffer {
                id: key(),
                plan: Plan {
                    schedule,
                    model,
                    folder: snapshot.folder,
                    hashes: snapshot.hashes,
                    engine: Engine::Orange.text_profile(),
                },
                expires: Instant::now() + Duration::from_secs(90),
            };
            Ok((offer, snapshot.prompts))
        })
        .await
    }
    pub async fn list(handle: String) -> Result<Value> {
        local(handle, |h, c| {
            recover(c, &owner(h), runs::now()?)?;
            all(c)?
                .iter()
                .map(|id| view(c, state(c, id)?))
                .collect::<Result<Vec<_>>>()
                .map(Value::Array)
        })
        .await
    }
    pub async fn control(
        handle: String,
        id: String,
        revision: String,
        action: String,
    ) -> Result<()> {
        local(handle, move |_, c| control(c, &id, &revision, &action)).await
    }
    pub async fn due(handle: String) -> Result<(bool, Vec<DueDigest>)> {
        local(handle, |h, c| {
            let now = runs::now()?;
            recover(c, &owner(h), now)?;
            let mut out = vec![];
            for id in all(c)? {
                if let Some(due) = advance_calendar(c, &id, now)? {
                    out.push(due);
                }
            }
            let enabled = c
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM digest_plans_v1 WHERE phase='active')",
                    [],
                    |r| r.get(0),
                )
                .map_err(storage)?;
            Ok((enabled, out))
        })
        .await
    }
}

impl DigestOffer {
    pub fn expires(&self) -> Instant {
        self.expires
    }
    pub fn target(&self) -> &str {
        &self.plan.schedule.target
    }
    pub fn review(&self, ticket: &str, prompts: &[String]) -> Value {
        json!({"id":self.id,"ticket":ticket,"valid_seconds":90,"name":self.plan.model,
            "schedule":self.plan.schedule,"budget":self.plan.schedule.budget(),"prompts":prompts})
    }
    pub async fn approve(self, handle: String) -> Result<String> {
        local(handle, move |h, c| {
            let check = inbox::snapshot(&h.root, &self.plan.schedule, None)?;
            if self.plan.folder != check.folder || self.plan.hashes != check.hashes {
                return Err(failure("DIGEST_CHANGED"));
            }
            commit_plan(c, self, runs::now()?)
        })
        .await
    }
}

impl DueDigest {
    pub async fn hold(self, handle: String, issue: String) -> Result<()> {
        local(handle, move |_, c| {
            let row = state(c, &self.id)?;
            if row.revision != self.revision || row.phase != "active" {
                return Err(changed());
            }
            transition(c, &row, "review", Some(&issue))
        })
        .await
    }
    pub async fn dispatch(
        self,
        handle: String,
        model: Option<String>,
        peer: Option<OwnedDevice>,
        path: Option<String>,
        context: u32,
    ) -> Result<()> {
        let dispatch = crate::actor::dispatch::control(&handle)?;
        let queued = local(handle, move |h, c| {
            let row = state(c, &self.id)?;
            let s = &row.plan.schedule;
            let at = runs::now()?;
            if row.phase != "active" || row.revision != self.revision || s.target != self.target {
                return Err(changed());
            }
            let Window::Due { deadline } = s.window(row.cursor, at) else {
                return Err(changed());
            };
            let hold = |issue: &str| {
                transition(c, &row, "review", Some(issue))?;
                Ok(false)
            };
            if let Some(ref device) = peer {
                if s.mode == Mode::Changes
                    || model.is_some()
                    || s.target
                        != format!(
                            "peer-{}",
                            hash(&[
                                &device.peer,
                                &device.device,
                                &device.endpoint,
                                &device.model_sha256,
                                &device.backend,
                                path.as_deref().unwrap_or("")
                            ])
                        )
                {
                    return hold("DIGEST_TARGET");
                }
            } else {
                let current = local_txt::model(h)?;
                if model.as_deref() != Some(&current.view.model_id)
                    || s.target
                        != format!(
                            "local-{}",
                            current.identity.as_ref().ok_or_else(changed)?.model_sha256
                        )
                {
                    return hold("DIGEST_TARGET");
                }
            }
            let source = match inbox::snapshot(&h.root, s, Some(row.cursor)) {
                Ok(value) => value,
                Err(e) => return hold(&e.code),
            };
            let index = if s.mode == Mode::Series {
                row.cursor
            } else {
                0
            };
            let digest = source.hashes.first().ok_or_else(changed)?;
            if source.folder != row.plan.folder
                || (s.mode != Mode::Changes && row.plan.hashes.get(index) != Some(digest))
            {
                return hold("DIGEST_CHANGED");
            }
            if s.mode == Mode::Changes && row.last.as_ref() == Some(digest) {
                record(c, &row, at, None, Some(digest), Some("unchanged"))?;
                return Ok(false);
            }
            let text = source.prompts.into_iter().next().ok_or_else(changed)?;
            if text.len() + s.limit as usize + 64 > context as usize {
                return hold("CHAT_LIMIT");
            }
            let job = DaemonTurn {
                job: Uuid::new_v4(),
                expires: Instant::now() + Duration::from_secs(30),
                model,
                peer,
                network_review: path,
                text,
                limit: s.limit,
                codex: false,
            }
            .store(h, c)?;
            ensure(
                c.execute(
                    "UPDATE studio_jobs_v1 SET expires=min(expires,?1) WHERE id=?2",
                    params![deadline, job],
                )
                .map_err(storage)?,
            )?;
            if runs::now()? >= deadline {
                return Err(changed());
            }
            record(c, &row, at, Some(&job), Some(digest), None)?;
            Ok(true)
        })
        .await?;
        if queued {
            dispatch.wake_queue();
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests;
