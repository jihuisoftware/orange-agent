//! Authenticated LAN bootstrap. Only an operator-approved route read through
//! the original pinned connection may be enabled. Relay failure never falls
//! through to LAN and never causes a second submission.
use super::network_wire::{DIRECT_PORT, Enrollment, Registration, Route};
use super::*;
use crate::api::owned_node::NetworkLink;
use orange_network::{
    Destination, Network, Role, SecretKey,
    protocol::{Control, Decision, Operation, Refusal},
};

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch("PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS owned_network(
            peer TEXT PRIMARY KEY REFERENCES owned_peers(peer),
            request_id TEXT NOT NULL UNIQUE,
            secret BLOB NOT NULL CHECK(length(secret)=32),
            snapshot TEXT,
            state TEXT NOT NULL CHECK(state IN ('requesting','pending','offered','activating','active','revoking'))
        );
        CREATE TABLE IF NOT EXISTS owned_network_paths(
            request_id TEXT PRIMARY KEY REFERENCES owned_network(request_id) ON DELETE CASCADE,
            revision INTEGER NOT NULL CHECK(revision>=0),
            direct INTEGER NOT NULL CHECK(direct IN (0,1))
        );
        CREATE TRIGGER IF NOT EXISTS forget_owned_path
          AFTER DELETE ON owned_network BEGIN
            DELETE FROM owned_network_paths WHERE request_id=OLD.request_id;
          END;
        CREATE TABLE IF NOT EXISTS owned_network_withdrawals(
            request_id TEXT PRIMARY KEY REFERENCES owned_network(request_id) ON DELETE CASCADE
        );
        CREATE TRIGGER IF NOT EXISTS remember_authorized_withdrawal
          AFTER UPDATE OF state ON owned_network
          WHEN NEW.state='revoking' AND OLD.state IN ('activating','active')
          BEGIN
            INSERT OR IGNORE INTO owned_network_withdrawals(request_id) VALUES(NEW.request_id);
          END;
        CREATE TRIGGER IF NOT EXISTS forget_authorized_withdrawal
          AFTER DELETE ON owned_network BEGIN
            DELETE FROM owned_network_withdrawals WHERE request_id=OLD.request_id;
          END;").map_err(storage)
}

#[derive(Clone)]
pub(super) struct PathKey {
    path: Option<Choice>,
    peer: String,
    request_id: String,
    route: Route,
    blocked: bool,
    key: SecretKey,
}
#[derive(serde::Serialize, Clone, Copy, PartialEq, Eq)]
struct Choice {
    revision: i64,
    direct: bool,
}
struct Record {
    choice: Option<Choice>,
    registration: Registration,
    key: SecretKey,
    snapshot: Option<Enrollment>,
    state: String,
}
fn locked() -> BridgeError {
    failure("NETWORK_LINK_PENDING")
}
fn unavailable() -> BridgeError {
    failure("NETWORK_OFFLINE")
}
fn key_pair(raw: Vec<u8>) -> Result<SecretKey> {
    Ok(SecretKey::from_bytes(
        raw.as_slice().try_into().map_err(|_| invalid())?,
    ))
}
type StoredLink = (String, String, Vec<u8>, String, Option<String>);
fn record(c: &Connection, peer: &str) -> Result<Option<Record>> {
    let row:Option<StoredLink>=c.query_row(
       "SELECT p.device,n.request_id,n.secret,n.state,n.snapshot FROM owned_network n JOIN owned_peers p USING(peer)
        WHERE n.peer=? AND p.state!='revoked'",[peer],
       |r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).optional().map_err(storage)?;
    let Some((device, request_id, secret, state, raw)) = row else {
        return Ok(None);
    };
    let key = key_pair(secret)?;
    let registration = Registration {
        request_id,
        peer: peer.into(),
        device,
        caller: key.public().to_string(),
    };
    let snapshot = raw
        .as_deref()
        .map(serde_json::from_str::<Enrollment>)
        .transpose()
        .map_err(storage)?;
    if !registration.valid() || snapshot.as_ref().is_some_and(|s| !valid(s, &registration)) {
        return Err(changed());
    }
    let offered = snapshot
        .as_ref()
        .and_then(|s| s.route.as_ref())
        .is_some_and(|r| r.direct.is_some());
    let choice = if state == "active" && offered {
        Some(
            c.query_row(
                "SELECT revision,direct FROM owned_network_paths WHERE request_id=?",
                [&registration.request_id],
                |r| {
                    Ok(Choice {
                        revision: r.get(0)?,
                        direct: r.get(1)?,
                    })
                },
            )
            .map_err(storage)?,
        )
    } else {
        None
    };
    Ok(Some(Record {
        choice,
        registration,
        key,
        snapshot,
        state,
    }))
}

fn valid(e: &Enrollment, r: &Registration) -> bool {
    if &e.registration != r || e.expires <= 0 || orange_network::identity(&e.node).is_err() {
        return false;
    }
    match e.state.as_str() {
        "pending" => e.route.is_none(),
        "ready" | "approved" | "revoking" => e
            .route
            .as_ref()
            .is_some_and(|route| route.valid(r, &e.node)),
        "revoked" => true,
        _ => false,
    }
}
impl Record {
    fn review_digest(&self) -> Option<String> {
        let route = self.snapshot.as_ref()?.route.clone()?;
        let approved = super::network_wire::Approval {
            registration: self.registration.clone(),
            route,
        };
        if let Some(path) = self.choice {
            return orange_protocol::request_digest("desktop-path-v1", &(approved, path)).ok();
        }
        orange_protocol::request_digest("desktop-enrollment-v1", &approved).ok()
    }
    fn view(&self) -> NetworkLink {
        let route = self.snapshot.as_ref().and_then(|s| s.route.as_ref());
        NetworkLink {
            peer: self.registration.peer.clone(),
            request_id: self.registration.request_id.clone(),
            state: self.state.clone(),
            caller: self.registration.caller.clone(),
            node: self.snapshot.as_ref().map(|s| s.node.clone()),
            direct_caller: route
                .and_then(|r| r.direct.as_ref())
                .map(|d| d.caller.to_string()),
            direct_node: route
                .and_then(|r| r.direct.as_ref())
                .map(|d| d.node.to_string()),
            direct_active: self.choice.is_some_and(|p| p.direct),
            adaptive_caller: route
                .and_then(|r| r.adaptive.as_ref())
                .map(|a| a.caller.to_string()),
            adaptive_node: route
                .and_then(|r| r.adaptive.as_ref())
                .map(|a| a.node.to_string()),
            observed_path: None,
            relay: route.map(|r| r.relay.clone()),
            coordinator: route.map(|r| r.coordinator.clone()),
            binding_id: route.map(|r| r.binding.id.clone()),
            review_digest: self.review_digest(),
        }
    }
    fn path(&self) -> Result<PathKey> {
        Ok(PathKey {
            path: self.choice,
            peer: self.registration.peer.clone(),
            blocked: false,
            request_id: self.registration.request_id.clone(),
            key: self.key.clone(),
            route: self
                .snapshot
                .as_ref()
                .and_then(|v| v.route.clone())
                .ok_or_else(changed)?,
        })
    }
}
pub(super) fn route(c: &Connection, peer: &str) -> Result<Option<PathKey>> {
    let Some(r) = record(c, peer)? else {
        return Ok(None);
    };
    if matches!(r.state.as_str(), "active" | "activating" | "revoking")
        && r.snapshot.as_ref().is_some_and(|s| s.route.is_some())
    {
        let mut path = r.path()?;
        path.blocked = r.state != "active";
        return Ok(Some(path));
    }
    Ok(None)
}

/// Bind the approved transport policy, not the last observed data path.
/// An adaptive direct/relay choice is intentionally one approved policy.
pub(crate) fn admission_path(c: &Connection, peer: &str) -> Result<(Option<String>, String)> {
    let Some(r) = record(c, peer)? else {
        return Ok((None, "局域网".into()));
    };
    match r.state.as_str() {
        "requesting" | "pending" | "offered" => Ok((None, "局域网".into())),
        "active" => {
            let approved = r.review_digest().ok_or_else(locked)?;
            let route = r
                .snapshot
                .as_ref()
                .and_then(|s| s.route.as_ref())
                .ok_or_else(locked)?;
            let label = if route.adaptive.is_some() {
                format!("自动直连或指定中继 · {}", route.relay)
            } else if r.choice.is_some_and(|p| p.direct) {
                format!(
                    "私网直连 · {}",
                    route.direct.as_ref().ok_or_else(locked)?.node
                )
            } else {
                format!("指定中继 · {}", route.relay)
            };
            Ok((Some(approved), label))
        }
        _ => Err(locked()),
    }
}

// The job queue checks its durable route as well. Other device dialogs
// authorize the displayed preview itself, without a separate model picker.
pub(super) fn check_admission(
    c: &Connection,
    preview: &OwnedReview,
    composer: Option<Option<&str>>,
) -> Result<()> {
    let (current, _) = admission_path(c, &preview.peer)?;
    if current != preview.network_review
        || composer.is_some_and(|selected| selected != current.as_deref())
    {
        return Err(failure("STUDIO_ROUTE_CHANGED"));
    }
    Ok(())
}

/// Keep original ids and dependencies, but never let a transport change
/// turn an existing queue entry into approval for a new endpoint.
fn pause_queued(c: &Connection, peer: &str) -> Result<()> {
    let installed:bool=c.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='studio_jobs_v1')",
        [], |row|row.get(0),
    ).map_err(storage)?;
    if installed {
        c.execute(
            "UPDATE studio_jobs_v1 SET phase='paused',issue='APPROVAL_EXPIRED',expires=0
            WHERE request IS NULL AND phase IN ('queued','paused') AND lane<>'local' AND session IN
            (SELECT session FROM studio_editor_v1 WHERE peer=?)",
            [peer],
        )
        .map_err(storage)?;
    }
    Ok(())
}

fn transport_error(e: orange_network::Error) -> BridgeError {
    match e {
        orange_network::Error::Unknown => unknown(()),
        orange_network::Error::Rejected(Refusal::Stale | Refusal::Denied) => {
            failure("NETWORK_AUTH_CHANGED")
        }
        orange_network::Error::Invalid => invalid(),
        _ => unavailable(),
    }
}
// A Host may retain one approved transport briefly between related reads.
// It stores no prompt, permission or result. The actor checks the original
// registration on both sides of every network operation.
const IDLE: Duration = Duration::from_secs(6);
pub(crate) struct IdleEndpoint {
    id: Uuid,
    request: String,
    route: Route,
    since: Instant,
    net: Network,
}
impl IdleEndpoint {
    fn matches(&self, path: &PathKey) -> bool {
        self.since.elapsed() < IDLE
            && self.request == path.request_id
            && self.route == path.route
            && self.net.id() == path.route.binding.caller
    }
}
#[derive(Clone, Copy)]
enum Use {
    Activate,
    Withdraw,
    Call(Operation),
}
// Serialize endpoint lifetimes so a new endpoint cannot race a previous
// registration using the same key, even while the UI is changing hosts.
static CALL: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

async fn expire(handle: String, id: Uuid) {
    tokio::time::sleep(IDLE).await;
    let _guard = CALL.lock().await;
    let old = local(&handle, move |h| {
        if h.owned_endpoint
            .as_ref()
            .is_some_and(|entry| entry.id == id)
        {
            return Ok(h.owned_endpoint.take());
        }
        Ok(None)
    })
    .await;
    if let Ok(Some(entry)) = old {
        entry.net.close().await;
    }
}

impl PathKey {
    fn check(&self, h: &Host, usage: Use) -> Result<()> {
        let c = db(h)?;
        let peer = check_peer(&c, &self.peer)?;
        let row = record(&c, &self.peer)?.ok_or_else(changed)?;
        if row.registration.request_id != self.request_id
            || self.path != row.choice
            || row.registration.device != peer.view.device
            || self.key.public().to_string() != row.registration.caller
            || row.snapshot.as_ref().and_then(|s| s.route.as_ref()) != Some(&self.route)
        {
            return Err(changed());
        }
        let allowed =
            match usage {
                Use::Activate => row.state == "activating",
                Use::Withdraw => row.state == "revoking"
                    && c.query_row(
                        "SELECT EXISTS(SELECT 1 FROM owned_network_withdrawals WHERE request_id=?)",
                        [&self.request_id],
                        |v| v.get::<_, bool>(0),
                    )
                    .map_err(storage)?,
                Use::Call(op) => {
                    !self.blocked
                        && (row.state == "active"
                            || (op == Operation::Describe && row.state == "activating"))
                }
            };
        if !allowed {
            return Err(locked());
        }
        Ok(())
    }
    fn authority(&self) -> Result<Destination> {
        Destination::relayed(&self.route.coordinator, &self.route.relay).map_err(transport_error)
    }
    async fn endpoint(&self, handle: &str, usage: Use) -> Result<Network> {
        let requested = self.clone();
        let idle = local(handle, move |h| {
            requested.check(h, usage)?;
            Ok(h.owned_endpoint.take())
        })
        .await?;
        if let Some(entry) = idle {
            // An adaptive data socket is not needed to withdraw an approval.
            // Submit the revocation on the same authenticated connection while
            // it is fresh. Re-dialing with the same caller identity can race
            // the prior relay registration as its transport shuts down.
            if entry.matches(self)
                && (matches!(usage, Use::Call(_))
                    || (matches!(usage, Use::Withdraw) && self.route.adaptive.is_none()))
            {
                return Ok(entry.net);
            }
            entry.net.close().await;
        }
        let ep = match (&self.route.adaptive, usage) {
            (Some(pair), Use::Call(_)) => {
                Network::adaptive(
                    self.key.clone(),
                    Role::Caller,
                    &self.route.relay,
                    pair.caller,
                    &self.route.coordinator,
                    &self.route.binding.node,
                )
                .await
            }
            _ => Network::relay_only(self.key.clone(), Role::Caller, &self.route.relay).await,
        }
        .map_err(transport_error)?;
        // The handshake can take seconds. Re-check before sending any request.
        let requested = self.clone();
        if let Err(e) = local(handle, move |h| requested.check(h, usage)).await {
            ep.close().await;
            return Err(e);
        }
        Ok(ep)
    }
    async fn vote(&self, handle: &str, revoke: bool) -> Result<()> {
        let _guard = CALL.lock().await;
        let to = self.authority()?;
        let ep = self
            .endpoint(handle, if revoke { Use::Withdraw } else { Use::Activate })
            .await?;
        let binding = self.route.binding.clone();
        let action = if revoke {
            Control::Revoke { binding }
        } else {
            Control::Approve { binding }
        };
        let result = ep.control(&to, action).await;
        ep.close().await;
        match (revoke, result.map_err(transport_error)?) {
            (true, Decision::Revoked) | (false, Decision::Ready | Decision::Pending) => Ok(()),
            _ => Err(changed()),
        }
    }
    // Ask for a port, never an address. This read-only discovery contains no
    // inference content. Both the permit and the data endpoint pin the peer.
    async fn request_direct(
        &self,
        handle: &str,
        ep: &Network,
        targets: (&Destination, &Destination),
        op: Operation,
        payload: String,
    ) -> Result<String> {
        let pair = self.route.direct.as_ref().ok_or_else(changed)?;
        let (authority, relay) = targets;
        let raw = ep
            .request(
                authority,
                relay,
                &self.route.binding,
                Operation::Describe,
                DIRECT_PORT.into(),
            )
            .await
            .map_err(transport_error)?;
        let port = serde_json::from_str::<u16>(&raw).map_err(|_| changed())?;
        let dest = Destination::direct(
            &self.route.binding.node,
            std::net::SocketAddrV4::new(pair.node, port),
        )
        .map_err(transport_error)?;
        let data = Network::private_direct(self.key.clone(), Role::Caller, pair.caller, pair.node)
            .await
            .map_err(transport_error)?;
        let requested = self.clone();
        let result = match local(handle, move |h| requested.check(h, Use::Call(op))).await {
            Ok(()) => ep
                .request_over(&data, authority, &dest, &self.route.binding, op, payload)
                .await
                .map_err(transport_error),
            Err(e) => Err(e),
        };
        data.close().await;
        result
    }
    pub(super) async fn rpc<T: serde::de::DeserializeOwned>(
        &self,
        handle: &str,
        op: Operation,
        payload: String,
    ) -> Result<T> {
        if self.blocked {
            return Err(locked());
        }
        let _guard = CALL.lock().await;
        let authority = self.authority()?;
        let dest = Destination::relayed(&self.route.binding.node, &self.route.relay)
            .map_err(transport_error)?;
        let ep = self.endpoint(handle, Use::Call(op)).await?;
        let result = if self.path.is_some_and(|p| p.direct) {
            self.request_direct(handle, &ep, (&authority, &dest), op, payload)
                .await
        } else {
            ep.request(&authority, &dest, &self.route.binding, op, payload)
                .await
                .map_err(transport_error)
        };
        let raw = match result {
            Ok(raw) => raw,
            Err(e) => {
                ep.close().await;
                return Err(e);
            }
        };
        let id = Uuid::new_v4();
        let requested = self.clone();
        let net = ep.clone();
        let saved = local(handle, move |h| {
            requested.check(h, Use::Call(op))?;
            h.owned_endpoint = Some(IdleEndpoint {
                id,
                request: requested.request_id,
                route: requested.route,
                since: Instant::now(),
                net,
            });
            Ok(())
        })
        .await;
        if let Err(e) = saved {
            ep.close().await;
            return Err(
                if matches!(
                    op,
                    Operation::Submit | Operation::Cancel | Operation::Forget
                ) {
                    unknown(())
                } else {
                    e
                },
            );
        }
        tokio::spawn(expire(handle.to_owned(), id));
        serde_json::from_str(&raw).map_err(|_| unknown(()))
    }
}

pub(super) fn same(a: &Access, b: &Access) -> bool {
    a.network
        .as_ref()
        .map(|p| (&p.request_id, p.path, p.blocked))
        == b.network
            .as_ref()
            .map(|p| (&p.request_id, p.path, p.blocked))
}
fn check_peer(c: &Connection, peer: &str) -> Result<Access> {
    let a = access(c, peer)?;
    if a.view.state != "ready" {
        return Err(changed());
    }
    Ok(a)
}
pub(crate) async fn current(handle: String, peer: String) -> Result<Option<NetworkLink>> {
    local(&handle, move |h| {
        let c = db(h)?;
        check_peer(&c, &peer)?;
        let Some(row) = record(&c, &peer)? else {
            return Ok(None);
        };
        let mut view = row.view();
        if view.state == "active" && view.adaptive_node.is_some() {
            let path = row.path()?;
            view.observed_path = h
                .owned_endpoint
                .as_ref()
                .filter(|cached| cached.matches(&path))
                .and_then(|cache| cache.net.selected_data_path())
                .map(str::to_owned);
        }
        Ok(Some(view))
    })
    .await
}

pub(crate) async fn enroll(handle: String, peer: String, confirmed: bool) -> Result<NetworkLink> {
    if !confirmed {
        return Err(invalid());
    }
    let (a,r)=local(&handle,move|h|{
        let c=db(h)?;
        let a=check_peer(&c,&peer)?;
        let key=SecretKey::generate();
        if c.execute("INSERT OR IGNORE INTO owned_network(peer,request_id,secret,state) VALUES(?,?,?,'requesting')",
            params![peer,Uuid::new_v4().to_string(),key.to_bytes().as_slice()]).map_err(storage)?!=1{return Err(locked())}
        Ok((a,record(&c,&peer)?.ok_or_else(changed)?))
    }).await?;
    let sent = response(
        a.request(Method::POST, "network/requests")?
            .json(&r.registration),
    )
    .await;
    match sent {
        Ok(e) => update(&handle, r, e).await,
        Err(error)
            if matches!(
                error.code.as_str(),
                "OWNED_NOT_FOUND" | "OWNED_DENIED" | "OWNED_CHANGED"
            ) =>
        {
            remove(&handle, &r.registration).await?;
            Err(error)
        }
        Err(e) => Err(e),
    }
}
async fn remove(handle: &str, r: &Registration) -> Result<()> {
    let r = r.clone();
    local(handle, move |h| {
        let c = db(h)?;
        if c.execute(
            "DELETE FROM owned_network WHERE peer=? AND request_id=?",
            params![r.peer, r.request_id],
        )
        .map_err(storage)?
            != 1
        {
            return Err(changed());
        }
        h.owned_review = None;
        h.owned_endpoint = None;
        Ok(())
    })
    .await
}
async fn update(handle: &str, r: Record, reply: Enrollment) -> Result<NetworkLink> {
    if !valid(&reply, &r.registration)
        || r.snapshot.as_ref().is_some_and(|old| {
            old.node != reply.node || old.route.is_some() && old.route != reply.route
        })
    {
        return Err(changed());
    }
    if reply.state == "revoked" {
        remove(handle, &r.registration).await?;
        return Err(failure("NETWORK_WITHDRAWN"));
    }
    if r.state == "revoking" {
        return Err(failure("NETWORK_REVOCATION_PENDING"));
    }
    let state = match reply.state.as_str() {
        "approved" | "ready" if matches!(r.state.as_str(), "activating" | "active") => {
            r.state.as_str()
        }
        "approved" | "ready" => "offered",
        "pending" if r.snapshot.as_ref().is_none_or(|v| v.route.is_none()) => "pending",
        _ => return Err(changed()),
    }
    .to_owned();
    local(handle, move |h| {
        let c = db(h)?;
        let peer = r.registration.peer;
        check_peer(&c, &peer)?;
        if c.execute(
            "UPDATE owned_network SET snapshot=?,state=? WHERE peer=? AND request_id=? AND state=?",
            params![
                serde_json::to_string(&reply).map_err(storage)?,
                state,
                peer,
                r.registration.request_id,
                r.state
            ],
        )
        .map_err(storage)?
            != 1
        {
            return Err(changed());
        }
        Ok(record(&c, &peer)?.ok_or_else(changed)?.view())
    })
    .await
}
pub(crate) async fn refresh(handle: String, peer: String) -> Result<NetworkLink> {
    let (a, r) = local(&handle, move |h| {
        let c = db(h)?;
        Ok((
            check_peer(&c, &peer)?,
            record(&c, &peer)?.ok_or_else(changed)?,
        ))
    })
    .await?;
    let path = format!("network/requests/{}", r.registration.request_id);
    let result = response(a.request(Method::GET, &path)?).await;
    match result {
        Ok(reply) => update(&handle, r, reply).await,
        Err(e) if r.state == "requesting" && e.code == "OWNED_NOT_FOUND" => {
            remove(&handle, &r.registration).await?;
            Err(e)
        }
        Err(e) => Err(e),
    }
}

pub(crate) async fn activate(
    handle: String,
    peer: String,
    request: String,
    binding: String,
    digest: String,
    allow_candidate_exchange: bool,
    confirmed: bool,
) -> Result<NetworkLink> {
    if !confirmed {
        return Err(invalid());
    }
    let (a, link) = local(&handle, move |h| {
        let mut conn = db(h)?;
        let c = conn.transaction().map_err(storage)?;
        let a = check_peer(&c, &peer)?;
        let r = record(&c, &peer)?.ok_or_else(changed)?;
        if r.review_digest().as_deref() != Some(digest.as_str())
            || r.registration.request_id != request
            || !matches!(r.state.as_str(), "offered" | "activating")
        {
            return Err(changed());
        }
        let path = r.path()?;
        if path.route.binding.id != binding
            || path.route.adaptive.is_some() != allow_candidate_exchange
        {
            return Err(changed());
        }
        c.execute(
            "UPDATE owned_network SET state='activating' WHERE peer=? AND request_id=?",
            params![peer, request],
        )
        .map_err(storage)?;
        pause_queued(&c, &peer)?;
        c.commit().map_err(storage)?;
        h.queue_renewal = None;
        h.owned_review = None;
        Ok((a, path))
    })
    .await?;
    // This is one idempotent identity vote, never a model command.
    link.vote(&handle, false).await?;
    let mut verified = false;
    for _ in 0..8 {
        match link
            .rpc::<Device>(&handle, Operation::Describe, String::new())
            .await
        {
            Ok(info) => {
                a.verify(&info)?;
                verified = true;
                break;
            }
            Err(e) if e.code == "NETWORK_OFFLINE" || e.code == "NETWORK_AUTH_CHANGED" => {
                tokio::time::sleep(Duration::from_millis(650)).await
            }
            Err(e) => return Err(e),
        }
    }
    if !verified {
        return Err(locked());
    }
    local(&handle,move|h|{
        let mut db_conn=db(h)?;
        let c=db_conn.transaction().map_err(storage)?;
        let current=check_peer(&c,&a.view.peer)?;
        if current.key!=a.key||current.view.device!=a.view.device||current.cert!=a.cert{return Err(changed())}
        if c.execute("UPDATE owned_network SET state='active' WHERE peer=? AND request_id=? AND state='activating'",
          params![a.view.peer,link.request_id]).map_err(storage)?!=1{return Err(changed())}
        if link.route.direct.is_some(){
            c.execute("INSERT INTO owned_network_paths(request_id,revision,direct) VALUES(?,0,0)",[&link.request_id]).map_err(storage)?;
        }
        let view=record(&c,&a.view.peer)?.ok_or_else(changed)?.view();
        c.commit().map_err(storage)?;
        h.owned_review=None;
        Ok(view)
    }).await
}
// A switch is local. Never probe a path, retry a task or carry an earlier
// pending approval across a user-selected transport change.
pub(crate) async fn select_path(
    handle: String,
    peer: String,
    request: String,
    digest: String,
    direct: bool,
    confirmed: bool,
) -> Result<NetworkLink> {
    if !confirmed {
        return Err(invalid());
    }
    let _guard = CALL.lock().await;
    let (view,idle)=local(&handle,move |h|{
        let mut conn=db(h)?;
        let c=conn.transaction().map_err(storage)?;
        check_peer(&c,&peer)?;
        let r=record(&c,&peer)?.ok_or_else(changed)?;
        let prior=r.choice.ok_or_else(locked)?;
        if prior.direct==direct || r.registration.request_id!=request || r.review_digest().as_deref()!=Some(&digest) {
            return Err(changed());
        }
        if c.execute("UPDATE owned_network_paths SET direct=?, revision=revision+1 WHERE request_id=? AND revision=?",
            params![direct,request,prior.revision]).map_err(storage)?!=1{return Err(changed());}
        pause_queued(&c,&peer)?;
        let view=record(&c,&peer)?.ok_or_else(changed)?.view();
        c.commit().map_err(storage)?;
        h.queue_renewal=None;
        h.owned_review=None;
        Ok((view,h.owned_endpoint.take()))
    }).await?;
    if let Some(entry) = idle {
        entry.net.close().await;
    }
    Ok(view)
}

// Only a relay explicitly approved before withdrawal may receive a vote.
// A pending advertisement is untrusted even after a restart. The marker is
// recorded atomically with the local block and never grants an inference RPC.
fn block_for_withdrawal(c: &Connection, peer: &str, request: &str) -> Result<bool> {
    if c.execute(
        "UPDATE owned_network SET state='revoking' WHERE peer=? AND request_id=?",
        params![peer, request],
    )
    .map_err(storage)?
        != 1
    {
        return Err(changed());
    }
    c.query_row(
        "SELECT EXISTS(SELECT 1 FROM owned_network_withdrawals WHERE request_id=?)",
        [request],
        |row| row.get(0),
    )
    .map_err(storage)
}

/// Complete a pending block without dialing a now-closed data relay. A
/// receipt is meaningful only for this peer's previously approved route.
pub(crate) async fn confirm_withdrawal(
    handle: String,
    peer: String,
    request: String,
    receipt: String,
) -> Result<()> {
    if receipt.len() > 256 {
        return Err(invalid());
    }
    let _guard = CALL.lock().await;
    local(&handle, move |h| {
        let mut c = db(h)?;
        let tx = c.transaction().map_err(storage)?;
        let r = record(&tx, &peer)?.ok_or_else(changed)?;
        if r.registration.request_id != request || r.state != "revoking" {
            return Err(changed());
        }
        let route = r
            .snapshot
            .and_then(|enrollment| enrollment.route)
            .ok_or_else(changed)?;
        orange_network::verify_withdrawal(&route.coordinator, &route.binding, receipt.trim())
            .map_err(|_| failure("NETWORK_RECEIPT_INVALID"))?;
        let deleted = tx
            .execute(
                "DELETE FROM owned_network WHERE peer=?1 AND request_id=?2 AND state='revoking'
             AND EXISTS(SELECT 1 FROM owned_network_withdrawals WHERE request_id=?2)",
                params![peer, request],
            )
            .map_err(storage)?;
        if deleted != 1 {
            return Err(changed());
        }
        tx.commit().map_err(storage)?;
        h.owned_endpoint = None;
        h.owned_review = None;
        Ok(())
    })
    .await
}

pub(crate) async fn withdraw(
    handle: String,
    peer: String,
    request: String,
    confirmed: bool,
) -> Result<()> {
    if !confirmed {
        return Err(invalid());
    }
    let (a, r, authorized) = local(&handle, move |h| {
        let c = db(h)?;
        let a = check_peer(&c, &peer)?;
        let authorized = block_for_withdrawal(&c, &peer, &request)?;
        h.owned_review = None;
        h.queue_renewal = None;
        if authorized {
            pause_queued(&c, &peer)?;
        }
        // The conditional update already checks peer and request. Re-read
        // after the block: revoking has no data path, even on the first
        // attempt. A pre-block Choice would fail the endpoint's stale check.
        let r = record(&c, &peer)?.ok_or_else(changed)?;
        if r.registration.request_id != request || r.state != "revoking" {
            return Err(changed());
        }
        Ok((a, r, authorized))
    })
    .await?;
    if authorized && r.path()?.vote(&handle, true).await.is_ok() {
        return remove(&handle, &r.registration).await;
    }
    // A pending registration has not approved any relay. Only the original
    // certificate-pinned LAN connection may withdraw it.
    let path = format!("network/requests/{}", r.registration.request_id);
    match response::<Enrollment>(a.request(Method::DELETE, &path)?).await {
        Ok(e) if valid(&e, &r.registration) && e.state == "revoked" => {
            remove(&handle, &r.registration).await
        }
        Err(e) if e.code == "OWNED_NOT_FOUND" && r.snapshot.is_none() => {
            remove(&handle, &r.registration).await
        }
        _ => Err(failure("NETWORK_REVOCATION_PENDING")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn revocation_retry_keeps_only_previously_approved_paths() {
        let temp = tempfile::tempdir().expect("scratch");
        let path = temp.path().join("links.sqlite");
        let open = || {
            let c = Connection::open(&path).expect("open");
            c.execute_batch(
                "PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON;
                 CREATE TABLE IF NOT EXISTS owned_peers(peer TEXT PRIMARY KEY);
                 INSERT OR IGNORE INTO owned_peers VALUES('peer');",
            )
            .expect("isolated peer");
            install(&c).expect("schema");
            c
        };
        for state in [
            "active",
            "activating",
            "offered",
            "pending",
            "requesting",
            "revoking",
        ] {
            let authorized = matches!(state, "active" | "activating");
            let c = open();
            c.execute("INSERT INTO owned_network(peer,request_id,secret,state) VALUES('peer','request',zeroblob(32),?)",[state]).expect("fixture");
            assert!(block_for_withdrawal(&c, "peer", "other").is_err());
            assert_eq!(
                block_for_withdrawal(&c, "peer", "request").expect("local block"),
                authorized
            );
            drop(c);
            let c = open();
            assert_eq!(
                block_for_withdrawal(&c, "peer", "request").expect("explicit retry"),
                authorized
            );
            c.execute("DELETE FROM owned_network", [])
                .expect("erase marker");
            assert_eq!(
                c.query_row("SELECT count(*) FROM owned_network_withdrawals", [], |r| {
                    r.get::<_, i64>(0)
                })
                .expect("remaining"),
                0
            );
        }
    }
}
