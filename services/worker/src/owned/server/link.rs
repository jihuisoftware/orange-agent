//! Optional owner-approved relay transport. New paths are established only
//! through a live, authenticated HTTPS pair and an independent local approval.
//! There is no general forwarding path, remote shell, workspace or pairing RPC.
use super::super::network_wire::{Approval, DIRECT_PORT, DirectPair, Enrollment, Registration};
use super::*;
use orange_network::{
    Destination, Network, Role,
    protocol::{Control, Decision, Operation, Refusal, Reply},
};
use std::io::Read;

pub(super) enum Principal {
    Lan(HeaderMap),
    Network(String),
}
impl Principal {
    pub(super) fn peer(&self, node: &Node) -> Result<String> {
        match self {
            Self::Lan(headers) => node.peer(headers),
            Self::Network(id) if !node.closing => node.store.linked_peer(id),
            _ => Err(Error::Denied),
        }
    }
}

pub(super) async fn register(
    State(shared): State<Shared>,
    headers: HeaderMap,
    Json(input): Json<Registration>,
) -> Result<Json<Enrollment>> {
    let n = shared.lock()?;
    let at = now()?;
    if n.closing || n.store.paused()? || at >= n.network_window {
        return Err(Error::Denied);
    }
    Ok(Json(n.store.request_link(&n.peer(&headers)?, input, at)?))
}
pub(super) async fn status(
    State(shared): State<Shared>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<Enrollment>> {
    let n = shared.lock()?;
    if !uuid4(&id) {
        return Err(Error::Config);
    }
    Ok(Json(n.store.registration(
        &n.peer(&headers)?,
        &id,
        now()?,
    )?))
}
pub(super) async fn withdraw(
    State(shared): State<Shared>,
    headers: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<Enrollment>> {
    let n = shared.lock()?;
    if !uuid4(&id) {
        return Err(Error::Config);
    }
    let peer = n.peer(&headers)?;
    let prior = n.store.registration(&peer, &id, now()?)?;
    if prior.state != "revoked" {
        n.store.end_link(&id, false)?;
    }
    Ok(Json(n.store.registration(&peer, &id, now()?)?))
}

/// An offline receipt only finishes an existing local withdrawal. Reading
/// a private file avoids putting the proof in argv or changing IPC limits.
pub(super) fn confirm_withdrawal(n: &mut Node, id: &str) -> Result<()> {
    if !uuid4(id) {
        return Err(Error::Denied);
    }
    let path = n
        .offer
        .parent()
        .ok_or(Error::Config)?
        .join(format!("network-{id}.receipt"));
    if !path.try_exists()? {
        return Err(Error::Config);
    }
    let mut proof = String::new();
    Read::take(private(&path)?, 257).read_to_string(&mut proof)?;
    if proof.len() > 256 {
        return Err(Error::Config);
    }
    let row = n
        .store
        .links(now()?)?
        .into_iter()
        .find(|e| e.registration.request_id == id && e.state == "revoking")
        .ok_or(Error::Denied)?;
    let route = row.route.ok_or(Error::Denied)?;
    orange_network::verify_withdrawal(&route.coordinator, &route.binding, proof.trim())
        .map_err(|_| Error::Denied)?;
    n.store.end_link(id, true)
}

pub(super) fn approve(n: &mut Node, id: &str, adaptive: bool) -> Result<()> {
    if !uuid4(id) || n.store.paused()? || now()? >= n.network_window {
        return Err(Error::Denied);
    }
    let root = n.offer.parent().ok_or(Error::Config)?;
    let path = root.join(format!("network-{id}.json"));
    if !path.try_exists()? {
        return Err(Error::Config);
    }
    let mut data = Vec::new();
    Read::take(private(&path)?, 4097).read_to_end(&mut data)?;
    if data.len() > 4096 {
        return Err(Error::Config);
    }
    let approval: Approval = serde_json::from_slice(&data).map_err(|_| Error::Config)?;
    if approval.registration.request_id != id || approval.route.adaptive.is_some() != adaptive {
        return Err(Error::Denied);
    }
    n.store.allow_link(approval, now()?)?;
    n.network_window = 0;
    n.monitor_links = true;
    Ok(())
}

fn encode<T: Serialize>(v: &T) -> Result<String> {
    serde_json::to_string(v).map_err(|_| Error::Config)
}
async fn perform(shared: Shared, id: &str, op: Operation, payload: String) -> Result<String> {
    let principal = Principal::Network(id.to_owned());
    let reply = match op {
        Operation::Readiness if payload.is_empty() => {
            let rows = pool::observe(shared.clone(), principal, false, false).await?;
            encode(rows.first().ok_or(Error::Busy)?)?
        }
        Operation::Submit => {
            let request: Submission = serde_json::from_str(&payload).map_err(|_| Error::Config)?;
            encode(&submit_as(shared.clone(), principal, request).await?.0)?
        }
        _ => {
            let n = shared.lock()?;
            let peer = principal.peer(&n)?;
            match op {
                Operation::Describe if payload.is_empty() => {
                    let mut info = n.store.info(&peer);
                    info.backend = n.config.backend().into();
                    encode(&info)?
                }
                Operation::Models if payload.is_empty() => encode(&NetworkModels::Studio {
                    profiles: n.profiles_for(&peer, true)?.0,
                    interactive: INTERACTIVE.into(),
                })?,
                Operation::Get if uuid4(&payload) => {
                    encode(&n.store.read(&peer, &payload, now()?)?)?
                }
                Operation::Forget if uuid4(&payload) => {
                    encode(&n.store.forget(&peer, &payload, now()?)?)?
                }
                Operation::Cancel if uuid4(&payload) => {
                    let receipt = n.store.cancel(&peer, &payload, now()?)?;
                    if let Some(active) = &n.active
                        && active.peer == peer
                        && !active.scheduled
                        && active.id == payload
                    {
                        active.cancel.send_replace(true);
                    }
                    encode(&receipt)?
                }
                _ => return Err(Error::Denied),
            }
        }
    };
    // The response may have awaited a hardware observation or GPU acquisition.
    shared.lock()?.store.linked_peer(id)?;
    Ok(reply)
}

/// Process-local responses only, without per-device labels or request content.
#[derive(Serialize, Default)]
pub(super) struct PathTotals {
    direct_submit: u64,
    direct_get: u64,
    relay_submit: u64,
    relay_get: u64,
    adaptive_submit: u64,
    adaptive_get: u64,
}
#[derive(Clone, Copy)]
enum Transport {
    Direct,
    Relay,
    Adaptive,
}
async fn dispatch(
    shared: Shared,
    id: String,
    op: Operation,
    payload: String,
    path: Transport,
) -> Reply {
    let result = perform(shared.clone(), &id, op, payload).await;
    if result.is_ok()
        && let Ok(mut n) = shared.lock()
    {
        let t = &mut n.network_totals;
        let counter = match (op, path) {
            (Operation::Submit, Transport::Adaptive) => Some(&mut t.adaptive_submit),
            (Operation::Get, Transport::Adaptive) => Some(&mut t.adaptive_get),
            (Operation::Submit, Transport::Direct) => Some(&mut t.direct_submit),
            (Operation::Submit, Transport::Relay) => Some(&mut t.relay_submit),
            (Operation::Get, Transport::Direct) => Some(&mut t.direct_get),
            (Operation::Get, Transport::Relay) => Some(&mut t.relay_get),
            _ => None,
        };
        if let Some(c) = counter {
            *c = c.saturating_add(1);
        }
    }
    match result {
        Ok(payload) => Reply::Ok { payload },
        Err(Error::Denied | Error::Config) => Reply::Rejected {
            reason: Refusal::Denied,
        },
        Err(Error::Busy) => Reply::Rejected {
            reason: Refusal::Busy,
        },
        Err(Error::Conflict) => Reply::Rejected {
            reason: Refusal::Stale,
        },
        Err(_) => Reply::Unknown,
    }
}

fn check(shared: &Shared, id: &str) -> Result<()> {
    let n = shared.lock()?;
    Principal::Network(id.into()).peer(&n)?;
    Ok(())
}

type PortRequest = tokio::sync::oneshot::Sender<u16>;

// No UDP socket until an authenticated caller asks for the approved path.
// Discovery is relayed. It cannot issue a model command or select an IP.
// The two transports always use the same identity and online permit store.
async fn direct_session(
    shared: Shared,
    link: &Enrollment,
    authority: &Network,
    dest: Destination,
    presence: String,
    mut requests: tokio::sync::mpsc::Receiver<PortRequest>,
) -> Result<()> {
    let route = link.route.as_ref().ok_or(Error::Config)?;
    let Some(DirectPair { caller, node }) = route.direct else {
        return std::future::pending().await;
    };
    if !route.valid(&link.registration, &link.node) {
        return Err(Error::Denied);
    }
    let id = &link.registration.request_id;
    while let Some(reply) = requests.recv().await {
        check(&shared, id)?;
        let key = shared.lock()?.store.link_key(id)?;
        let Ok(data) = Network::private_direct(key, Role::Node, node, caller).await else {
            // A changed or unavailable interface must not take down the relay.
            drop(reply);
            continue;
        };
        let port = match data.direct_sockets().as_slice() {
            [std::net::SocketAddr::V4(a)] if *a.ip() == node && a.port() >= 1024 => a.port(),
            _ => return Err(Error::Config),
        };
        check(&shared, id)?;
        if reply.send(port).is_ok() {
            let marker = id.clone();
            let state = shared.clone();
            let serving = authority.serve_node_over(
                &data,
                dest.clone(),
                route.binding.clone(),
                presence.clone(),
                move |op, payload| {
                    dispatch(
                        state.clone(),
                        marker.clone(),
                        op,
                        payload,
                        Transport::Direct,
                    )
                },
            );
            tokio::pin!(serving);
            loop {
                tokio::select! {
                    _=&mut serving=>break,
                    _=tokio::time::sleep(Duration::from_secs(60))=>break,
                    request=requests.recv()=>{
                        let Some(reply)=request else {break};
                        check(&shared,id)?;
                        let _=reply.send(port);
                    }
                }
            }
        }
        data.close().await;
    }
    Err(Error::Busy)
}

async fn session(shared: Shared, e: Enrollment) -> Result<()> {
    use orange_network::Error as TransportError;
    let id = e.registration.request_id.clone();
    let route = e.route.clone().ok_or(Error::Config)?;
    if !route.valid(&e.registration, &e.node) {
        return Err(Error::Denied);
    }
    let key = shared.lock()?.store.link_key(&id)?;
    if key.public().to_string() != e.node {
        return Err(Error::Denied);
    }
    let dest = Destination::relayed(&route.coordinator, &route.relay).map_err(|_| Error::Config)?;
    let (network, path) = match route.adaptive.as_ref().filter(|_| e.state != "revoking") {
        Some(pair) => (
            Network::adaptive(
                key,
                Role::Node,
                &route.relay,
                pair.node,
                &route.coordinator,
                &route.binding.caller,
            )
            .await,
            Transport::Adaptive,
        ),
        None => (
            Network::relay_only(key, Role::Node, &route.relay).await,
            Transport::Relay,
        ),
    };
    let network = network.map_err(|_| Error::Busy)?;
    let b = route.binding;
    let control = |op| network.control(&dest, op);
    let result = async {
        if e.state == "revoking" {
            if matches!(
                control(Control::Revoke { binding: b.clone() }).await,
                Ok(Decision::Revoked) | Err(TransportError::Rejected(Refusal::Stale))
            ) {
                shared.lock()?.store.end_link(&id, true)?;
                return Ok(());
            }
            return Err(Error::Busy);
        }
        if e.state == "approved" {
            let current = shared
                .lock()?
                .store
                .registration(&e.registration.peer, &id, now()?)?;
            if current.state != "approved" {
                return Err(Error::Denied);
            }
            match control(Control::Approve { binding: b.clone() }).await {
                Ok(Decision::Ready) => {}
                Ok(Decision::Pending) => {
                    // A live approval window is bounded by its own expiry.
                    shared.lock()?.store.dial_succeeded(&id)?;
                    return Ok(());
                }
                Err(TransportError::Rejected(Refusal::Stale)) => {
                    shared.lock()?.store.end_link(&id, true)?;
                    return Ok(());
                }
                _ => return Err(Error::Busy),
            }
        }
        let presence = match control(Control::Open { binding: b.clone() }).await {
            Ok(Decision::Present { presence, .. }) => presence,
            Err(TransportError::Rejected(Refusal::Stale)) => {
                shared.lock()?.store.end_link(&id, true)?;
                return Ok(());
            }
            _ => return Err(Error::Busy),
        };
        shared.lock()?.store.acknowledge_link(&id, now()?)?;
        let state = shared.clone();
        let marker = id.clone();
        let (tx, rx) = tokio::sync::mpsc::channel::<PortRequest>(2);
        let allow_direct = route.direct.is_some();
        let direct = direct_session(
            shared.clone(),
            &e,
            &network,
            dest.clone(),
            presence.clone(),
            rx,
        );
        tokio::pin!(direct);
        let serve = network.serve_node(
            dest.clone(),
            b.clone(),
            presence.clone(),
            move |op, payload| {
                let (state, marker, tx) = (state.clone(), marker.clone(), tx.clone());
                async move {
                    if op == Operation::Describe && payload == DIRECT_PORT {
                        if !allow_direct || check(&state, &marker).is_err() {
                            return Reply::Rejected {
                                reason: Refusal::Denied,
                            };
                        }
                        let (reply, request) = tokio::sync::oneshot::channel();
                        if tx.try_send(reply).is_ok()
                            && let Ok(Ok(port)) =
                                tokio::time::timeout(Duration::from_secs(3), request).await
                            && check(&state, &marker).is_ok()
                        {
                            return Reply::Ok {
                                payload: port.to_string(),
                            };
                        }
                        return Reply::Rejected {
                            reason: Refusal::Busy,
                        };
                    }
                    dispatch(state, marker, op, payload, path).await
                }
            },
        );
        tokio::pin!(serve);
        let mut sequence = 0;
        let mut interval = tokio::time::interval(Duration::from_secs(12));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        interval.tick().await;
        loop {
            tokio::select! {
                r=&mut serve=>return r.map_err(|_|Error::Busy),
                r=&mut direct=>return r,
                _=tokio::time::sleep(Duration::from_millis(500))=>check(&shared,&id)?,
                _=interval.tick()=>{
                    check(&shared,&id)?;
                    sequence+=1;
                    let renew=Control::Renew{binding:b.clone(),presence:presence.clone(),sequence};
                    match control(renew).await{
                        Ok(Decision::Present{presence:current,..}) if current==presence=>{
                            if sequence==1 {shared.lock()?.store.dial_succeeded(&id)?;}
                        },
                        Err(TransportError::Rejected(Refusal::Stale))=>return Err(Error::Denied),
                        _=>return Err(Error::Busy),
                    }
                }
            }
        }
    }
    .await;
    network.close().await;
    result
}

pub(super) async fn supervise(shared: Shared) {
    let mut active = std::collections::HashSet::new();
    // Dropping a JoinSet aborts outstanding endpoints as well as the
    // supervisor. Do not leave detached reconnection loops on shutdown.
    let mut tasks = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            Some(done)=tasks.join_next(),if !tasks.is_empty()=>{
                let Ok(id)=done else{return};
                active.remove(&id);
                continue;
            }
            _=tokio::time::sleep(Duration::from_secs(2))=>{}
        }
        let links = {
            let Ok(mut n) = shared.lock() else { return };
            if n.closing {
                break;
            }
            if !n.monitor_links {
                continue;
            }
            let Ok(rows) = now().and_then(|t| n.store.links(t)) else {
                continue;
            };
            n.monitor_links = rows.iter().any(|r| r.route.is_some());
            let Ok(at) = now() else { continue };
            rows.into_iter()
                .filter(|link| {
                    let id = &link.registration.request_id;
                    link.route.is_some()
                        && !active.contains(id)
                        && matches!(n.store.begin_dial(id, at), Ok(true))
                })
                .collect::<Vec<_>>()
        };
        for link in links {
            let id = link.registration.request_id.clone();
            active.insert(id.clone());
            let state = shared.clone();
            tasks.spawn(async move {
                // Failed attempts remain in the journal. No reconnect path
                // sends a model request or restores an expired approval.
                let _ = session(state, link).await;
                id
            });
        }
    }
}
