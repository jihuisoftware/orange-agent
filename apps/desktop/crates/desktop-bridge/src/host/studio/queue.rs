//! Background turns are authorized against the exact saved draft and route.
//! No network, model, or timer await holds the Host actor or a SQL transaction.
use super::super::owned_node::network::admission_path;
use super::super::{gateway, local_txt};
use super::*;
use crate::actor::{LiveChat, Signals};
use crate::api::owned_node::{OwnedDevice, OwnedReview};
use orange_agent_adapter::Engine;
use orange_agent_host::journal::{self, fingerprint as hash};
use std::sync::{Arc, Mutex};
use tokio::sync::watch;

type Shared = Arc<Mutex<Signals>>;
#[cfg(unix)]
pub(crate) mod digest;
pub(crate) mod renewal;
#[cfg(test)]
use journal::LIFETIME;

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
pub(super) fn owner(h: &Host) -> String {
    hash(&[&h.view.handle])
}
fn device_route(d: &OwnedDevice) -> String {
    hash(&[&d.peer, &d.device, &d.model_sha256, &d.endpoint, &d.backend])
}
fn with_path(identity: String, review: Option<&str>) -> String {
    match review {
        Some(digest) => format!("{identity}:{digest}"),
        None => identity,
    }
}
fn busy() -> BridgeError {
    failure("STUDIO_JOB_BUSY")
}
fn active(c: &Connection, id: &str) -> Result<Option<(String, Option<String>)>> {
    journal::active(c, id).map_err(storage)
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
    journal::finish(c, id, request, state).map_err(storage)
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
    let (path, _) = admission_path(c, &review.peer)?;
    let route = with_path(route, path.as_deref());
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
fn validate(
    h: &Host,
    c: &Connection,
    job: &Job,
    room: &StudioSession,
) -> Result<Option<OwnedDevice>> {
    if room.head.archived
        || room.head.unconfirmed
        || room.head.revision != job.revision
        || room.draft.trim().is_empty()
        || room.head.turn_count >= 64
    {
        return Err(changed());
    }
    #[cfg(unix)]
    digest::verify_input(&h.root, c, &job.id, &room.draft)?;
    let prefs = room.preferences.as_ref().ok_or_else(changed)?;
    gateway::budget(job.selection.output_limit)?;
    if (prefs.output_limit != 0 && prefs.output_limit.min(512) != job.selection.output_limit)
        || prefs.protocol != job.selection.protocol
    {
        return Err(changed());
    }
    selected_history(&room.turns, room.draft.trim(), &job.selection)?;
    match &prefs.device {
        Some(d) if d.state == "ready" && job.lane == d.device && job.model == d.model_sha256 => {
            let (path, _) = admission_path(c, &d.peer)?;
            if job.route != with_path(device_route(d), path.as_deref()) {
                return Err(failure("STUDIO_ROUTE_CHANGED"));
            }
            // Enforce on enqueue and again after recovery, before either
            // Orange or Codex can start a device turn.
            device::check_selected(&room.draft, &room.turns, &job.selection)?;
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
    let selection = serde_json::to_string(&j.selection).map_err(storage)?;
    journal::submit(
        c,
        journal::Submission {
            id: &j.id,
            project,
            session: &j.session,
            revision: &j.revision,
            lane: &j.lane,
            model: &j.model,
            route: &j.route,
            selection: &selection,
            ordinal,
            priority,
            after,
            owner: &j.owner,
            engine: &j.engine,
        },
        now,
    )
    .map_err(|e| match e {
        journal::Error::Busy => busy(),
        journal::Error::Changed => changed(),
        journal::Error::Full => failure("STUDIO_QUEUE_FULL"),
        journal::Error::Storage(e) => storage(e),
    })
}

fn enqueue_in(
    h: &Host,
    c: &Connection,
    room: &StudioSession,
    job_id: String,
    model: Option<String>,
    device: Option<OwnedDevice>,
    selection: StudioContext,
    priority: bool,
    after: Option<String>,
    codex: bool,
    network_review: Option<String>,
) -> Result<String> {
    gateway::budget(selection.output_limit)?;
    service::ensure_free(c, room, &room.draft)?;
    tasks::before_background(c, room)?;
    let (lane, model, route) = match (device, model) {
        (Some(d), None) if d.state == "ready" => (
            d.device.clone(),
            d.model_sha256.clone(),
            with_path(device_route(&d), network_review.as_deref()),
        ),
        (None, Some(m)) if network_review.is_none() => ("local".into(), m.clone(), hash(&[&m])),
        _ => return Err(invalid()),
    };
    let j = Job {
        engine: if codex { Engine::Codex } else { Engine::Orange }.text_profile(),
        id: job_id,
        session: room.head.id.clone(),
        revision: room.head.revision.clone(),
        lane,
        model,
        route,
        selection,
        phase: "queued".into(),
        owner: owner(h),
        request: None,
    };
    validate(h, c, &j, room)?;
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
}

// Direct native service API, intentionally outside the desktop's FRB surface.
// The service generates the UUID at preview time. No client chooses the id,
// account, project, workspace, or session attached to this job.
#[cfg(unix)]
pub struct DaemonTurn {
    pub job: Uuid,
    pub expires: std::time::Instant,
    pub text: String,
    pub model: Option<String>,
    pub peer: Option<OwnedDevice>,
    pub network_review: Option<String>,
    pub limit: u32,
    pub codex: bool,
}

#[cfg(unix)]
impl DaemonTurn {
    pub async fn enqueue(self, handle: String) -> Result<String> {
        let dispatch = crate::actor::dispatch::control(&handle)?;
        let result = local(handle, move |h, c| self.store(h, c)).await?;
        dispatch.wake_queue();
        Ok(result)
    }
    // Caller owns the SQLite transaction. A period and its entire queue
    // reservation must commit together before the scheduler is awakened.
    fn store(self, h: &Host, c: &Connection) -> Result<String> {
        if self.job.get_version_num() != 4
            || self.expires <= std::time::Instant::now()
            || self.text.trim().is_empty()
            || self.text.len() > 3000
            || self.text.contains('\0')
        {
            return Err(invalid());
        }
        access(h, c, "personal")?;
        super::super::resources::before_dispatch(c)?;
        if self.peer.is_some() {
            gateway::allow_outbound(&self.text)?;
        }
        let prefs = StudioPreferences {
            device: self.peer.clone(),
            local_profile: "current".into(),
            protocol: gateway::CHAT.into(),
            output_limit: self.limit,
            recent_device: false,
        };
        let id = insert(c, "personal", "新会话")?;
        editor::store(
            c,
            &read(c, &id)?,
            &self.text,
            &prefs,
            h.model.as_ref().map(|m| m.view.model_id.as_str()),
        )?;
        let room = read(c, &id)?;
        let job = enqueue_in(
            h,
            c,
            &room,
            self.job.to_string(),
            self.model,
            self.peer,
            StudioContext {
                ordinals: vec![],
                protocol: prefs.protocol,
                output_limit: self.limit,
            },
            false,
            None,
            self.codex,
            self.network_review,
        )?;
        // Both the saved draft and job roll back on expiry or rejection.
        if self.expires <= std::time::Instant::now() {
            return Err(changed());
        }
        Ok(job)
    }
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
    network_review: Option<String>,
) -> Result<String> {
    local(handle, move |h, c| {
        let room = load(h, c, &id)?;
        super::super::resources::before_dispatch(c)?;
        if revision != room.head.revision {
            return Err(changed());
        }
        enqueue_in(
            h,
            c,
            &room,
            key(),
            model,
            device,
            selection,
            priority,
            after,
            codex,
            network_review,
        )
    })
    .await
}

// Recovering an interrupted worker never sends its input again. A saved
// reservation remains visible until the original session reconciles it.
fn recover(c: &Connection, current: &str, now: i64) -> Result<()> {
    journal::recover(c, current, now).map_err(storage)?;
    // A job paused by the user can also outlive its original host or TTL.
    c.execute(
        "UPDATE studio_jobs_v1 SET issue='APPROVAL_EXPIRED'
        WHERE phase='paused' AND request IS NULL AND issue IS NULL
        AND (owner<>? OR expires<=?)",
        params![current, now],
    )
    .map_err(storage)?;
    Ok(())
}
#[cfg(test)]
fn claim(c: &Connection, current: &str, now: i64) -> Result<Option<Job>> {
    journal::claim(c, current, now, true)
        .map_err(storage)?
        .map(|claim| get(c, &claim.id))
        .transpose()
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
                validate(h,c,&job,&room)?;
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
        if validate(h,c,&j,&room)?.is_some(){return Err(changed())}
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
        let device = validate(h, c, &j, &room)?.ok_or_else(changed)?;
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
    let Some(claim) = take(handle.clone(), true).await?.0 else {
        return Ok(false);
    };
    execute(handle, claim).await
}
pub(crate) async fn take(
    handle: String,
    allow_local: bool,
) -> Result<(Option<journal::Claim>, Option<i64>)> {
    local(handle, move |h, c| {
        let next = journal::claim(c, &owner(h), runs::now()?, allow_local).map_err(storage)?;
        Ok((next, journal::next_expiry(c).map_err(storage)?))
    })
    .await
}
pub(crate) async fn execute(handle: String, claim: journal::Claim) -> Result<bool> {
    let id = claim.id;
    let result = if claim.local {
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
