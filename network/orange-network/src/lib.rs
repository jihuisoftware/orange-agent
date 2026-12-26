//! Authenticated, bounded, one-operation streams for personal devices.
//! No public discovery service or relay preset. Adaptive paths require an explicit grant.
pub use iroh::SecretKey;
use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayMode, RelayUrl,
    endpoint::{
        AfterHandshakeOutcome, BeforeConnectOutcome, Connection, EndpointHooks, PortmapperConfig,
        presets,
    },
};
pub use orange_network_protocol as protocol;
use protocol::{Binding, Call, Control, Decision, Operation, Refusal, Reply};
use serde::{Serialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use std::{
    net::{Ipv4Addr, SocketAddr},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::time::timeout;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("invalid transport settings or message")]
    Invalid,
    #[error("connection unavailable")]
    Unavailable,
    #[error("operation outcome unknown; query the original operation")]
    Unknown,
    #[error("request rejected: {0}")]
    Rejected(#[from] Refusal),
}
pub type Result<T> = std::result::Result<T, Error>;
fn invalid<T>(_: T) -> Error {
    Error::Invalid
}
fn offline<T>(_: T) -> Error {
    Error::Unavailable
}
fn unknown<T>(_: T) -> Error {
    Error::Unknown
}
const CONNECT: Duration = Duration::from_secs(8);
const CONTROL_TIMEOUT: Duration = Duration::from_secs(12);
const CALL_TIMEOUT: Duration = Duration::from_secs(25);

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Role {
    Caller,
    Node,
    Coordinator,
}
impl Role {
    fn alpn(self) -> Vec<Vec<u8>> {
        match self {
            Self::Caller => vec![],
            Self::Coordinator => vec![protocol::CONTROL.to_vec()],
            Self::Node => vec![protocol::PRIVATE.to_vec()],
        }
    }
}

#[derive(Clone, Debug)]
pub struct Destination(EndpointAddr);

pub fn identity(id: &str) -> Result<EndpointId> {
    if !protocol::hex_digest(id) {
        return Err(Error::Invalid);
    }
    id.parse().map_err(invalid)
}
/// Canonical, versioned statement for a permanent withdrawal. The signed
/// fields come from a single binding, never from a challenge supplied by a peer.
/// This is not an inference permit and grants no network access.
pub fn withdrawal_statement(coordinator: &str, binding: &Binding) -> Result<Vec<u8>> {
    if !binding.valid() || coordinator == binding.caller || coordinator == binding.node {
        return Err(Error::Invalid);
    }
    identity(coordinator)?;
    identity(&binding.caller)?;
    identity(&binding.node)?;
    Ok(format!(
        "orange/network/withdrawal/v1\n{}\n{}\n{}\n{}\n{}\n",
        coordinator, binding.id, binding.caller, binding.node, binding.epoch
    )
    .into_bytes())
}

/// Only the original, approved coordinator key is trusted. Receipts carry
/// no endpoint IDs or addresses. Verification also works after relay shutdown.
pub fn verify_withdrawal(coordinator: &str, binding: &Binding, receipt: &str) -> Result<()> {
    let raw = receipt.strip_prefix("ow1.").ok_or(Error::Invalid)?;
    if raw.len() != 128
        || !raw
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
    {
        return Err(Error::Invalid);
    }
    let mut bytes = [0u8; 64];
    hex::decode_to_slice(raw, &mut bytes).map_err(invalid)?;
    let statement = withdrawal_statement(coordinator, binding)?;
    identity(coordinator)?
        .verify(&statement, &iroh::Signature::from_bytes(&bytes))
        .map_err(invalid)
}

fn private_ip(ip: Ipv4Addr) -> bool {
    ip == Ipv4Addr::LOCALHOST || (ip.is_private() && !matches!(ip.octets()[3], 0 | 255))
}
fn relay_url(url: &str) -> Result<RelayUrl> {
    if url.len() > 512 {
        return Err(Error::Invalid);
    }
    let r: RelayUrl = url.parse().map_err(invalid)?;
    if r.host_str().is_none()
        || r.port() == Some(0)
        || r.query().is_some()
        || r.fragment().is_some()
        || r.path() != "/"
        || !r.username().is_empty()
        || r.password().is_some()
        || !(r.scheme() == "https" || (r.scheme() == "http" && r.host_str() == Some("127.0.0.1")))
    {
        return Err(Error::Invalid);
    }
    Ok(r)
}
impl Destination {
    /// Operator-provisioned direct candidate. Never derive this from model
    /// input, a redirect, an unauthenticated beacon or a public listing.
    pub fn direct(id: &str, addr: std::net::SocketAddrV4) -> Result<Self> {
        if !private_ip(*addr.ip()) || addr.port() < 1024 {
            return Err(Error::Invalid);
        }
        Ok(Self(
            EndpointAddr::new(identity(id)?).with_ip_addr(addr.into()),
        ))
    }
    pub fn relayed(id: &str, relay: &str) -> Result<Self> {
        Ok(Self(
            EndpointAddr::new(identity(id)?).with_relay_url(relay_url(relay)?),
        ))
    }
    pub fn id(&self) -> String {
        self.0.id.to_string()
    }
}

// Reuse only an idle, successfully completed transport. The permit and
// the caller's message never enter this cache. Concurrent calls cannot
// share a checked-out connection, so no lock is held during IO.
const MAX_IDLE: usize = 2;
const REUSE_FOR: Duration = Duration::from_secs(8);
const ACCEPT_IDLE: Duration = Duration::from_secs(18);
struct Idle {
    peer: EndpointAddr,
    connection: Connection,
    completed: usize,
    since: Instant,
}
impl Idle {
    fn alive(&self) -> bool {
        self.since.elapsed() < REUSE_FOR && self.connection.close_reason().is_none()
    }
}

/// Bind candidate exchange to the single reviewed peer. Only the pinned
/// coordinator may service control calls. No user-chosen candidate addresses.
#[derive(Clone, Copy, Debug)]
struct Adaptive {
    peer: EndpointId,
    coordinator: EndpointId,
    local_lab: bool,
}
impl Adaptive {
    fn allows(&self, id: EndpointId, alpn: &[u8]) -> bool {
        (id == self.peer && alpn == protocol::PRIVATE)
            || (id == self.coordinator && alpn == protocol::CONTROL)
    }
}
impl EndpointHooks for Adaptive {
    async fn before_connect<'a>(
        &'a self,
        addr: &'a EndpointAddr,
        alpn: &'a [u8],
    ) -> BeforeConnectOutcome {
        if self.allows(addr.id, alpn) {
            BeforeConnectOutcome::Accept
        } else {
            BeforeConnectOutcome::Reject
        }
    }
    async fn after_handshake<'a>(&'a self, conn: &'a Connection) -> AfterHandshakeOutcome {
        if self.allows(conn.remote_id(), conn.alpn()) {
            AfterHandshakeOutcome::Accept
        } else {
            AfterHandshakeOutcome::Reject {
                error_code: 1u32.into(),
                reason: vec![],
            }
        }
    }
}

#[derive(Clone)]
pub struct Network {
    endpoint: Endpoint,
    idle: Arc<Mutex<Vec<Idle>>>,
    role: Role,
    relay: Option<RelayUrl>,
    approved_peer: Option<Ipv4Addr>,
    adaptive: Option<Adaptive>,
}
impl Network {
    /// Only the configured relay is allowed; there are no direct IP transports.
    pub async fn relay_only(key: SecretKey, role: Role, url: &str) -> Result<Self> {
        let relay = relay_url(url)?;
        let builder = Endpoint::builder(presets::Minimal)
            .clear_address_lookup()
            .clear_ip_transports()
            .relay_mode(RelayMode::custom([relay.clone()]))
            .secret_key(key)
            .alpns(role.alpn());
        let endpoint = timeout(CONNECT, builder.bind())
            .await
            .map_err(offline)?
            .map_err(offline)?;
        if timeout(CONNECT, endpoint.online()).await.is_err()
            || !endpoint.bound_sockets().is_empty()
        {
            endpoint.close().await;
            return Err(Error::Unavailable);
        }
        Ok(Self {
            endpoint,
            idle: Default::default(),
            role,
            relay: Some(relay),
            approved_peer: None,
            adaptive: None,
        })
    }
    /// Opt-in QUIC migration on the same authenticated connection. The
    /// designated relay provides rendezvous, not permission to resend an RPC.
    pub async fn adaptive(
        key: SecretKey,
        role: Role,
        url: &str,
        bind: Ipv4Addr,
        coordinator: &str,
        peer: &str,
    ) -> Result<Self> {
        let policy = Adaptive {
            coordinator: identity(coordinator)?,
            peer: identity(peer)?,
            local_lab: bind.is_loopback(),
        };
        let relay = relay_url(url)?;
        if role == Role::Coordinator
            || !private_ip(bind)
            || [policy.peer, policy.coordinator].contains(&key.public())
            || policy.peer == policy.coordinator
            || (relay.scheme() == "http" && !policy.local_lab)
        {
            return Err(Error::Invalid);
        }
        let builder = Endpoint::builder(presets::Minimal)
            .clear_address_lookup()
            .clear_ip_transports()
            .bind_addr((bind, 0))
            .map_err(invalid)?
            .portmapper_config(PortmapperConfig::Disabled)
            .relay_mode(RelayMode::custom([relay.clone()]))
            .hooks(policy)
            .secret_key(key)
            .alpns(role.alpn());
        let endpoint = timeout(CONNECT, builder.bind())
            .await
            .map_err(offline)?
            .map_err(offline)?;
        if !matches!(endpoint.bound_sockets().as_slice(),[SocketAddr::V4(addr)] if *addr.ip()==bind && addr.port()>=1024)
            || timeout(CONNECT, endpoint.online()).await.is_err()
        {
            endpoint.close().await;
            return Err(Error::Unavailable);
        }
        Ok(Self {
            endpoint,
            idle: Default::default(),
            role,
            relay: Some(relay),
            approved_peer: None,
            adaptive: Some(policy),
        })
    }
    fn path_scope(&self) -> &'static str {
        if self.adaptive.is_some() {
            "adaptive-v1"
        } else if self.relay.is_some() {
            "relay"
        } else {
            "direct"
        }
    }

    /// Separate direct baseline. Never binds a wildcard or advertises LAN addresses.
    pub async fn local_direct(key: SecretKey, role: Role) -> Result<Self> {
        Self::private_direct(key, role, Ipv4Addr::LOCALHOST, Ipv4Addr::LOCALHOST).await
    }

    /// Opt-in direct transport, bound to a single interface and intended
    /// peer. An independently configured relay-only endpoint stays IP-free.
    pub async fn private_direct(
        key: SecretKey,
        role: Role,
        bind: Ipv4Addr,
        peer: Ipv4Addr,
    ) -> Result<Self> {
        if !private_ip(bind) || !private_ip(peer) || bind.is_loopback() != peer.is_loopback() {
            return Err(Error::Invalid);
        }
        let endpoint = Endpoint::builder(presets::Minimal)
            .clear_address_lookup()
            .clear_ip_transports()
            .relay_mode(RelayMode::Disabled)
            .bind_addr((bind, 0))
            .map_err(invalid)?
            .secret_key(key)
            .alpns(role.alpn())
            .bind()
            .await
            .map_err(offline)?;
        if !matches!(endpoint.bound_sockets().as_slice(),[SocketAddr::V4(addr)] if *addr.ip()==bind && addr.port()>=1024)
        {
            endpoint.close().await;
            return Err(Error::Invalid);
        }
        Ok(Self {
            endpoint,
            idle: Default::default(),
            role,
            relay: None,
            approved_peer: Some(peer),
            adaptive: None,
        })
    }
    pub fn id(&self) -> String {
        self.endpoint.id().to_string()
    }
    pub fn destination(&self) -> Result<Destination> {
        let addr = EndpointAddr::new(self.endpoint.id());
        if let Some(relay) = &self.relay {
            return Ok(Destination(addr.with_relay_url(relay.clone())));
        }
        let ip = self
            .endpoint
            .bound_sockets()
            .into_iter()
            .find(|s| matches!(s,SocketAddr::V4(addr) if private_ip(*addr.ip())))
            .ok_or(Error::Unavailable)?;
        Ok(Destination(addr.with_ip_addr(ip)))
    }
    pub async fn close(&self) {
        if let Ok(mut cache) = self.idle.lock() {
            cache.clear();
        }
        self.endpoint.close().await;
    }
    pub fn direct_sockets(&self) -> Vec<SocketAddr> {
        self.endpoint.bound_sockets()
    }

    /// Observe an existing authenticated connection, without initiating
    /// discovery or opening a stream. The path may change between calls.
    pub fn selected_data_path(&self) -> Option<&'static str> {
        let cache = self.idle.lock().ok()?;
        let item = cache
            .iter()
            .find(|v| v.alive() && v.connection.alpn() == protocol::PRIVATE)?;
        self.check_path(&item.connection).ok()?;
        let paths = item.connection.paths();
        let active = paths.iter().find(|p| p.is_selected())?;
        Some(if active.is_relay() { "relay" } else { "direct" })
    }

    fn check_path(&self, conn: &Connection) -> Result<()> {
        let paths = conn.paths();
        if paths.is_empty() {
            return Err(Error::Invalid);
        }
        for path in paths.iter() {
            let permitted = match path.remote_addr() {
                iroh::TransportAddr::Relay(url) => self.relay.as_ref() == Some(url),
                iroh::TransportAddr::Ip(SocketAddr::V4(addr)) => match self.adaptive {
                    Some(policy) => {
                        conn.remote_id() == policy.peer
                            && addr.ip().is_loopback() == policy.local_lab
                            && !addr.ip().is_multicast()
                            && !addr.ip().is_broadcast()
                            && !addr.ip().is_unspecified()
                            && !addr.ip().is_link_local()
                            && addr.port() != 0
                    }
                    None => self.relay.is_none() && self.approved_peer == Some(*addr.ip()),
                },
                _ => false,
            };
            if !permitted {
                return Err(Error::Invalid);
            }
        }
        Ok(())
    }
    async fn rpc<A: Serialize, B: DeserializeOwned>(
        &self,
        to: &Destination,
        alpn: &'static [u8],
        request: &A,
        cap: usize,
        limit: usize,
    ) -> Result<B> {
        if to.0.relay_urls().next() != self.relay.as_ref()
            || (self.relay.is_some() && to.0.ip_addrs().next().is_some())
            || (self.relay.is_none()
                && !matches!(to.0.ip_addrs().next(),Some(SocketAddr::V4(addr)) if self.approved_peer==Some(*addr.ip())))
        {
            return Err(Error::Invalid);
        }
        let bytes = serde_json::to_vec(request).map_err(invalid)?;
        if bytes.len() > cap {
            return Err(Error::Invalid);
        }
        let cached = {
            let mut cache = self.idle.lock().map_err(offline)?;
            cache.retain(Idle::alive);
            cache
                .iter()
                .position(|v| v.peer == to.0 && v.connection.alpn() == alpn)
                .map(|i| cache.swap_remove(i))
        };
        let (conn, completed) = if let Some(idle) = cached {
            (idle.connection, idle.completed)
        } else {
            let conn = timeout(CONNECT, self.endpoint.connect(to.0.clone(), alpn))
                .await
                .map_err(offline)?
                .map_err(offline)?;
            (conn, 0)
        };
        if conn.remote_id() != to.0.id || conn.alpn() != alpn {
            return Err(Error::Invalid);
        }
        self.check_path(&conn)?;
        let (mut send, mut recv) = conn.open_bi().await.map_err(offline)?;
        // No retry after the first write. A reply lost in transit is ambiguous.
        send.write_all(&bytes).await.map_err(unknown)?;
        send.finish().map_err(unknown)?;
        let raw = recv.read_to_end(limit).await.map_err(unknown)?;
        self.check_path(&conn).map_err(unknown)?;
        let result = serde_json::from_slice(&raw).map_err(unknown)?;
        if completed + 1 < protocol::STREAMS_PER_CONNECTION
            && conn.close_reason().is_none()
            && let Ok(mut cache) = self.idle.lock()
        {
            cache.retain(|idle| {
                idle.alive() && !(idle.peer == to.0 && idle.connection.alpn() == alpn)
            });
            if cache.len() >= MAX_IDLE {
                cache.remove(0);
            }
            cache.push(Idle {
                peer: to.0.clone(),
                connection: conn,
                completed: completed + 1,
                since: Instant::now(),
            });
        }
        Ok(result)
    }
    pub async fn control(&self, to: &Destination, op: Control) -> Result<Decision> {
        let reply = timeout(
            CONTROL_TIMEOUT,
            self.rpc(
                to,
                protocol::CONTROL,
                &op,
                protocol::MAX_CONTROL,
                protocol::MAX_CONTROL,
            ),
        )
        .await
        .map_err(unknown)??;
        match reply {
            Decision::Rejected { reason } => Err(reason.into()),
            other => Ok(other),
        }
    }
    pub async fn request(
        &self,
        coordinator: &Destination,
        node: &Destination,
        binding: &Binding,
        operation: Operation,
        payload: String,
    ) -> Result<String> {
        self.request_over(self, coordinator, node, binding, operation, payload)
            .await
    }

    /// Control-plane rendezvous remains on this endpoint. Select one data
    /// transport before issuing the permit. No automatic retry or fallback.
    pub async fn request_over(
        &self,
        data: &Network,
        coordinator: &Destination,
        node: &Destination,
        binding: &Binding,
        operation: Operation,
        payload: String,
    ) -> Result<String> {
        if self.role != Role::Caller
            || data.role != Role::Caller
            || data.id() != self.id()
            || self.id() != binding.caller
            || node.id() != binding.node
            || !binding.valid()
            || coordinator.id() == binding.node
            || coordinator.id() == binding.caller
            || payload.len() > protocol::MAX_REQUEST / 2
        {
            return Err(Error::Invalid);
        }
        let nonce = protocol::new_id();
        let request_hash = commitment(operation, &nonce, &payload, data.path_scope())?;
        let Decision::Located { permit } = self
            .control(
                coordinator,
                Control::Locate {
                    binding: binding.clone(),
                    operation,
                    request_hash: request_hash.clone(),
                },
            )
            .await?
        else {
            return Err(Error::Invalid);
        };
        if permit.binding != *binding
            || permit.operation != operation
            || permit.request_hash != request_hash
            || !protocol::valid_id(&permit.id)
        {
            return Err(Error::Invalid);
        }
        let call = Call {
            permit,
            nonce,
            payload,
        };
        let reply = timeout(
            CALL_TIMEOUT,
            data.rpc(
                node,
                protocol::PRIVATE,
                &call,
                protocol::MAX_REQUEST,
                protocol::MAX_REPLY,
            ),
        )
        .await
        .map_err(unknown)??;
        match reply {
            Reply::Ok { payload } => Ok(payload),
            Reply::Rejected { reason } => Err(reason.into()),
            Reply::Unknown => Err(Error::Unknown),
        }
    }

    /// The handler receives the authenticated peer, not an identity supplied
    /// inside the JSON. Each stream has a fresh request and bounded deadline.
    pub async fn serve_control<F, Fut>(&self, handler: F) -> Result<()>
    where
        F: Fn(String, Control) -> Fut + Clone + Send + Sync + 'static,
        Fut: Future<Output = Decision> + Send,
    {
        if self.role != Role::Coordinator {
            return Err(Error::Invalid);
        }
        self.serve(
            protocol::CONTROL,
            protocol::MAX_CONTROL,
            protocol::MAX_CONTROL,
            handler,
        )
        .await
    }

    pub async fn serve_node<F, Fut>(
        &self,
        coordinator: Destination,
        binding: Binding,
        presence: String,
        handler: F,
    ) -> Result<()>
    where
        F: Fn(Operation, String) -> Fut + Clone + Send + Sync + 'static,
        Fut: Future<Output = Reply> + Send,
    {
        self.serve_node_over(self, coordinator, binding, presence, handler)
            .await
    }

    /// A node may accept the same authenticated binding over separate
    /// transports. Every claim, including direct traffic, requires the
    /// original online authority and the same durable one-use permit table.
    pub async fn serve_node_over<F, Fut>(
        &self,
        data: &Network,
        coordinator: Destination,
        binding: Binding,
        presence: String,
        handler: F,
    ) -> Result<()>
    where
        F: Fn(Operation, String) -> Fut + Clone + Send + Sync + 'static,
        Fut: Future<Output = Reply> + Send,
    {
        if self.role != Role::Node
            || data.role != Role::Node
            || data.id() != self.id()
            || !binding.valid()
            || self.id() != binding.node
            || !protocol::valid_id(&presence)
        {
            return Err(Error::Invalid);
        }
        let this = self.clone();
        let path_scope = data.path_scope();
        data.serve(
            protocol::PRIVATE,
            protocol::MAX_REQUEST,
            protocol::MAX_REPLY,
            move |peer, call: Call| {
                let (this, coordinator, binding, presence, handler) = (
                    this.clone(),
                    coordinator.clone(),
                    binding.clone(),
                    presence.clone(),
                    handler.clone(),
                );
                async move {
                    let p = call.permit;
                    if peer != binding.caller
                        || p.binding != binding
                        || p.presence != presence
                        || !protocol::valid_id(&call.nonce)
                        || commitment(p.operation, &call.nonce, &call.payload, path_scope)
                            .ok()
                            .as_ref()
                            != Some(&p.request_hash)
                    {
                        return Reply::Rejected {
                            reason: Refusal::Denied,
                        };
                    }
                    let op = p.operation;
                    match this
                        .control(&coordinator, Control::Claim { permit: p })
                        .await
                    {
                        Ok(Decision::Granted) => handler(op, call.payload).await,
                        Err(Error::Rejected(reason)) => Reply::Rejected { reason },
                        _ => Reply::Rejected {
                            reason: Refusal::Unavailable,
                        },
                    }
                }
            },
        )
        .await
    }

    async fn serve<A, B, F, Fut>(
        &self,
        alpn: &'static [u8],
        cap: usize,
        limit: usize,
        handler: F,
    ) -> Result<()>
    where
        A: DeserializeOwned + Send + 'static,
        B: Serialize + Send + 'static,
        F: Fn(String, A) -> Fut + Clone + Send + Sync + 'static,
        Fut: Future<Output = B> + Send,
    {
        let mut sessions = tokio::task::JoinSet::new();
        loop {
            tokio::select! {
                biased;
                Some(done)=sessions.join_next(),if !sessions.is_empty()=>{done.map_err(offline)?;}
                next=self.endpoint.accept()=>{
                    let Some(next)=next else{break};
                    if sessions.len()>=32{next.refuse();continue;}
                    let service=handler.clone();
                    let this=self.clone();
                    sessions.spawn(async move {
                        // A malformed stream closes only this connection.
                        let _ = this.respond(next,alpn,cap,limit,service).await;
                    });
                }
            }
        }
        Ok(())
    }
    async fn respond<A, B, F, Fut>(
        &self,
        next: iroh::endpoint::Incoming,
        alpn: &[u8],
        cap: usize,
        limit: usize,
        service: F,
    ) -> Result<()>
    where
        A: DeserializeOwned,
        B: Serialize,
        F: Fn(String, A) -> Fut,
        Fut: Future<Output = B>,
    {
        let conn = timeout(CONNECT, next)
            .await
            .map_err(offline)?
            .map_err(offline)?;
        if conn.alpn() != alpn {
            return Err(Error::Invalid);
        }
        let peer = conn.remote_id().to_string();
        for _ in 0..protocol::STREAMS_PER_CONNECTION {
            self.check_path(&conn)?;
            let (mut send, mut recv) = timeout(ACCEPT_IDLE, conn.accept_bi())
                .await
                .map_err(offline)?
                .map_err(offline)?;
            timeout(CALL_TIMEOUT, async {
                let raw = recv.read_to_end(cap).await.map_err(invalid)?;
                self.check_path(&conn)?;
                let message = serde_json::from_slice(&raw).map_err(invalid)?;
                // The service repeats binding, presence and one-use checks
                // on every stream, including previously authenticated peers.
                let answer = service(peer.clone(), message).await;
                let response = serde_json::to_vec(&answer).map_err(invalid)?;
                if response.len() > limit {
                    return Err(Error::Invalid);
                }
                self.check_path(&conn)?;
                send.write_all(&response).await.map_err(offline)?;
                send.finish().map_err(offline)?;
                send.stopped().await.map_err(offline)?;
                Ok::<_, Error>(())
            })
            .await
            .map_err(offline)??;
        }
        Ok(())
    }
}

fn commitment(op: Operation, nonce: &str, payload: &str, scope: &str) -> Result<String> {
    Ok(hex::encode(Sha256::digest(
        serde_json::to_vec(&(protocol::PRIVATE, scope, nonce, op, payload)).map_err(invalid)?,
    )))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn no_public_or_unspecified_direct_path_and_no_exchangeable_permits() {
        let key = SecretKey::generate().public().to_string();
        for addr in [
            "0.0.0.0:10001",
            "8.8.8.8:5200",
            "10.0.0.255:1025",
            "127.0.0.1:443",
            "169.254.1.1:9000",
        ] {
            assert!(Destination::direct(&key, addr.parse().expect("test address")).is_err());
        }
        assert_ne!(
            commitment(Operation::Describe, "test", "hello", "relay").expect("relay"),
            commitment(Operation::Describe, "test", "hello", "direct").expect("direct")
        );
    }
    #[tokio::test]
    async fn adaptive_rejects_unapproved_identities_and_interfaces_before_binding() {
        let key = SecretKey::generate();
        let c = SecretKey::generate().public();
        let n = SecretKey::generate().public();
        let grant = Adaptive {
            peer: n,
            coordinator: c,
            local_lab: true,
        };
        assert!(grant.allows(n, protocol::PRIVATE));
        assert!(!grant.allows(n, protocol::CONTROL));
        assert!(!grant.allows(c, protocol::PRIVATE));
        assert!(!grant.allows(key.public(), protocol::PRIVATE));
        for (bind, peer) in [
            (Ipv4Addr::UNSPECIFIED, n),
            (Ipv4Addr::LOCALHOST, c),
            (Ipv4Addr::LOCALHOST, key.public()),
            (Ipv4Addr::new(192, 168, 1, 5), n),
        ] {
            assert!(matches!(
                Network::adaptive(
                    key.clone(),
                    Role::Caller,
                    "http://127.0.0.1:12345/",
                    bind,
                    &c.to_string(),
                    &peer.to_string()
                )
                .await,
                Err(Error::Invalid)
            ));
        }
    }

    #[test]
    fn adaptive_permits_are_scoped_to_a_different_transport() {
        let hash = |scope| commitment(Operation::Submit, "unique", "test", scope).unwrap();
        assert_ne!(hash("adaptive-v1"), hash("direct"));
        assert_ne!(hash("adaptive-v1"), hash("relay"));
    }
    #[test]
    fn no_insecure_remote_or_embedded_credentials() {
        for url in [
            "http://10.0.0.3:443/",
            "ws://127.0.0.1:9000/",
            "https://client:pass@example.invalid/",
            "https://example.invalid/path",
            "https://example.invalid/?token=secret",
            "https://example.invalid/#extra",
        ] {
            assert!(relay_url(url).is_err(), "{url}");
        }
        assert!(relay_url("https://relay.example.invalid/").is_ok());
        assert!(relay_url("http://127.0.0.1:1234/").is_ok());
    }
}
