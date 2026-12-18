//! Personal plan reviews are volatile. Only the durable operation identity,
//! fingerprint and progress survive on this device. Never retry a submission.
use super::run_wire::{PURPOSE, Plan, Receipt, State, Step, Submit, WINDOW};
use super::{
    Access, Action, Method, Result, TTL, Uuid, access, changed, db, invalid, local, now, response,
    storage, transport, uuid4,
};
use crate::api::owned_node::{OwnedDevice, OwnedRun, OwnedRunReview, OwnedRunStep};
use rusqlite::params;
use std::time::{Duration, Instant};

pub(crate) struct Pending {
    plan: Plan,
    endpoint: String,
    issued: Instant,
}
pub(crate) async fn review(
    handle: String,
    peer: String,
    steps: Vec<OwnedRunStep>,
    delay: u32,
    window: u32,
) -> Result<OwnedRunReview> {
    local(&handle, move |h| {
        h.owned_plan = None;
        let device = access(&db(h)?, &peer)?.view;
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
            model_sha256: device.model_sha256.clone(),
            purpose: PURPOSE.into(),
            approve_by: t + TTL,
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
            endpoint: device.endpoint,
            issued: Instant::now(),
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
        if pending.issued.elapsed() >= Duration::from_secs(TTL as u64)
            || plan.approve_by <= now()?
            || approvals != plan.approvals()
        {
            return Err(changed());
        }
        let db = db(h)?;
        let a = access(&db, &plan.peer)?;
        if a.view.state != "ready"
            || a.view.device != plan.device
            || a.view.endpoint != pending.endpoint
            || a.view.backend != plan.backend
            || a.view.model_sha256 != plan.model_sha256
        {
            return Err(changed());
        }
        let proof = plan.fingerprint();
        db.execute(
            "INSERT INTO owned_runs(id,peer,fingerprint,state,completed,total,deadline,next_at)
            VALUES(?,?,?,'unconfirmed',0,?,?,?)",
            params![
                plan.id,
                plan.peer,
                proof,
                plan.steps.len() as u32,
                plan.deadline,
                plan.start_at
            ],
        )
        .map_err(storage)?;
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
    accept(&handle, a.view, req.plan.id, proof, 0, r).await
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
pub(crate) async fn list(handle: String, peer: String) -> Result<Vec<OwnedRun>> {
    local(&handle,move|h|{
        let db=db(h)?;
        if access(&db,&peer)?.view.state!="ready"{return Err(changed());}
        let mut stmt=db.prepare("SELECT id,fingerprint,state,completed,total,deadline,next_at,expires FROM owned_runs WHERE peer=?
            ORDER BY state IN ('queued','running','cancelling','unconfirmed','cancel_pending','delete_pending') DESC,rowid DESC LIMIT 100").map_err(storage)?;
        stmt.query_map([&peer],|r|Ok(OwnedRun{
            id:r.get(0)?,peer:peer.clone(),fingerprint:r.get(1)?,state:r.get(2)?,completed:r.get(3)?,total:r.get(4)?,
            deadline_unix:r.get::<_,i64>(5)?.to_string(),next_unix:r.get::<_,Option<i64>>(6)?.map(|n|n.to_string()),
            expires_unix:r.get::<_,Option<i64>>(7)?.map(|n|n.to_string()),result:None,
        })).map_err(storage)?.collect::<rusqlite::Result<_>>().map_err(storage)
    }).await
}
pub(crate) async fn act(
    handle: String,
    peer: String,
    id: String,
    action: Action,
) -> Result<OwnedRun> {
    if !uuid4(&id) {
        return Err(invalid());
    }
    let reference = id.clone();
    let (a,fp,revision)=local(&handle,move|h|{
        let db=db(h)?;
        let a=access(&db,&peer)?;
        if a.view.state!="ready"{return Err(changed());}
        let (fp,revision,state):(String,i64,String)=db.query_row("SELECT fingerprint,revision,state FROM owned_runs WHERE peer=? AND id=?",
            params![peer,reference],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(storage)?;
        let next=match action{
            Action::Read if state!="not_admitted"=>return Ok((a,fp,revision)),
            Action::Delete if matches!(state.as_str(),"completed"|"cancelled"|"unknown"|"expired"|"failed"|"delete_pending")=>"delete_pending",
            Action::Cancel if matches!(state.as_str(),"running"|"queued"|"unconfirmed"|"cancel_pending")=>"cancel_pending",
            _=>return Err(changed()),
        };
        if db.execute("UPDATE owned_runs SET revision=revision+1,state=? WHERE peer=? AND id=? AND revision=?",
          params![next,peer,reference,revision]).map_err(storage)?!=1{return Err(changed());}
        Ok((a,fp,revision+1))
    }).await?;
    let (method, suffix) = match action {
        Action::Read => (Method::GET, format!("/{id}")),
        Action::Delete => (Method::DELETE, format!("/{id}")),
        Action::Cancel => (Method::POST, format!("/{id}/cancel")),
    };
    let receipt = response(endpoint(&a, method, &suffix)?).await?;
    accept(&handle, a.view, id, fp, revision, receipt).await
}
async fn accept(
    handle: &str,
    device: OwnedDevice,
    id: String,
    proof: String,
    revision: i64,
    r: Receipt,
) -> Result<OwnedRun> {
    if r.id != id
        || r.peer != device.peer
        || r.device != device.device
        || r.fingerprint != proof
        || r.completed > r.total
        || (r.state == State::Queued) != r.next_at.is_some()
        || r.next_at.is_some_and(|next| next >= r.deadline || next < 0)
        || (r.state == State::Completed) != r.result.is_some()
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
        if r.result.is_some() && r.expires<=now()?{return Err(changed());}
        let state=serde_json::to_value(r.state).map_err(storage)?.as_str().ok_or_else(invalid)?.to_owned();
        let db=db(h)?;
        let old:String=db.query_row("SELECT state FROM owned_runs WHERE id=? AND peer=? AND revision=?",params![id,r.peer,revision],|row|row.get(0)).map_err(|_|changed())?;
        if !transition(&old,&state){return Err(changed());}
        if db.execute("UPDATE owned_runs SET state=?1,completed=?2,next_at=?3,expires=?4,revision=revision+1
            WHERE id=?5 AND peer=?6 AND fingerprint=?7 AND revision=?8 AND deadline=?9 AND total=?10 AND completed<=?2
            AND EXISTS(SELECT 1 FROM owned_peers WHERE peer=?6 AND device=?11 AND model_sha256=?12 AND state='ready')",
            params![state,r.completed,r.next_at,r.expires,id,r.peer,proof,revision,r.deadline,r.total,device.device,device.model_sha256]).map_err(storage)?!=1{return Err(changed());}
        Ok(OwnedRun{id,peer:r.peer,fingerprint:proof,state,total:r.total,completed:r.completed,deadline_unix:r.deadline.to_string(),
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
    use super::{OwnedDevice, record_refusal, transition, verify_refusal};
    use std::io::{Read, Write};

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
