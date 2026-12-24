//! Background turns are authorized against the exact saved draft and route.
//! No network, model, or timer await holds the Host actor or a SQL transaction.
use super::super::{gateway, local_txt};
use super::*;
use crate::actor::{LiveChat, Signals};
use crate::api::owned_node::{OwnedDevice, OwnedReview};
use orange_agent_adapter::Engine;
use sha2::{Digest, Sha256};
use std::sync::{Arc, Mutex};
use tokio::sync::watch;

type Shared = Arc<Mutex<Signals>>;
const LIFETIME: i64 = 900;

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch("CREATE TABLE IF NOT EXISTS studio_jobs_v1(
      id TEXT PRIMARY KEY,session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      revision TEXT NOT NULL,lane TEXT NOT NULL,model TEXT NOT NULL,route TEXT NOT NULL,
      selection TEXT NOT NULL,ordinal INTEGER NOT NULL,priority INTEGER NOT NULL,
      dependency TEXT,owner TEXT NOT NULL,expires INTEGER NOT NULL,request TEXT UNIQUE,
      phase TEXT NOT NULL CHECK(phase IN ('queued','paused','running','stopping','done','failed','cancelled','unknown')),
      issue TEXT,engine TEXT NOT NULL);
      CREATE UNIQUE INDEX IF NOT EXISTS studio_job_session ON studio_jobs_v1(session)
      WHERE phase IN ('queued','paused','running','stopping','unknown');
      CREATE UNIQUE INDEX IF NOT EXISTS studio_job_lane ON studio_jobs_v1(lane)
      WHERE phase IN ('running','stopping');").map_err(storage)?;
    if !c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('studio_jobs_v1') WHERE name='engine')",
            [],
            |r| r.get::<_, bool>(0),
        )
        .map_err(storage)?
    {
        c.execute_batch(
            "ALTER TABLE studio_jobs_v1 ADD COLUMN engine TEXT NOT NULL DEFAULT 'orange.text.v1'",
        )
        .map_err(storage)?;
    }
    Ok(())
}

async fn tx<T: Send + 'static>(
    handle: String,
    f: impl FnOnce(&Host, &Connection, &Shared) -> Result<T> + Send + 'static,
) -> Result<T> {
    crate::actor::call(handle.clone(), move |r, _| {
        let signals = r.signals.clone();
        let h = r.current(&handle)?;
        let mut conn = db(&h.root)?;
        let c = conn.transaction().map_err(storage)?;
        let out = f(h, &c, &signals)?;
        c.commit().map_err(storage)?;
        Ok(out)
    })
    .await
}
fn hash(parts: &[&str]) -> String {
    let mut sha = Sha256::new();
    for part in parts {
        sha.update((part.len() as u64).to_be_bytes());
        sha.update(part.as_bytes());
    }
    hex::encode(sha.finalize())
}
fn owner(h: &Host) -> String {
    hash(&[&h.view.handle])
}
fn device_route(d: &OwnedDevice) -> String {
    hash(&[&d.peer, &d.device, &d.model_sha256, &d.endpoint, &d.backend])
}
fn busy() -> BridgeError {
    failure("STUDIO_JOB_BUSY")
}
fn active(c: &Connection, id: &str) -> Result<Option<(String, Option<String>)>> {
    c.query_row("SELECT phase,request FROM studio_jobs_v1 WHERE session=? AND phase IN ('queued','paused','running','stopping','unknown')",
        [id],|r|Ok((r.get(0)?,r.get(1)?))).optional().map_err(storage)
}
pub(super) fn before_edit(c: &Connection, id: &str, action: &str) -> Result<()> {
    if let Some((phase, _)) = active(c, id)? {
        if phase == "unknown" && action == "clear_pending" {
            ensure(c.execute("UPDATE studio_jobs_v1 SET phase='failed',issue='RESULT_UNCONFIRMED' WHERE session=? AND phase='unknown'",[id]).map_err(storage)?)?;
        } else if action != "delete" {
            return Err(busy());
        }
    }
    Ok(())
}
pub(super) fn check_request(c: &Connection, id: &str, request: &str) -> Result<()> {
    if let Some((phase, token)) = active(c, id)? {
        if phase != "running" || token.as_deref() != Some(request) {
            return Err(busy());
        }
    }
    Ok(())
}
pub(super) fn terminal(c: &Connection, id: &str, request: &str, state: &str) -> Result<()> {
    c.execute("UPDATE studio_jobs_v1 SET phase=?,issue=NULL WHERE session=? AND request=? AND phase IN ('running','stopping','unknown')",
        params![state,id,request]).map_err(storage)?;
    Ok(())
}
pub(super) fn bind_device(
    c: &Connection,
    id: &str,
    room: &StudioSession,
    review: &OwnedReview,
) -> Result<()> {
    let route = hash(&[
        &review.peer,
        &review.device,
        &review.model_sha256,
        &review.endpoint,
        &review.backend,
    ]);
    ensure(c.execute("UPDATE studio_jobs_v1 SET request=? WHERE id=? AND session=? AND revision=? AND phase='running'
      AND route=? AND request IS NULL AND expires>?",
      params![review.review_id,id,room.head.id,room.head.revision,route,runs::now()?]).map_err(storage)?)
}

struct Job {
    engine: String,
    id: String,
    session: String,
    revision: String,
    lane: String,
    model: String,
    route: String,
    selection: StudioContext,
    phase: String,
    owner: String,
    request: Option<String>,
}
fn get(c: &Connection, id: &str) -> Result<Job> {
    let mut q=c.prepare("SELECT session,revision,lane,model,route,selection,phase,owner,request,engine FROM studio_jobs_v1 WHERE id=?").map_err(storage)?;
    let mut rows = q.query([id]).map_err(storage)?;
    let r = rows.next().map_err(storage)?.ok_or_else(changed)?;
    Ok(Job {
        id: id.into(),
        session: r.get(0).map_err(storage)?,
        revision: r.get(1).map_err(storage)?,
        lane: r.get(2).map_err(storage)?,
        model: r.get(3).map_err(storage)?,
        route: r.get(4).map_err(storage)?,
        selection: serde_json::from_str(&r.get::<_, String>(5).map_err(storage)?)
            .map_err(storage)?,
        phase: r.get(6).map_err(storage)?,
        owner: r.get(7).map_err(storage)?,
        request: r.get(8).map_err(storage)?,
        engine: r.get(9).map_err(storage)?,
    })
}
fn validate(h: &Host, job: &Job, room: &StudioSession) -> Result<Option<OwnedDevice>> {
    if room.head.archived
        || room.head.unconfirmed
        || room.head.revision != job.revision
        || room.draft.trim().is_empty()
        || room.head.turn_count >= 64
    {
        return Err(changed());
    }
    let prefs = room.preferences.as_ref().ok_or_else(changed)?;
    if prefs.output_limit != job.selection.output_limit || prefs.protocol != job.selection.protocol
    {
        return Err(changed());
    }
    selected_history(&room.turns, room.draft.trim(), &job.selection)?;
    match &prefs.device {
        Some(d)
            if d.state == "ready"
                && job.lane == d.device
                && job.model == d.model_sha256
                && job.route == device_route(d) =>
        {
            Ok(Some(d.clone()))
        }
        Some(_) => Err(failure("STUDIO_DEVICE_UNAVAILABLE")),
        None if job.lane == "local" => {
            let m = local_txt::model(h)?;
            gateway::studio(m, &job.selection.protocol)?;
            if m.view.model_id != job.model
                || room
                    .model_id
                    .as_ref()
                    .is_some_and(|s| s != &job.model && !s.starts_with("owned:"))
            {
                return Err(failure("CHAT_MODEL_CHANGED"));
            }
            Ok(None)
        }
        None => Err(changed()),
    }
}
fn add(
    c: &Connection,
    j: &Job,
    after: Option<&str>,
    priority: bool,
    project: &str,
    ordinal: u32,
    now: i64,
) -> Result<()> {
    if active(c, &j.session)?.is_some() {
        return Err(busy());
    }
    if let Some(parent) = after {
        let eligible:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM studio_jobs_v1 j JOIN studio_sessions_v1 s ON j.session=s.id
          WHERE j.id=? AND s.project=? AND j.session<>? AND j.phase IN ('queued','running','paused','done'))",
          params![parent,project,j.session],|r|r.get(0)).map_err(storage)?;
        if !eligible {
            return Err(changed());
        }
    }
    let selected = serde_json::to_string(&j.selection).map_err(storage)?;
    let n=c.execute("INSERT INTO studio_jobs_v1(id,session,revision,lane,model,route,selection,ordinal,priority,dependency,owner,expires,engine,phase)
        SELECT ?,?,?,?,?,?,?,?,?,?,?,?,?,'queued' WHERE (SELECT count(*) FROM studio_jobs_v1 WHERE phase IN ('queued','paused','running','stopping'))<32",
        params![j.id,j.session,j.revision,j.lane,j.model,j.route,selected,ordinal,priority,after,j.owner,now+LIFETIME,j.engine]).map_err(storage)?;
    if n == 0 {
        return Err(failure("STUDIO_QUEUE_FULL"));
    }
    Ok(())
}

pub(crate) async fn enqueue(
    handle: String,
    id: String,
    revision: String,
    model: Option<String>,
    device: Option<OwnedDevice>,
    selection: StudioContext,
    priority: bool,
    after: Option<String>,
    codex: bool,
) -> Result<String> {
    local(handle, move |h, c| {
        let room = load(h, c, &id)?;
        super::super::resources::before_dispatch(c)?;
        let (lane, model, route) = match (device, model) {
            (Some(d), None) if d.state == "ready" => {
                (d.device.clone(), d.model_sha256.clone(), device_route(&d))
            }
            (None, Some(m)) => ("local".into(), m.clone(), hash(&[&m])),
            _ => return Err(invalid()),
        };
        let j = Job {
            engine: if codex { Engine::Codex } else { Engine::Orange }.text_profile(),
            id: key(),
            session: id,
            revision,
            lane,
            model,
            route,
            selection,
            phase: "queued".into(),
            owner: owner(h),
            request: None,
        };
        validate(h, &j, &room)?;
        add(
            c,
            &j,
            after.as_deref(),
            priority,
            &room.head.project_id,
            room.head.turn_count + 1,
            runs::now()?,
        )?;
        Ok(j.id)
    })
    .await
}

// Recovering an interrupted worker never sends its input again. A saved
// reservation remains visible until the original session reconciles it.
fn recover(c: &Connection, current: &str, now: i64) -> Result<()> {
    c.execute(
        "UPDATE studio_jobs_v1 SET phase='paused',issue='APPROVAL_EXPIRED'
      WHERE phase='queued' AND (owner<>? OR expires<=?)",
        params![current, now],
    )
    .map_err(storage)?;
    c.execute("UPDATE studio_jobs_v1 SET phase=CASE WHEN request IS NULL THEN 'failed' ELSE 'unknown' END,
       issue='INTERRUPTED' WHERE phase IN ('running','stopping') AND owner<>?",[current]).map_err(storage)?;
    c.execute("UPDATE studio_jobs_v1 SET phase='failed',issue='DEPENDENCY_FAILED'
       WHERE phase IN ('queued','paused') AND dependency IS NOT NULL AND NOT EXISTS
       (SELECT 1 FROM studio_jobs_v1 p WHERE p.id=studio_jobs_v1.dependency AND p.phase NOT IN ('failed','cancelled'))",[]).map_err(storage)?;
    Ok(())
}
fn claim(c: &Connection, current: &str, now: i64) -> Result<Option<Job>> {
    recover(c, current, now)?;
    let id:Option<String>=c.query_row("SELECT j.id FROM studio_jobs_v1 j
        LEFT JOIN studio_jobs_v1 p ON p.id=j.dependency
        WHERE j.phase='queued' AND j.owner=? AND j.expires>? AND (j.dependency IS NULL OR p.phase='done')
        AND (SELECT count(*) FROM studio_jobs_v1 WHERE phase IN ('running','stopping'))<2
        AND NOT EXISTS(SELECT 1 FROM studio_jobs_v1 k WHERE k.phase IN ('running','stopping','unknown') AND k.lane=j.lane)
        ORDER BY j.priority DESC,j.rowid LIMIT 1",params![current,now],|r|r.get(0)).optional().map_err(storage)?;
    let Some(id) = id else { return Ok(None) };
    ensure(
        c.execute(
            "UPDATE studio_jobs_v1 SET phase='running' WHERE id=? AND phase='queued'",
            [&id],
        )
        .map_err(storage)?,
    )?;
    get(c, &id).map(Some)
}

pub(crate) async fn list(handle: String) -> Result<Vec<StudioJob>> {
    tx(handle,|h,c,signals|{
        recover(c,&owner(h),runs::now()?)?;
        let mut q=c.prepare("SELECT j.id,s.id,s.project,s.title,j.phase,j.priority,j.dependency,j.model,j.lane,j.ordinal,j.selection,j.issue,j.engine
           FROM studio_jobs_v1 j JOIN studio_sessions_v1 s ON s.id=j.session
           ORDER BY j.phase IN ('done','failed','cancelled'),j.rowid DESC").map_err(storage)?;
        let mut rows=q.query([]).map_err(storage)?;
        let mut jobs=vec![];
        while let Some(r)=rows.next().map_err(storage)? {
            let project:String=r.get(2).map_err(storage)?;
            if access(h,c,&project).is_err(){continue}
            let id:String=r.get(0).map_err(storage)?;
            let phase:String=r.get(4).map_err(storage)?;
            let preview=if phase=="running" {
                let locked=signals.lock().map_err(storage)?;
                locked.background.get(&id).and_then(|(stop,live)|{
                    if *stop.borrow()||live.grant.as_ref().is_some_and(|g|g.is_revoked()){return None}
                    let text=live.receiver.borrow();
                    (!text.is_empty()).then(||text.chars().rev().take(160).collect::<Vec<_>>().into_iter().rev().collect())
                })
            } else {None};
            let selection:StudioContext=serde_json::from_str(&r.get::<_,String>(10).map_err(storage)?).map_err(storage)?;
            jobs.push(StudioJob{codex:r.get::<_,String>(12).map_err(storage)?!=Engine::Orange.text_profile(),id,session:r.get(1).map_err(storage)?,project,
                title:r.get(3).map_err(storage)?,phase,priority:r.get(5).map_err(storage)?,
                after:r.get(6).map_err(storage)?,model:r.get(7).map_err(storage)?,
                device:r.get::<_,String>(8).map_err(storage)?!="local",ordinal:r.get(9).map_err(storage)?,
                output_limit:selection.output_limit,issue:r.get(11).map_err(storage)?,preview});
            if jobs.len()>=96{break}
        }
        Ok(jobs)
    }).await
}

pub(crate) async fn control(handle: String, id: String, action: String) -> Result<()> {
    tx(handle,move|h,c,signals|{
        let now=runs::now()?;
        let current=owner(h);
        recover(c,&current,now)?;
        let job=get(c,&id)?;
        let room=load(h,c,&job.session)?;
        let next=match (job.phase.as_str(),action.as_str()) {
            ("queued","pause")=>"paused",
            ("paused","resume")=>{
                validate(h,&job,&room)?;
                // Authorization cannot silently cross a process or expire.
                if job.owner!=current || c.query_row("SELECT expires<=? FROM studio_jobs_v1 WHERE id=?",params![now,id],|r|r.get::<_,bool>(0)).map_err(storage)?{
                    return Err(failure("STUDIO_QUEUE_REVIEW"));
                }
                "queued"
            },
            ("paused"|"queued","prioritize"|"normal")=>{
                return ensure(c.execute("UPDATE studio_jobs_v1 SET priority=? WHERE id=?",params![action=="prioritize",id]).map_err(storage)?)
            }
            ("queued"|"paused","cancel")=>"cancelled",
            ("running","cancel")=>{
                if let Some((stop,_))=signals.lock().map_err(storage)?.background.get(&id){stop.send_replace(true);}
                "stopping"
            },
            ("done"|"failed"|"cancelled","dismiss")=>{
                return ensure(c.execute("DELETE FROM studio_jobs_v1 WHERE id=? AND NOT EXISTS
                 (SELECT 1 FROM studio_jobs_v1 WHERE dependency=? AND phase IN ('queued','paused'))",params![id,id]).map_err(storage)?)
            }
            _=>return Err(changed()),
        };
        ensure(c.execute("UPDATE studio_jobs_v1 SET phase=? WHERE id=? AND phase=?",params![next,id,job.phase]).map_err(storage)?)
    }).await
}

async fn run_local(handle: String, id: String) -> Result<()> {
    let job_id = id.clone();
    let (work,stop,stream,session,rev)=tx(handle.clone(),move|h,c,signals|{
        let j=get(c,&job_id)?;
        if j.phase!="running" || j.owner!=owner(h){return Err(changed())}
        let room=load(h,c,&j.session)?;
        if validate(h,&j,&room)?.is_some(){return Err(changed())}
        let grant=access(h,c,&room.head.project_id)?;
        super::super::resources::before_dispatch(c)?;
        let question=room.draft.trim().to_string();
        let request=key();
        ensure(c.execute("UPDATE studio_jobs_v1 SET request=? WHERE id=? AND phase='running' AND request IS NULL AND expires>?",
           params![request,j.id,runs::now()?]).map_err(storage)?)?;
        let (rev,history)=reserve(c,&j.session,&j.revision,&request,&j.model,&question,&j.selection)?;
        let work=chat::SavedWork{engine:codex_turn::engine(&j.engine)?,id:request.clone(),model:local_txt::model(h)?.clone(),question,history,selection:j.selection,grant:grant.clone()};
        let (cancel,stop)=watch::channel(false);
        let (stream,receiver)=watch::channel(String::new());
        signals.lock().map_err(storage)?.background.insert(j.id,(cancel,LiveChat{request,receiver,grant}));
        Ok((work,stop,stream,j.session,rev))
    }).await?;
    let selection = work.selection.clone();
    let model = work.model.clone();
    let reply = work.generate(stop, stream).await?;
    local(handle, move |h, c| {
        let job = get(c, &id)?;
        if job.phase != "running" || job.request.as_deref() != Some(&reply.request_id) {
            return Err(changed());
        }
        let current = local_txt::model(h)?;
        if !Arc::ptr_eq(&model.gateway, &current.gateway) {
            return Err(failure("CHAT_MODEL_CHANGED"));
        }
        load(h, c, &session)?;
        let usage = StudioUsage {
            selection,
            input_tokens: reply.input_tokens,
            output_tokens: reply.output_tokens,
            elapsed_ms: reply.elapsed_ms,
        };
        finish(
            c,
            &session,
            &rev,
            &reply.request_id,
            &current.view.model_id,
            &reply.text,
            &usage,
        )?;
        Ok(())
    })
    .await
}
async fn run_device(handle: String, id: String) -> Result<()> {
    let job_id = id.clone();
    let (room, device, selection, engine) = local(handle.clone(), move |h, c| {
        let j = get(c, &job_id)?;
        if j.phase != "running" || j.owner != owner(h) {
            return Err(changed());
        }
        let room = load(h, c, &j.session)?;
        let device = validate(h, &j, &room)?.ok_or_else(changed)?;
        Ok((room, device, j.selection, codex_turn::engine(&j.engine)?))
    })
    .await?;
    if engine == Engine::Codex {
        let question = device::queued_text(&room, &selection)?;
        return codex_turn::drive(question, |gate| {
            dispatch_device(handle, id, room, device, selection, Some(gate))
        })
        .await;
    }
    dispatch_device(handle, id, room, device, selection, None).await
}

async fn dispatch_device(
    handle: String,
    id: String,
    room: StudioSession,
    device: OwnedDevice,
    selection: StudioContext,
    mut gate: Option<codex_turn::Gate>,
) -> Result<()> {
    let sid = room.head.id.clone();
    device::submit_queued(handle.clone(), id.clone(), room, device, selection).await?;
    let mut cancelled = false;
    let mut stream = None;
    for _ in 0..480 {
        let job_id = id.clone();
        let (revision, stopping, grant) = local(handle.clone(), move |h, c| {
            let j = get(c, &job_id)?;
            if j.phase == "done" {
                return Ok((None, false, None));
            }
            let room = load(h, c, &j.session)?;
            if !matches!(j.phase.as_str(), "running" | "stopping")
                || j.request.is_none()
                || room.pending_peer.is_none()
            {
                return Err(changed());
            }
            Ok((
                Some(room.head.revision),
                j.phase == "stopping",
                access(h, c, &room.head.project_id)?,
            ))
        })
        .await?;
        let Some(revision) = revision else {
            return Ok(());
        };
        let cancel = stopping && !cancelled;
        cancelled |= cancel;
        let progress =
            device::sync_bound(handle.clone(), sid.clone(), revision, cancel, &mut gate).await?;
        if progress.session.pending_peer.is_none() {
            return Ok(());
        }
        if let Some(text) = progress.preview.filter(|_| !stopping) {
            let sender = match &stream {
                Some(s) => s,
                None => {
                    let job_id = id.clone();
                    let (sender, receiver) = watch::channel(String::new());
                    tx(handle.clone(), move |_, c, signals| {
                        let j = get(c, &job_id)?;
                        if j.phase != "running" {
                            return Ok(());
                        }
                        let (stop, _) = watch::channel(false);
                        signals.lock().map_err(storage)?.background.insert(
                            job_id.clone(),
                            (
                                stop,
                                LiveChat {
                                    request: job_id,
                                    receiver,
                                    grant,
                                },
                            ),
                        );
                        Ok(())
                    })
                    .await?;
                    stream.insert(sender)
                }
            };
            sender.send_replace(text);
        }
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    }
    Err(failure("OWNED_UNCONFIRMED"))
}
pub(crate) async fn advance(handle: String) -> Result<bool> {
    let job = local(handle.clone(), |h, c| claim(c, &owner(h), runs::now()?)).await?;
    let Some(job) = job else { return Ok(false) };
    let id = job.id;
    let result = if job.lane == "local" {
        run_local(handle.clone(), id.clone()).await
    } else {
        run_device(handle.clone(), id.clone()).await
    };
    tx(handle, move |_, c, signals| {
        signals.lock().map_err(storage)?.background.remove(&id);
        let Some(j) = get(c, &id).map(Some).or_else(|e| {
            if e.code == "STUDIO_CHANGED" {
                Ok(None)
            } else {
                Err(e)
            }
        })?
        else {
            return Ok(true);
        };
        if !matches!(j.phase.as_str(), "running" | "stopping") {
            return Ok(true);
        }
        let phase = if j.request.is_some() && j.lane != "local" {
            "unknown"
        } else if j.phase == "stopping" {
            "cancelled"
        } else {
            "failed"
        };
        if j.lane == "local" && j.request.is_some() {
            // Local text generation has no remote effects. Keep its original
            // draft for explicit review, never convert it into another request.
            c.execute(
                "UPDATE studio_sessions_v1 SET pending=NULL,revision=? WHERE id=? AND pending=?",
                params![key(), j.session, j.request],
            )
            .map_err(storage)?;
        }
        let issue = result.err().map(|e| e.code);
        ensure(
            c.execute(
                "UPDATE studio_jobs_v1 SET phase=?,issue=? WHERE id=?",
                params![phase, issue, id],
            )
            .map_err(storage)?,
        )?;
        Ok(true)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    fn room(c: &Connection, lane: &str, after: Option<&str>, priority: bool) -> Job {
        let session = insert(c, "personal", "task").unwrap();
        let j = Job {
            engine: Engine::Orange.text_profile(),
            id: key(),
            revision: read(c, &session).unwrap().head.revision,
            session,
            lane: lane.into(),
            model: "qwen".into(),
            route: "route".into(),
            selection: StudioContext {
                ordinals: vec![],
                protocol: gateway::CHAT.into(),
                output_limit: 256,
            },
            phase: "queued".into(),
            owner: "host".into(),
            request: None,
        };
        add(c, &j, after, priority, "personal", 1, 100).unwrap();
        j
    }
    fn setup() -> (tempfile::TempDir, Connection) {
        let tmp = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        let c = db(tmp.path()).unwrap();
        (tmp, c)
    }
    #[test]
    fn priority_dependencies_and_one_slot_per_physical_device() {
        let (_tmp, c) = setup();
        let normal = room(&c, "gpu", None, false);
        let urgent = room(&c, "gpu", None, true);
        let follow = room(&c, "second", Some(&urgent.id), true);
        let mac = room(&c, "local", None, false);
        assert_eq!(claim(&c, "host", 101).unwrap().unwrap().id, urgent.id);
        assert_eq!(claim(&c, "host", 101).unwrap().unwrap().id, mac.id);
        assert!(claim(&c, "host", 101).unwrap().is_none());
        assert!(check_request(&c, &urgent.session, "impostor").is_err());
        assert!(before_edit(&c, &mac.session, "draft").is_err());
        assert!(add(&c, &normal, None, false, "personal", 1, 100).is_err());
        c.execute(
            "UPDATE studio_jobs_v1 SET request='receipt' WHERE id=?",
            [&urgent.id],
        )
        .unwrap();
        terminal(&c, &urgent.session, "other", "done").unwrap();
        assert!(claim(&c, "host", 101).unwrap().is_none());
        terminal(&c, &urgent.session, "receipt", "done").unwrap();
        assert_eq!(claim(&c, "host", 102).unwrap().unwrap().id, follow.id);
        assert_eq!(get(&c, &normal.id).unwrap().phase, "queued");
    }
    #[test]
    fn restart_and_expiry_do_not_replay_or_leak_into_other_sessions() {
        let (tmp, c) = setup();
        let gpu = room(&c, "gpu", None, false);
        let child = room(&c, "local", Some(&gpu.id), false);
        let other = room(&c, "local", None, false);
        assert_eq!(claim(&c, "host", 101).unwrap().unwrap().id, gpu.id);
        c.execute(
            "UPDATE studio_jobs_v1 SET request='unanswered' WHERE id=?",
            [&gpu.id],
        )
        .unwrap();
        drop(c);
        let c = db(tmp.path()).unwrap();
        assert!(claim(&c, "reopened", 102).unwrap().is_none());
        assert_eq!(get(&c, &gpu.id).unwrap().phase, "unknown");
        assert_eq!(get(&c, &other.id).unwrap().phase, "paused");
        terminal(&c, &gpu.session, "unanswered", "cancelled").unwrap();
        recover(&c, "reopened", 103).unwrap();
        assert_eq!(get(&c, &child.id).unwrap().phase, "failed");
        let expired = room(&c, "gpu", None, false);
        assert!(claim(&c, "host", 100 + LIFETIME).unwrap().is_none());
        assert_eq!(get(&c, &expired.id).unwrap().phase, "paused");
        c.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [&gpu.session])
            .unwrap();
        assert!(get(&c, &gpu.id).is_err());
    }
    #[test]
    fn queue_completion_and_answer_commit_share_a_transaction() {
        let (_tmp, mut c) = setup();
        let local = room(&c, "local", None, false);
        let j = claim(&c, "host", 101).unwrap().unwrap();
        let req = key();
        c.execute(
            "UPDATE studio_jobs_v1 SET request=? WHERE id=?",
            params![req, j.id],
        )
        .unwrap();
        let (revision, _) = reserve(
            &c,
            &local.session,
            &j.revision,
            &req,
            &j.model,
            "one",
            &j.selection,
        )
        .unwrap();
        let usage = StudioUsage {
            selection: j.selection,
            input_tokens: None,
            output_tokens: None,
            elapsed_ms: 0,
        };
        let tx = c.transaction().unwrap();
        finish(
            &tx,
            &local.session,
            &revision,
            &req,
            &j.model,
            "two",
            &usage,
        )
        .unwrap();
        tx.rollback().unwrap();
        assert_eq!(get(&c, &j.id).unwrap().phase, "running");
        assert!(read(&c, &local.session).unwrap().turns.is_empty());
        finish(&c, &local.session, &revision, &req, &j.model, "two", &usage).unwrap();
        assert_eq!(get(&c, &j.id).unwrap().phase, "done");
        assert!(
            finish(
                &c,
                &local.session,
                &revision,
                &req,
                &j.model,
                "twice",
                &usage
            )
            .is_err()
        );
        assert_eq!(read(&c, &local.session).unwrap().turns.len(), 1);
    }
}
