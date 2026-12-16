//! Personal device only. Reviewing an offer or a prompt never opens a socket.
//! Pairing payloads and questions live in memory only. Persist the local credential
//! and operation identity before I/O so losing a reply never requires a new POST.
pub(crate) mod pool;
mod pool_wire;
pub(crate) mod project;
mod run_wire;
pub(crate) mod schedule;
mod wire;
pub(crate) mod workspace_wire;
use super::project_schema::cargo_layout;
use super::{Host, failure, personal_jobs, runs::now};
use crate::api::{
    host::BridgeError,
    owned_node::{OwnedDevice, OwnedReview, OwnedTask},
};
use reqwest::{Client, Method, RequestBuilder};
use rusqlite::{Connection, OptionalExtension, params};
use std::{
    net::SocketAddrV4,
    time::{Duration, Instant},
};
use uuid::Uuid;
pub(super) use wire::MODEL as OWNED_MODEL;
use wire::*;
type Result<T> = std::result::Result<T, BridgeError>;

pub(super) struct Pending {
    view: OwnedReview,
    issued: Instant,
    action: Command,
}
enum Command {
    Pair(Offer),
    Submit(Question),
}
struct Access {
    view: OwnedDevice,
    cert: String,
    key: String,
}
fn invalid() -> BridgeError {
    failure("OWNED_INVALID")
}
fn changed() -> BridgeError {
    failure("OWNED_CHANGED")
}
fn unknown<T>(_: T) -> BridgeError {
    failure("OWNED_UNCONFIRMED")
}
fn storage<T>(_: T) -> BridgeError {
    failure("OWNED_STORAGE")
}
fn db(host: &Host) -> Result<Connection> {
    let db = personal_jobs::open(&host.root)?;
    db.execute_batch("PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS owned_peers(
         peer TEXT PRIMARY KEY,device TEXT NOT NULL,endpoint TEXT NOT NULL,cert TEXT NOT NULL,
         secret TEXT NOT NULL,state TEXT NOT NULL CHECK(state IN ('pairing','ready','revoking','revoke_required','revoked')));
        CREATE UNIQUE INDEX IF NOT EXISTS owned_current ON owned_peers(device) WHERE state!='revoked';
        CREATE TABLE IF NOT EXISTS owned_tasks(
         id TEXT PRIMARY KEY,peer TEXT NOT NULL,approval TEXT NOT NULL,phase TEXT NOT NULL,revision INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS owned_by_peer ON owned_tasks(peer);
        CREATE TABLE IF NOT EXISTS owned_pool_members(
          peer TEXT PRIMARY KEY,revision TEXT NOT NULL,enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),label TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS owned_pool_jobs(id TEXT PRIMARY KEY,peer TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS owned_runs(
            id TEXT PRIMARY KEY,peer TEXT NOT NULL,fingerprint TEXT NOT NULL,state TEXT NOT NULL,
            completed INTEGER NOT NULL,total INTEGER NOT NULL,deadline INTEGER NOT NULL,
            next_at INTEGER,expires INTEGER,revision INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS owned_run_peer ON owned_runs(peer);
        CREATE TABLE IF NOT EXISTS virtual_goal_links(
            id TEXT PRIMARY KEY,goal TEXT NOT NULL,verdict TEXT,sha TEXT,expires INTEGER) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS virtual_projects(
            id TEXT PRIMARY KEY,peer TEXT NOT NULL,workspace TEXT NOT NULL,permission TEXT NOT NULL,
            proof TEXT NOT NULL,manifest TEXT,state TEXT NOT NULL,parts INTEGER NOT NULL DEFAULT 0,
            revision INTEGER NOT NULL DEFAULT 0);").map_err(storage)?;
    let backend: bool = db
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('owned_peers') WHERE name='backend')",
            [],
            |r| r.get(0),
        )
        .map_err(storage)?;
    if !backend {
        db.execute_batch("ALTER TABLE owned_peers ADD COLUMN backend TEXT NOT NULL DEFAULT 'cpu-llama.cpp' CHECK(backend IN ('cpu-llama.cpp','nvidia-llama.cpp'))").map_err(storage)?;
    }
    Ok(db)
}
async fn local<T: Send + 'static>(
    handle: &str,
    f: impl FnOnce(&mut Host) -> Result<T> + Send + 'static,
) -> Result<T> {
    let id = handle.to_string();
    crate::actor::call(id.clone(), move |registry, _| f(registry.current(&id)?)).await
}
fn public(row: &rusqlite::Row<'_>) -> rusqlite::Result<OwnedDevice> {
    Ok(OwnedDevice {
        peer: row.get(0)?,
        device: row.get(1)?,
        endpoint: row.get(2)?,
        state: row.get(3)?,
        backend: row.get(4)?,
    })
}
fn access(db: &Connection, peer: &str) -> Result<Access> {
    db.query_row("SELECT peer,device,endpoint,state,backend,cert,secret FROM owned_peers WHERE peer=? AND state!='revoked'",[peer],
        |r|Ok(Access{view:public(r)?,cert:r.get(5)?,key:r.get(6)?})).optional().map_err(storage)?.ok_or_else(changed)
}
fn transport(endpoint: &str, cert: &str, device: &str) -> Result<Client> {
    let addr: SocketAddrV4 = endpoint
        .strip_prefix("https://")
        .ok_or_else(invalid)?
        .parse()
        .map_err(|_| invalid())?;
    if addr.port() == 0
        || endpoint != format!("https://{addr}")
        || !(addr.ip().is_loopback() || addr.ip().is_private())
        || cert.len() > 16384
    {
        return Err(invalid());
    }
    let bytes = hex::decode(cert).map_err(|_| invalid())?;
    if digest(&bytes) != device {
        return Err(invalid());
    }
    let root = reqwest::Certificate::from_der(&bytes).map_err(|_| invalid())?;
    Client::builder()
        .no_proxy()
        .https_only(true)
        .tls_built_in_root_certs(false)
        .add_root_certificate(root)
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(12))
        .build()
        .map_err(|_| invalid())
}
impl Access {
    fn request(&self, method: Method, path: &str) -> Result<RequestBuilder> {
        let client = transport(&self.view.endpoint, &self.cert, &self.view.device)?;
        Ok(client
            .request(method, format!("{}/v1/{path}", self.view.endpoint))
            .bearer_auth(&self.key))
    }
    fn verify(&self, info: &Device) -> Result<()> {
        if info.peer != self.view.peer
            || info.device != self.view.device
            || info.protocol != PROTOCOL
            || info.model_sha256 != MODEL
            || info.backend != self.view.backend
            || !supported_backend(&info.backend)
            || info.context != 4096
        {
            return Err(changed());
        }
        Ok(())
    }
}
async fn response<T: serde::de::DeserializeOwned>(req: RequestBuilder) -> Result<T> {
    let mut r = req.send().await.map_err(unknown)?;
    match r.status().as_u16() {
        200 => (),
        403 => return Err(failure("OWNED_DENIED")),
        404 => return Err(failure("OWNED_NOT_FOUND")),
        409 => return Err(changed()),
        _ => return Err(unknown(())),
    }
    let mut buf = Vec::new();
    while let Some(chunk) = r.chunk().await.map_err(unknown)? {
        if buf.len() + chunk.len() > 131072 {
            return Err(invalid());
        }
        buf.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&buf).map_err(|_| invalid())
}
pub(crate) async fn devices(handle: String) -> Result<Vec<OwnedDevice>> {
    local(&handle,|h|{
        let db=db(h)?;
        let mut stmt=db.prepare("SELECT peer,device,endpoint,state,backend FROM owned_peers WHERE state!='revoked' ORDER BY rowid DESC").map_err(storage)?;
        stmt.query_map([],public).map_err(storage)?.collect::<rusqlite::Result<_>>().map_err(storage)
    }).await
}
pub(crate) async fn review_pair(handle: String, raw: String) -> Result<OwnedReview> {
    local(&handle, move |h| {
        h.owned_review = None;
        if raw.len() > 20000 {
            return Err(invalid());
        }
        let offer: Offer = serde_json::from_str(&raw).map_err(|_| invalid())?;
        let t = now()?;
        if offer.protocol != PROTOCOL
            || !supported_backend(&offer.backend)
            || !hex64(&offer.code)
            || offer.expires <= t
            || offer.expires > t + 600
        {
            return Err(invalid());
        }
        transport(&offer.endpoint, &offer.cert_hex, &offer.device)?;
        let peer = Uuid::new_v4().to_string();
        let review_id = Uuid::new_v4().to_string();
        let view = OwnedReview {
            digest: digest(
                serde_json::to_vec(&("pair", &review_id, &peer, &offer)).map_err(storage)?,
            ),
            review_id,
            device: offer.device.clone(),
            endpoint: offer.endpoint.clone(),
            backend: offer.backend.clone(),
            peer,
            model_sha256: MODEL.into(),
            expires_unix: offer.expires.min(t + TTL).to_string(),
            question: None,
            output_limit: None,
        };
        h.owned_review = Some(Pending {
            view: view.clone(),
            issued: Instant::now(),
            action: Command::Pair(offer),
        });
        Ok(view)
    })
    .await
}
pub(crate) async fn review_text(handle: String, peer: String, text: String) -> Result<OwnedReview> {
    review_limited(handle, peer, text, 256).await
}
pub(crate) async fn review_limited(
    handle: String,
    peer: String,
    text: String,
    limit: u32,
) -> Result<OwnedReview> {
    super::gateway::budget(limit)?;
    local(&handle, move |h| {
        h.owned_review = None;
        let a = access(&db(h)?, &peer)?;
        if a.view.state != "ready" {
            return Err(changed());
        }
        let q = Question {
            id: Uuid::new_v4().to_string(),
            device: a.view.device,
            peer,
            purpose: PURPOSE.into(),
            backend: a.view.backend,
            model_sha256: MODEL.into(),
            text,
            max_tokens: limit,
            expires: now()? + TTL,
        };
        if !q.valid() {
            return Err(invalid());
        }
        let view = OwnedReview {
            review_id: q.id.clone(),
            digest: q.approval(),
            device: q.device.clone(),
            peer: q.peer.clone(),
            endpoint: a.view.endpoint,
            backend: q.backend.clone(),
            model_sha256: MODEL.into(),
            expires_unix: q.expires.to_string(),
            question: Some(q.text.clone()),
            output_limit: Some(q.max_tokens),
        };
        h.owned_review = Some(Pending {
            view: view.clone(),
            issued: Instant::now(),
            action: Command::Submit(q),
        });
        Ok(view)
    })
    .await
}
pub(crate) async fn discard(handle: String, id: String) -> Result<()> {
    local(&handle, move |h| {
        if h.owned_review
            .as_ref()
            .is_some_and(|p| p.view.review_id == id)
        {
            h.owned_review = None;
        }
        Ok(())
    })
    .await
}
pub(crate) async fn confirm(handle: String, id: String, proof: String) -> Result<()> {
    let (action,a)=local(&handle,move|h|{
        if h.owned_review.as_ref().is_none_or(|p|p.view.review_id!=id){return Err(changed())}
        let pending=h.owned_review.take().ok_or_else(changed)?;
        let v=pending.view;
        if proof!=v.digest||pending.issued.elapsed()>=Duration::from_secs(TTL as u64)||
            v.expires_unix.parse::<i64>().map_err(storage)?<=now()?{return Err(changed())}
        let db=db(h)?;
        match &pending.action{
            Command::Pair(offer)=>{
                let key=format!("{}{}",Uuid::new_v4().simple(),Uuid::new_v4().simple());
                let n=db.execute("INSERT OR IGNORE INTO owned_peers(peer,device,endpoint,cert,secret,state,backend) VALUES(?,?,?,?,?,'pairing',?)",
                    params![v.peer,v.device,v.endpoint,offer.cert_hex,key,v.backend]).map_err(storage)?;
                if n!=1{return Err(changed())}
            }
            Command::Submit(q)=>{
                let n=db.execute("INSERT INTO owned_tasks(id,peer,approval,phase)
                   SELECT ?1,peer,?2,'unknown' FROM owned_peers WHERE peer=?3 AND device=?4 AND endpoint=?5 AND backend=?6 AND state='ready'",
                    params![q.id,v.digest,v.peer,v.device,v.endpoint,v.backend]).map_err(storage)?;
                if n!=1{return Err(changed())}
            }
        }
        Ok((pending.action,access(&db,&v.peer)?))
    }).await?;
    match action {
        Command::Pair(offer) => {
            let body = Pair {
                device: offer.device,
                peer: a.view.peer.clone(),
                code: offer.code,
                verifier: digest(&a.key),
            };
            let req = transport(&a.view.endpoint, &a.cert, &a.view.device)?
                .post(format!("{}/v1/pair", a.view.endpoint))
                .json(&body);
            let device: Device = response(req).await?;
            a.verify(&device)?;
            ready(&handle, a.view.peer).await?;
        }
        Command::Submit(q) => {
            let id = q.id.clone();
            let approval = q.approval();
            let body = Submission {
                question: q,
                approval: approval.clone(),
            };
            let receipt: Receipt = response(a.request(Method::POST, "tasks")?.json(&body)).await?;
            save_receipt(&handle, a.view, id, approval, 0, receipt).await?;
        }
    }
    Ok(())
}
async fn ready(handle: &str, peer: String) -> Result<OwnedDevice> {
    local(handle,move|h|{
        let db=db(h)?;
        if db.execute("UPDATE owned_peers SET state='ready' WHERE peer=? AND state IN ('pairing','ready')",[&peer]).map_err(storage)?!=1{return Err(changed())}
        Ok(access(&db,&peer)?.view)
    }).await
}
pub(crate) async fn check(handle: String, peer: String) -> Result<OwnedDevice> {
    let id = peer.clone();
    let a = local(&handle, move |h| access(&db(h)?, &id)).await?;
    let result: Device = match response(a.request(Method::GET, "device")?).await {
        Ok(info) => info,
        Err(e) if e.code == "OWNED_DENIED" => {
            clear_access(&handle, peer).await?;
            return Err(e);
        }
        Err(e) => return Err(e),
    };
    a.verify(&result)?;
    if a.view.state == "revoking" {
        return local(&handle,move|h|{
            let db=db(h)?;
            if db.execute("UPDATE owned_peers SET state='revoke_required' WHERE peer=? AND state='revoking'",[&peer]).map_err(storage)?!=1{return Err(changed())}
            Ok(access(&db,&peer)?.view)
        }).await;
    }
    ready(&handle, peer).await
}
pub(crate) async fn revoke(handle: String, peer: String) -> Result<()> {
    let id = peer.clone();
    let a = local(&handle, move |h| {
        h.device_pool.reset();
        h.owned_review = None;
        h.owned_plan = None;
        h.virtual_review=None;
        let db = db(h)?;
        if db.execute(
            "UPDATE owned_peers SET state='revoking' WHERE peer=? AND state IN ('ready','pairing','revoke_required')",
            [&id],
        ).map_err(storage)?!=1{return Err(changed())}
        access(&db, &id)
    })
    .await?;
    let r = a
        .request(Method::DELETE, "device")?
        .send()
        .await
        .map_err(unknown)?;
    if !matches!(r.status().as_u16(), 204 | 403) {
        return Err(unknown(()));
    }
    clear_access(&handle, peer).await
}
async fn clear_access(handle: &str, peer: String) -> Result<()> {
    local(handle, move |h| {
        let mut db = db(h)?;
        let tx = db.transaction().map_err(storage)?;
        tx.execute(
            "UPDATE owned_peers SET state='revoked',secret='' WHERE peer=?",
            [&peer],
        )
        .map_err(storage)?;
        h.device_pool.reset();
        h.owned_review = None;
        h.owned_plan = None;
        h.virtual_review = None;
        tx.execute("DELETE FROM owned_pool_members WHERE peer=?", [&peer])
            .map_err(storage)?;
        tx.execute("DELETE FROM owned_pool_jobs WHERE peer=?", [&peer])
            .map_err(storage)?;
        tx.execute("DELETE FROM virtual_goal_links WHERE id IN (SELECT id FROM virtual_projects WHERE peer=?)",[&peer]).map_err(storage)?;
        tx.execute("DELETE FROM virtual_projects WHERE peer=?", [&peer])
            .map_err(storage)?;
        tx.execute("DELETE FROM owned_runs WHERE peer=?", [&peer])
            .map_err(storage)?;
        tx.execute("DELETE FROM owned_tasks WHERE peer=?", [&peer])
            .map_err(storage)?;
        tx.commit().map_err(storage)
    })
    .await
}
pub(crate) async fn tasks(handle: String, peer: String) -> Result<Vec<OwnedTask>> {
    local(&handle,move|h|{
        let db=db(h)?;
        if access(&db,&peer)?.view.state!="ready"{return Err(changed())}
        let mut stmt=db.prepare("SELECT id,phase,approval FROM owned_tasks WHERE peer=? ORDER BY rowid DESC LIMIT 100").map_err(storage)?;
        stmt.query_map([&peer],|r|Ok(OwnedTask{id:r.get(0)?,peer:peer.clone(),phase:r.get(1)?,approval:r.get(2)?,result:None,expires_unix:None}))
            .map_err(storage)?.collect::<rusqlite::Result<_>>().map_err(storage)
    }).await
}
#[derive(Copy, Clone)]
pub(crate) enum Action {
    Read,
    Cancel,
    Delete,
}
pub(crate) async fn task(
    handle: String,
    peer: String,
    id: String,
    action: Action,
) -> Result<OwnedTask> {
    let reference = id.clone();
    if !uuid4(&id) {
        return Err(invalid());
    }
    let (a, proof, revision) = local(&handle, move |h| {
        let db = db(h)?;
        let a = access(&db, &peer)?;
        if a.view.state != "ready" {
            return Err(changed());
        }
        let (proof, n): (String, i64) = db
            .query_row(
                "SELECT approval,revision FROM owned_tasks WHERE peer=? AND id=?",
                params![peer, reference],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(|_| changed())?;
        let n=match action{
            Action::Read=>n,
            Action::Cancel|Action::Delete=>{
                let (state,eligible)=match action{
                    Action::Cancel=>("cancel_pending","phase='running'"),
                    _=>("delete_pending","phase IN ('completed','failed','cancelled','expired','unknown')")
                };
                let sql=format!("UPDATE owned_tasks SET phase=?1,revision=revision+1 WHERE id=?2 AND peer=?3 AND revision=?4 AND {eligible}");
                if db.execute(&sql,params![state,reference,peer,n]).map_err(storage)?!=1{return Err(changed())}
                n+1
            }
        };
        Ok((a, proof, n))
    })
    .await?;
    let path = format!("tasks/{id}");
    let request = match action {
        Action::Read => a.request(Method::GET, &path)?,
        Action::Cancel => a.request(Method::POST, &format!("{path}/cancel"))?,
        Action::Delete => a.request(Method::DELETE, &path)?,
    };
    let receipt = match response(request).await {
        Ok(v) => v,
        Err(e) if e.code == "OWNED_DENIED" => {
            clear_access(&handle, a.view.peer).await?;
            return Err(e);
        }
        Err(e) => return Err(e),
    };
    save_receipt(&handle, a.view, id, proof, revision, receipt).await
}
async fn save_receipt(
    handle: &str,
    device: OwnedDevice,
    id: String,
    proof: String,
    revision: i64,
    r: Receipt,
) -> Result<OwnedTask> {
    if r.device != device.device
        || r.peer != device.peer
        || id != r.id
        || proof != r.approval
        || (r.phase == Phase::Completed) != r.result.is_some()
        || r.result
            .as_ref()
            .is_some_and(|t| t.trim().is_empty() || t.len() > 32768)
    {
        return Err(invalid());
    }
    local(handle,move|h|{
        if r.result.is_some()&&r.expires<=now()?{return Err(changed())}
        let phase=serde_json::to_value(r.phase).map_err(storage)?.as_str().ok_or_else(invalid)?.to_string();
        let db=db(h)?;
        let n=db.execute("UPDATE owned_tasks SET phase=?1,revision=revision+1 WHERE id=?2 AND peer=?3 AND approval=?4 AND revision=?5
         AND (phase NOT IN ('deleted','cancelled','expired','failed') OR ?1=phase OR ?1='deleted')
         AND (phase!='completed' OR ?1 IN ('completed','expired','deleted'))
         AND EXISTS(SELECT 1 FROM owned_peers WHERE peer=?3 AND state='ready' AND device=?6 AND endpoint=?7 AND backend=?8)",
            params![phase,id,r.peer,proof,revision,device.device,device.endpoint,device.backend]).map_err(storage)?;
        if n!=1{return Err(changed())}
        Ok(OwnedTask{id,peer:r.peer,approval:proof,phase,result:r.result,expires_unix:Some(r.expires.to_string())})
    }).await
}
