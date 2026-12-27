//! Personal plan reviews are volatile. Only the durable operation identity,
//! fingerprint and progress survive on this device. Never retry a submission.
use super::run_wire::{
    PURPOSE, Plan, Receipt, SetHold, State, Step, Submit, WINDOW, Wait, WaitReason,
};
use super::{
    Access, Action, CLIENT_TTL, Method, Result, Uuid, access, changed, db, invalid, local, now,
    response, storage, transport, uuid4,
};
use crate::api::owned_node::{OwnedDevice, OwnedRun, OwnedRunReview, OwnedRunStep, OwnedRunWait};
use crate::host::goals::execution;
use rusqlite::params;
use std::time::{Duration, Instant};

pub(crate) struct Pending {
    plan: Plan,
    primary: String,
    endpoint: String,
    issued: Instant,
    source: Option<(String, String)>,
}
pub(crate) async fn draft(
    handle: String,
    id: String,
    revision: String,
) -> Result<Vec<OwnedRunStep>> {
    local(&handle, move |h| {
        let db = db(h)?;
        super::super::goals::origin::check(h, &db, &id)?;
        super::super::goals::device_draft(&db, &id, &revision, super::run_wire::MAX_STEPS)
    })
    .await
}

pub(crate) async fn review(
    handle: String,
    peer: String,
    steps: Vec<OwnedRunStep>,
    delay: u32,
    window: u32,
    source: Option<(String, String)>,
    model_sha256: Option<String>,
) -> Result<OwnedRunReview> {
    for step in &steps {
        crate::host::gateway::allow_outbound(&step.text)?;
        crate::host::gateway::allow_outbound(&step.required_text)?;
    }
    let selected = if let Some(model) = model_sha256 {
        Some(
            super::plan_models(handle.clone(), peer.clone())
                .await?
                .into_iter()
                .find(|v| v.model_sha256 == model)
                .ok_or_else(|| super::failure("OWNED_PLAN_MODEL_MISSING"))?,
        )
    } else {
        None
    };
    local(&handle, move |h| {
        h.owned_plan = None;
        let db = db(h)?;
        let device = access(&db, &peer)?.view;
        if selected.as_ref().is_some_and(|v| {
            v.backend != device.backend
                || v.device != device.device
                || v.peer != device.peer
                || v.endpoint != device.endpoint
        }) {
            return Err(changed());
        }
        if let Some((id, revision)) = &source {
            super::super::goals::origin::check(h, &db, id)?;
            let expected =
                super::super::goals::device_draft(&db, id, revision, super::run_wire::MAX_STEPS)?;
            if expected.len() != steps.len()
                || expected.iter().zip(&steps).any(|(a, b)| {
                    a.text != b.text
                        || a.previous != b.previous
                        || a.required_text != b.required_text
                })
            {
                return Err(super::failure("GOAL_CHANGED"));
            }
        }
        if device.state != "ready"
            || !(300..=86400).contains(&window)
            || u64::from(delay) + u64::from(window) > WINDOW as u64
        {
            return Err(invalid());
        }
        let t = now()?;
        let start_at = t + i64::from(delay);
        let plan = Plan {
            id: Uuid::new_v4().to_string(),
            peer,
            device: device.device.clone(),
            backend: device.backend.clone(),
            model_sha256: selected.map_or_else(|| device.model_sha256.clone(), |v| v.model_sha256),
            purpose: PURPOSE.into(),
            approve_by: super::approval_deadline(t),
            start_at,
            deadline: start_at + i64::from(window),
            steps: steps
                .iter()
                .map(|s| Step {
                    text: s.text.clone(),
                    previous: s.previous,
                    required: s.required_text.clone(),
                    max_tokens: s.max_tokens,
                    delay_seconds: s.delay_seconds,
                })
                .collect(),
        };
        if !plan.valid() {
            return Err(invalid());
        }
        let result = OwnedRunReview {
            id: plan.id.clone(),
            device: device.clone(),
            steps,
            model_sha256: plan.model_sha256.clone(),
            start_unix: plan.start_at.to_string(),
            deadline_unix: plan.deadline.to_string(),
            approve_by_unix: plan.approve_by.to_string(),
            fingerprint: plan.fingerprint(),
            approvals: plan.approvals(),
        };
        h.owned_plan = Some(Pending {
            plan,
            primary: device.model_sha256,
            endpoint: device.endpoint,
            issued: Instant::now(),
            source,
        });
        Ok(result)
    })
    .await
}
pub(crate) async fn discard(handle: String, id: String) -> Result<()> {
    local(&handle, move |h| {
        if h.owned_plan.as_ref().is_some_and(|p| p.plan.id == id) {
            h.owned_plan = None;
        }
        Ok(())
    })
    .await
}
fn endpoint(a: &Access, method: Method, suffix: &str) -> Result<reqwest::RequestBuilder> {
    let c = transport(&a.view.endpoint, &a.cert, &a.view.device)?;
    Ok(
        c.request(method, format!("{}/v2/runs{suffix}", a.view.endpoint))
            .bearer_auth(&a.key),
    )
}
pub(crate) async fn submit(handle: String, id: String, approvals: Vec<String>) -> Result<OwnedRun> {
    let (a, req, proof) = local(&handle, move |h| {
        if h.owned_plan.as_ref().is_none_or(|p| p.plan.id != id) {
            return Err(changed());
        }
        let pending = h.owned_plan.take().ok_or_else(changed)?;
        let plan = pending.plan;
        if pending.issued.elapsed() >= Duration::from_secs(CLIENT_TTL as u64)
            || plan.approve_by <= now()?
            || approvals != plan.approvals()
        {
            return Err(changed());
        }
        let mut connection = db(h)?;
        let db = connection
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        if let Some((id, revision)) = &pending.source {
            super::super::goals::origin::check(h,&db,id)?;
            super::super::goals::device_draft(&db, id, revision, super::run_wire::MAX_STEPS)?;
        }
        let a = access(&db, &plan.peer)?;
        if a.view.state != "ready"
            || a.view.device != plan.device
            || a.view.endpoint != pending.endpoint
            || a.view.backend != plan.backend
            || a.view.model_sha256 != pending.primary
        {
            return Err(changed());
        }
        let proof = plan.fingerprint();
        db.execute(
            "INSERT INTO owned_runs(id,peer,fingerprint,state,completed,total,deadline,next_at,run_model,source_goal)
            VALUES(?,?,?,'unconfirmed',0,?,?,?,?,?)",
            params![
                plan.id,
                plan.peer,
                proof,
                plan.steps.len() as u32,
                plan.deadline,
                plan.start_at,
                plan.model_sha256,
                pending.source.as_ref().map(|(id,_)|id)
            ],
        ).map_err(storage)?;
        if let Some((id,rev))=pending.source{
            execution::bind(&db,&id,&rev,crate::api::goals::GoalExecution{validation:None,
                run_id:plan.id.clone(),peer:plan.peer.clone(),fingerprint:proof.clone(),
                model_sha256:plan.model_sha256.clone(),token_limit:plan.steps.iter().map(|s|s.max_tokens).sum(),
                total:plan.steps.len() as u32,completed:0,state:"unconfirmed".into(),
            })?;
        }
        db.commit().map_err(storage)?;
        Ok((a, Submit { plan, approvals }, proof))
    })
    .await?;
    let reply = endpoint(&a, Method::POST, "")?
        .json(&req)
        .send()
        .await
        .map_err(super::unknown)?;
    if reply.status() == reqwest::StatusCode::SERVICE_UNAVAILABLE {
        // The pinned node emits this exact response before enqueue. A generic
        // 503, truncated body or transport failure cannot resolve an intent.
        verify_refusal(reply).await?;
        local(&handle, move |h| {
            record_refusal(&db(h)?, &a.view, &req.plan.id, &proof)
        })
        .await?;
        return Err(super::failure("OWNED_RUN_NOT_ADMITTED"));
    }
    let r = super::decode_response(reply).await?;
    accept(&handle, a.view, req.plan.id, proof, 0, r, false).await
}

async fn verify_refusal(mut reply: reqwest::Response) -> Result<()> {
    let mut remaining: &[u8] = b"NOT_AVAILABLE";
    if reply.status() != reqwest::StatusCode::SERVICE_UNAVAILABLE
        || reply.content_length() != Some(remaining.len() as u64)
    {
        return Err(super::unknown(()));
    }
    while let Some(chunk) = reply.chunk().await.map_err(super::unknown)? {
        remaining = remaining
            .strip_prefix(chunk.as_ref())
            .ok_or_else(|| super::unknown(()))?;
    }
    if !remaining.is_empty() {
        return Err(super::unknown(()));
    }
    Ok(())
}

fn record_refusal(
    db: &rusqlite::Connection,
    device: &OwnedDevice,
    id: &str,
    proof: &str,
) -> Result<()> {
    let count = db.execute(
        "UPDATE owned_runs SET state='not_admitted',next_at=NULL,revision=revision+1
        WHERE id=?1 AND peer=?2 AND fingerprint=?3 AND revision=0 AND state='unconfirmed' AND completed=0
        AND EXISTS(SELECT 1 FROM owned_peers WHERE peer=?2 AND device=?4 AND model_sha256=?5 AND state='ready')",
        params![id, device.peer, proof, device.device, device.model_sha256],
    ).map_err(storage)?;
    if count != 1 {
        return Err(changed());
    }
    Ok(())
}
fn wait_view(wait: Wait) -> OwnedRunWait {
    let mut free = None;
    let mut minimum = None;
    let reason = match wait.reason {
        WaitReason::Held => "held",
        WaitReason::Scheduled => "scheduled",
        WaitReason::StepDelay => "step_delay",
        WaitReason::Paused => "paused",
        WaitReason::Busy => "busy",
        WaitReason::Behind => "behind",
        WaitReason::Dispatch => "dispatch",
        WaitReason::GpuBusy => "gpu_busy",
        WaitReason::MemoryLow {
            free_mib,
            minimum_mib,
        } => {
            free = Some(free_mib);
            minimum = Some(minimum_mib);
            "memory_low"
        }
        WaitReason::ProbeUnavailable => "probe_unavailable",
        WaitReason::Recovery => "recovery",
        WaitReason::Closing => "closing",
    };
    OwnedRunWait {
        control_revision: wait.control_revision,
        reason: reason.into(),
        observed_unix: wait.observed_at.to_string(),
        free_mib: free,
        minimum_mib: minimum,
    }
}

pub(super) fn metadata(
    r: &rusqlite::Row<'_>,
    peer: &str,
    backend: &str,
    model: &str,
) -> rusqlite::Result<OwnedRun> {
    let model = r
        .get::<_, Option<String>>("run_model")?
        .unwrap_or_else(|| model.to_owned());
    let state: String = r.get(2)?;
    let completed = r.get(3)?;
    let deadline: i64 = r.get(5)?;
    let next: Option<i64> = r.get(6)?;
    let waiting = r
        .get::<_, Option<String>>(8)?
        .and_then(|raw| serde_json::from_str::<Wait>(&raw).ok())
        .filter(|w| {
            state == "queued"
                && next.is_some_and(|due| w.valid(due, deadline, completed, backend, &model))
        })
        .map(wait_view);
    Ok(OwnedRun {
        validation: None,
        model_sha256: model,
        local_name: r.get("local_name")?,
        id: r.get(0)?,
        peer: peer.to_owned(),
        fingerprint: r.get(1)?,
        state,
        completed,
        total: r.get(4)?,
        deadline_unix: deadline.to_string(),
        next_unix: next.map(|n| n.to_string()),
        waiting,
        expires_unix: r.get::<_, Option<i64>>(7)?.map(|n| n.to_string()),
        result: None,
    })
}

pub(crate) async fn list(handle: String, peer: String) -> Result<Vec<OwnedRun>> {
    local(&handle,move|h|{
        let db=db(h)?;
        let device=access(&db,&peer)?.view; if device.state!="ready"{return Err(changed());}
        let mut stmt=db.prepare("SELECT id,fingerprint,state,completed,total,deadline,next_at,expires,waiting,local_name,run_model FROM owned_runs WHERE peer=?
            ORDER BY state IN ('queued','running','cancelling','unconfirmed','cancel_pending','delete_pending') DESC,rowid DESC LIMIT 100").map_err(storage)?;
        stmt.query_map([&peer],|r|metadata(r,&peer,&device.backend,&device.model_sha256)).map_err(storage)?.collect::<rusqlite::Result<_>>().map_err(storage)
    }).await
}
pub(crate) async fn hold(
    handle: String,
    peer: String,
    id: String,
    completed: u32,
    control_revision: u32,
    pause: bool,
) -> Result<OwnedRun> {
    if !uuid4(&id) || pause != (control_revision.is_multiple_of(2)) {
        return Err(invalid());
    }
    let expected = control_revision.checked_add(1).ok_or_else(invalid)?;
    let reference = id.clone();
    let (a,command,revision)=local(&handle,move|h|{
        let db=db(h)?;
        let a=access(&db,&peer)?;
        if a.view.state!="ready"{return Err(changed())}
        if !pause {execution::authorize_run(h,&db,&reference)?;}
        let (fp,revision,raw):(String,i64,Option<String>)=db.query_row(
            "SELECT fingerprint,revision,waiting FROM owned_runs WHERE peer=? AND id=? AND state='queued' AND completed=?",
            params![peer,reference,completed],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(|_|changed())?;
        let last=raw.and_then(|v|serde_json::from_str::<Wait>(&v).ok()).ok_or_else(changed)?;
        if last.control_revision!=control_revision || (last.reason==WaitReason::Held)==pause {return Err(changed())}
        let command=SetHold{fingerprint:fp,completed,control_revision,pause,expires:super::approval_deadline(now()?)};
        // Lose the control capability before network I/O. An uncertain POST
        // can be reconciled by GET but is never replayed here.
        if db.execute("UPDATE owned_runs SET revision=revision+1,waiting=NULL WHERE id=? AND peer=? AND revision=? AND state='queued'",
            params![reference,peer,revision]).map_err(storage)?!=1{return Err(changed())}
        Ok((a,command,revision+1))
    }).await?;
    let reply: Receipt =
        match response(endpoint(&a, Method::POST, &format!("/{id}/hold"))?.json(&command)).await {
            Err(e) if e.code == "OWNED_DENIED" => {
                super::clear_access(&handle, a.view.peer).await?;
                return Err(e);
            }
            result => result?,
        };
    if reply.state != State::Queued
        || reply.completed != completed
        || reply.waiting.is_none_or(|w| {
            w.control_revision != expected || (w.reason == WaitReason::Held) != pause
        })
    {
        return Err(changed());
    }
    accept(
        &handle,
        a.view,
        id,
        command.fingerprint,
        revision,
        reply,
        true,
    )
    .await
}

pub(crate) async fn progress(handle: String, peer: String, id: String) -> Result<OwnedRun> {
    exchange(handle, peer, id, Action::Read, true).await
}
pub(crate) async fn act(
    handle: String,
    peer: String,
    id: String,
    action: Action,
) -> Result<OwnedRun> {
    exchange(handle, peer, id, action, false).await
}
async fn exchange(
    handle: String,
    peer: String,
    id: String,
    action: Action,
    metadata_only: bool,
) -> Result<OwnedRun> {
    if !uuid4(&id) {
        return Err(invalid());
    }
    let reference = id.clone();
    let (a,fp,revision)=local(&handle,move|h|{
        let db=db(h)?;
        let a=access(&db,&peer)?;
        if a.view.state!="ready"{return Err(changed());}
        if matches!(action,Action::Read) && !metadata_only {execution::authorize_run(h,&db,&reference)?;}
        let (fp,revision,state):(String,i64,String)=db.query_row("SELECT fingerprint,revision,state FROM owned_runs WHERE peer=? AND id=?",
            params![peer,reference],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(storage)?;
        let next=match action{
            Action::Read if state!="not_admitted"=>return Ok((a,fp,revision)),
            Action::Delete if matches!(state.as_str(),"completed"|"cancelled"|"unknown"|"expired"|"failed"|"delete_pending")=>"delete_pending",
            Action::Cancel if matches!(state.as_str(),"running"|"queued"|"unconfirmed"|"cancel_pending")=>"cancel_pending",
            _=>return Err(changed()),
        };
        if db.execute("UPDATE owned_runs SET revision=revision+1,waiting=NULL,state=? WHERE peer=? AND id=? AND revision=?",
          params![next,peer,reference,revision]).map_err(storage)?!=1{return Err(changed());}
        Ok((a,fp,revision+1))
    }).await?;
    let (method, suffix) = match action {
        Action::Read if metadata_only => (Method::GET, format!("/{id}/progress")),
        Action::Read => (Method::GET, format!("/{id}")),
        Action::Delete => (Method::DELETE, format!("/{id}")),
        Action::Cancel => (Method::POST, format!("/{id}/cancel")),
    };
    let receipt = match response(endpoint(&a, method, &suffix)?).await {
        Err(e) if e.code == "OWNED_DENIED" => {
            super::clear_access(&handle, a.view.peer).await?;
            return Err(e);
        }
        result => result?,
    };
    accept(&handle, a.view, id, fp, revision, receipt, metadata_only).await
}
async fn accept(
    handle: &str,
    device: OwnedDevice,
    id: String,
    proof: String,
    revision: i64,
    r: Receipt,
    metadata_only: bool,
) -> Result<OwnedRun> {
    if r.id != id
        || r.peer != device.peer
        || r.device != device.device
        || r.fingerprint != proof
        || r.completed > r.total
        || (r.state == State::Queued) != r.next_at.is_some()
        || r.next_at.is_some_and(|next| next >= r.deadline || next < 0)
        || (r.state == State::Completed && !metadata_only) != r.result.is_some()
        || (metadata_only && r.state == State::Queued && r.waiting.is_none())
        || (r.state == State::Completed
            && (r.completed != r.total || r.expires > r.deadline.saturating_add(WINDOW)))
        || r.result.as_ref().is_some_and(|text| {
            r.completed != r.total
                || text.trim().is_empty()
                || text.len() > 32768
                || text.contains('\0')
        })
        || (matches!(r.state, State::Queued | State::Running | State::Cancelling)
            && r.completed == r.total)
        || (r.result.is_some() && r.expires > r.deadline.saturating_add(WINDOW))
    {
        return Err(invalid());
    }
    local(handle,move|h|{
        if r.state==State::Completed && r.expires<=now()?{return Err(changed());}
        let state=serde_json::to_value(r.state).map_err(storage)?.as_str().ok_or_else(invalid)?.to_owned();
        let db=db(h)?;
        let validation=if let Some(text)=r.result.as_deref(){
            execution::authorize_run(h,&db,&id)?.and_then(|g|crate::host::goals::delivery::device_report(&g,text))
        }else{None};
        let (old,local_name,run_model):(String,Option<String>,Option<String>)=db.query_row("SELECT state,local_name,run_model FROM owned_runs WHERE id=? AND peer=? AND revision=?",params![id,r.peer,revision],|row|Ok((row.get(0)?,row.get(1)?,row.get(2)?))).map_err(|_|changed())?;
        let model=run_model.unwrap_or_else(||device.model_sha256.clone());
        if !super::wire::supported_model(&device.backend,&model) || r.waiting.is_some_and(|w| !r.next_at.is_some_and(|n| w.valid(n,r.deadline,r.completed,&device.backend,&model))) {
            return Err(invalid());
        }
        if !transition(&old,&state){return Err(changed());}
        let waiting=r.waiting.map(|w|serde_json::to_string(&w)).transpose().map_err(storage)?;
        if db.execute("UPDATE owned_runs SET state=?1,completed=?2,next_at=?3,expires=?4,revision=revision+1,waiting=?13,validation=CASE WHEN ?1='completed' THEN coalesce(?14,validation) END,local_name=CASE WHEN ?1!='deleted' THEN local_name END
            WHERE id=?5 AND peer=?6 AND fingerprint=?7 AND revision=?8 AND deadline=?9 AND total=?10 AND completed<=?2
            AND EXISTS(SELECT 1 FROM owned_peers WHERE peer=?6 AND device=?11 AND model_sha256=?12 AND state='ready')",
            params![state,r.completed,r.next_at,r.expires,id,r.peer,proof,revision,r.deadline,r.total,device.device,device.model_sha256,waiting,validation]).map_err(storage)?!=1{return Err(changed());}
        Ok(OwnedRun{validation,model_sha256:model,id,peer:r.peer,fingerprint:proof,local_name:if state=="deleted"{None}else{local_name},state,waiting:r.waiting.map(wait_view),total:r.total,completed:r.completed,deadline_unix:r.deadline.to_string(),
            next_unix:r.next_at.map(|v|v.to_string()),expires_unix:Some(r.expires.to_string()),
            result:if old=="delete_pending" || old=="cancel_pending"{None}else{r.result}})
    }).await
}
fn transition(old: &str, new: &str) -> bool {
    match old {
        "deleted" | "expired" | "failed" | "unknown" | "cancelled" => {
            new == old || new == "deleted"
        }
        "completed" => matches!(new, "completed" | "expired" | "deleted"),
        "cancelling" => matches!(new, "cancelled" | "cancelling" | "unknown" | "deleted"),
        "delete_pending" => new == "deleted",
        "unconfirmed" | "cancel_pending" | "queued" | "running" => true,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::{OwnedDevice, OwnedRunStep, record_refusal, review, transition, verify_refusal};
    use std::io::{Read, Write};

    #[tokio::test]
    async fn outbound_guard_blocks_later_steps_before_device_discovery() {
        let step = OwnedRunStep {
            text: "plain".into(),
            required_text: "ok".into(),
            previous: false,
            max_tokens: 64,
            delay_seconds: 0,
        };
        for required in [false, true] {
            let mut later = step.clone();
            if required {
                later.required_text = "access_token: fixture".into();
            } else {
                later.text = "[仅本机] task".into();
            }
            let err = review(
                "no-host".into(),
                "no-peer".into(),
                vec![step.clone(), later],
                0,
                900,
                None,
                Some(super::super::QWEN35_9B.into()),
            )
            .await
            .unwrap_err();
            assert_eq!(err.code, "TEXT_LOCAL_ONLY");
        }
    }
    #[tokio::test]
    async fn ambiguous_responses_cannot_be_interpreted_as_refusals() {
        let client = reqwest::Client::builder()
            .no_proxy()
            .timeout(std::time::Duration::from_secs(3))
            .build()
            .expect("build loopback client");
        for (status, length, body, explicit) in [
            (503, 13, "NOT_AVAILABLE", true),
            (500, 13, "NOT_AVAILABLE", false),
            (503, 13, "NOT_AVAILABLe", false),
            (503, 13, "NOT_AVAIL", false),
            (503, 0, "", false),
            (503, 14, "NOT_AVAILABLE ", false),
        ] {
            let listener =
                std::net::TcpListener::bind("127.0.0.1:0").expect("bind response fixture");
            let address = listener.local_addr().expect("read fixture address");
            let server = std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().expect("accept test request");
                stream
                    .set_read_timeout(Some(std::time::Duration::from_secs(3)))
                    .expect("bound read time");
                let mut request = [0; 2048];
                let mut n = 0;
                while !request[..n].ends_with(b"\r\n\r\n") {
                    let size = stream.read(&mut request[n..]).expect("read HTTP headers");
                    assert!(size > 0);
                    n += size;
                }
                write!(stream, "HTTP/1.1 {status} Error\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n{body}").expect("send response fixture");
            });
            let reply = client
                .post(format!("http://{address}/v2/runs"))
                .send()
                .await
                .expect("read response headers");
            let result = verify_refusal(reply).await;
            server.join().expect("join response fixture");
            if explicit {
                assert!(result.is_ok());
            } else {
                assert_eq!(
                    result.expect_err("ambiguous response").code,
                    "OWNED_UNCONFIRMED"
                );
            }
        }
    }

    #[test]
    fn refusal_cannot_overwrite_a_newer_receipt_or_revocation() {
        let db = rusqlite::Connection::open_in_memory().expect("open test database");
        db.execute_batch("CREATE TABLE owned_runs(id TEXT,peer TEXT,fingerprint TEXT,state TEXT,revision INTEGER,completed INTEGER,next_at INTEGER);
            CREATE TABLE owned_peers(peer TEXT,device TEXT,state TEXT,model_sha256 TEXT);
            INSERT INTO owned_peers VALUES('peer','node','ready','model');
            INSERT INTO owned_runs VALUES('id','peer','proof','unconfirmed',0,0,321);").expect("seed pending receipt");
        let device = OwnedDevice {
            peer: "peer".into(),
            device: "node".into(),
            endpoint: "local".into(),
            state: "ready".into(),
            backend: "cpu-llama.cpp".into(),
            model_sha256: "model".into(),
        };
        assert!(record_refusal(&db, &device, "id", "wrong").is_err());
        for change in [
            "UPDATE owned_peers SET state='revoked'",
            "UPDATE owned_peers SET device='other'",
            "UPDATE owned_peers SET model_sha256='other'",
            "UPDATE owned_runs SET state='queued'",
            "UPDATE owned_runs SET revision=1",
            "UPDATE owned_runs SET completed=1",
        ] {
            db.execute_batch("SAVEPOINT before_change")
                .expect("start change");
            db.execute(change, []).expect("alter receipt");
            assert!(record_refusal(&db, &device, "id", "proof").is_err());
            db.execute_batch("ROLLBACK TO before_change; RELEASE before_change;")
                .expect("restore receipt");
        }
        record_refusal(&db, &device, "id", "proof").expect("persist refusal");
        assert!(record_refusal(&db, &device, "id", "proof").is_err());
        assert_eq!(db.query_row("SELECT count(*) FROM owned_runs WHERE state='not_admitted' AND revision=1 AND next_at IS NULL", [], |r|r.get::<_,i64>(0)).expect("read refusal"),1);
        assert!(!transition("not_admitted", "completed"));
    }

    #[test]
    fn terminal_and_deletion_fences() {
        for old in [
            "deleted",
            "expired",
            "unknown",
            "cancelled",
            "failed",
            "delete_pending",
        ] {
            for new in ["running", "queued", "completed"] {
                assert!(!transition(old, new));
            }
            assert!(transition(old, "deleted"));
        }
        assert!(transition("unconfirmed", "completed"));
        assert!(transition("running", "queued"));
        assert!(transition("completed", "expired"));
        assert!(!transition("completed", "running"));
        assert!(!transition("cancelling", "completed"));
    }
}
