//! One short-lived, isolated relay per personal binding. Only loopback
//! ingress is permitted. There is no caller-supplied forwarding target.
mod traffic;
pub use traffic::{Allowance, BLOCK_BYTES, DEFAULT_BYTES, Traffic};

use iroh::EndpointId;
use iroh_relay::{
    KeyCache,
    server::{Access, AccessControl, ClientRateLimit, ClientRequest, ConnectionId, RelayService},
};
use std::{
    collections::{BTreeSet, HashMap, HashSet},
    net::{Ipv4Addr, SocketAddr},
    num::NonZeroU32,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    net::{TcpListener, TcpStream},
    task::JoinSet,
    time::timeout,
};

const MAX_SOCKETS: usize = 12;
const MAX_PER_ENDPOINT: usize = 2;
const MAX_OPENS_PER_SECOND: u32 = 32;
const HANDSHAKE: Duration = Duration::from_secs(8);

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("expected three distinct approved endpoint IDs and a bounded lifetime")]
    Invalid,
    #[error("relay unavailable")]
    Unavailable,
    #[error("relay traffic allowance exhausted")]
    Exhausted,
    #[error("relay authority confirmed this binding was withdrawn")]
    Withdrawn,
    #[error("connection closed")]
    Disconnected,
}

#[derive(Debug)]
struct PrivateGroup {
    endpoints: BTreeSet<String>,
    expires: Instant,
    admitted: Mutex<HashMap<EndpointId, HashSet<ConnectionId>>>,
    denied: AtomicU64,
}
impl AccessControl for PrivateGroup {
    async fn on_connect(&self, request: &ClientRequest) -> Access {
        let id = request.endpoint_id();
        if Instant::now() < self.expires
            && self.endpoints.contains(&id.to_string())
            && let Ok(mut active) = self.admitted.lock()
        {
            let entries = active.entry(id).or_default();
            if entries.len() < MAX_PER_ENDPOINT && entries.insert(request.connection_id()) {
                return Access::Allow;
            }
        }
        self.denied.fetch_add(1, Ordering::Relaxed);
        Access::Deny { reason: None }
    }
    fn on_disconnect(&self, id: EndpointId, connection: ConnectionId) {
        if let Ok(mut active) = self.admitted.lock()
            && let Some(entries) = active.get_mut(&id)
        {
            entries.remove(&connection);
        }
    }
}

// The pinned RelayService takes a TcpStream, including after its HTTP upgrade.
// Construct an ephemeral, peer-checked pair, close the private listener, and
// only then hand one half to iroh. There is no unmetered backend listener.
async fn local_pair() -> std::io::Result<(TcpStream, TcpStream)> {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let local = listener.local_addr()?;
    let (writer, (reader, peer)) = tokio::try_join!(TcpStream::connect(local), listener.accept())?;
    drop(listener);
    if peer != writer.local_addr()? || writer.peer_addr()? != reader.local_addr()? {
        return Err(std::io::ErrorKind::PermissionDenied.into());
    }
    writer.set_nodelay(true)?;
    reader.set_nodelay(true)?;
    Ok((writer, reader))
}

async fn link(client: TcpStream, service: RelayService, budget: Arc<Traffic>) -> Result<(), Error> {
    let (inside, private) = timeout(HANDSHAKE, local_pair())
        .await
        .map_err(|_| Error::Disconnected)?
        .map_err(|_| Error::Disconnected)?;
    client.set_nodelay(true).map_err(|_| Error::Disconnected)?;
    let (client_read, client_write) = client.into_split();
    let (relay_read, relay_write) = inside.into_split();
    let serve = async move {
        service.handle_connection(private, None, HANDSHAKE).await;
        Ok::<_, Error>(())
    };
    tokio::try_join!(
        serve,
        budget.copy(client_read, relay_write),
        budget.copy(relay_read, client_write)
    )?;
    Ok(())
}

pub struct Relay {
    addr: SocketAddr,
    group: Arc<PrivateGroup>,
    budget: Arc<Traffic>,
    task: tokio::task::JoinHandle<Result<(), Error>>,
    quit: Option<tokio::sync::oneshot::Sender<()>>,
}
impl Relay {
    pub async fn start(port: u16, ids: [String; 3], lifetime: Duration) -> Result<Self, Error> {
        Self::with_traffic(port, ids, lifetime, Traffic::fixed(DEFAULT_BYTES)).await
    }
    pub async fn with_traffic(
        port: u16,
        ids: [String; 3],
        lifetime: Duration,
        budget: Traffic,
    ) -> Result<Self, Error> {
        let endpoints = BTreeSet::from(ids);
        if endpoints.len() != 3
            || endpoints
                .iter()
                .any(|id| !orange_network_protocol::hex_digest(id))
            || lifetime.is_zero()
            || lifetime > Duration::from_secs(3600)
            || (port != 0 && port < 1024)
        {
            return Err(Error::Invalid);
        }
        let group = Arc::new(PrivateGroup {
            endpoints,
            expires: Instant::now() + lifetime,
            admitted: Mutex::new(HashMap::new()),
            denied: AtomicU64::new(0),
        });
        let mut handlers = iroh_relay::server::Handlers::default();
        handlers.insert(
            (http::Method::GET, "/ping"),
            Box::new(|_, response| {
                let body: iroh_relay::server::http_server::BytesBody =
                    Box::new(http_body_util::Empty::new());
                Ok(response.status(http::StatusCode::OK).body(body)?)
            }),
        );
        let service = RelayService::new(
            handlers,
            Default::default(),
            NonZeroU32::new(512 * 1024).map(ClientRateLimit::new),
            KeyCache::new(32),
            group.clone(),
            Default::default(),
        );
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port))
            .await
            .map_err(|_| Error::Unavailable)?;
        let addr = listener.local_addr().map_err(|_| Error::Unavailable)?;
        let (quit, mut rx) = tokio::sync::oneshot::channel();
        let expiry = tokio::time::Instant::from_std(group.expires);
        let budget = Arc::new(budget);
        let bytes = budget.clone();
        let policy = group.clone();
        let task = tokio::spawn(async move {
            let mut tasks = JoinSet::new();
            let mut opened = 0;
            let mut start = Instant::now();
            let outcome = loop {
                tokio::select! {
                    biased;
                    _=&mut rx=>break Ok(()),
                    _=tokio::time::sleep_until(expiry)=>break Ok(()),
                    Some(done)=tasks.join_next(),if !tasks.is_empty()=>match done{
                        Ok(Ok(())|Err(Error::Disconnected))=>{},
                        Ok(Err(e))=>break Err(e),
                        Err(_)=>break Err(Error::Unavailable),
                    },
                    accepted=listener.accept()=>{
                        let Ok((stream,peer))=accepted else{break Err(Error::Unavailable)};
                        if start.elapsed()>=Duration::from_secs(1){
                            start=Instant::now();
                            opened=0;
                        }
                        if !peer.ip().is_loopback() || tasks.len()>=MAX_SOCKETS || opened>=MAX_OPENS_PER_SECOND{
                            policy.denied.fetch_add(1,Ordering::Relaxed);
                            continue;
                        }
                        opened+=1;
                        tasks.spawn(link(stream,service.clone(),bytes.clone()));
                    }
                }
            };
            drop(listener);
            tasks.shutdown().await;
            timeout(HANDSHAKE, service.shutdown())
                .await
                .map_err(|_| Error::Unavailable)?;
            outcome
        });
        Ok(Self {
            addr,
            group,
            budget,
            task,
            quit: Some(quit),
        })
    }
    pub fn url(&self) -> String {
        format!("http://{}/", self.addr)
    }
    pub fn denied(&self) -> u64 {
        self.group.denied.load(Ordering::Relaxed)
    }
    pub fn used_bytes(&self) -> u64 {
        self.budget.used()
    }
    pub async fn closed(&mut self) {
        if let Some(quit) = &mut self.quit {
            quit.closed().await;
        }
    }
    pub async fn shutdown(mut self) -> Result<(), Error> {
        self.quit.take();
        self.task.await.map_err(|_| Error::Unavailable)?
    }
    pub async fn wait(self) -> Result<(), Error> {
        let Self { task, quit, .. } = self;
        let result = task.await.map_err(|_| Error::Unavailable)?;
        drop(quit);
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use iroh_relay::http::ProtocolVersion;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn a_late_disconnect_never_frees_a_different_session() {
        let key = iroh::SecretKey::generate().public();
        let request = || {
            ClientRequest::new(
                key,
                ProtocolVersion::default(),
                http::Request::new(()).into_parts().0,
            )
        };
        let policy = PrivateGroup {
            endpoints: BTreeSet::from([key.to_string()]),
            expires: Instant::now() + Duration::from_secs(5),
            admitted: Mutex::new(HashMap::new()),
            denied: 0.into(),
        };
        let first = request();
        let other = request();
        assert!(matches!(policy.on_connect(&first).await, Access::Allow));
        assert!(matches!(policy.on_connect(&other).await, Access::Allow));
        assert!(matches!(
            policy.on_connect(&request()).await,
            Access::Deny { .. }
        ));
        policy.on_disconnect(key, first.connection_id());
        assert!(matches!(policy.on_connect(&request()).await, Access::Allow));
        policy.on_disconnect(key, first.connection_id());
        assert!(matches!(
            policy.on_connect(&request()).await,
            Access::Deny { .. }
        ));
    }

    fn group() -> [String; 3] {
        ["1".repeat(64), "2".repeat(64), "3".repeat(64)]
    }
    #[tokio::test]
    async fn opening_idle_sockets_is_bounded_and_expiry_closes_all()
    -> std::result::Result<(), Box<dyn std::error::Error>> {
        let mut relay = Relay::start(0, group(), Duration::from_secs(2)).await?;
        let addr = relay.addr;
        let mut sockets = Vec::new();
        for _ in 0..MAX_SOCKETS {
            sockets.push(TcpStream::connect(addr).await?);
        }
        let mut extra = TcpStream::connect(addr).await?;
        let mut buf = [0; 1];
        assert!(
            !matches!(timeout(Duration::from_secs(1),extra.read(&mut buf)).await?,Ok(n) if n>0)
        );
        assert!(relay.denied() > 0);
        timeout(Duration::from_secs(5), relay.closed()).await?;
        relay.wait().await?;
        for mut socket in sockets {
            assert!(
                !matches!(timeout(Duration::from_secs(1),socket.read(&mut buf)).await?,Ok(n) if n>0)
            );
        }
        assert!(TcpStream::connect(addr).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn ceiling_aborts_all_sockets_and_prevents_extra_output()
    -> std::result::Result<(), Box<dyn std::error::Error>> {
        let mut relay =
            Relay::with_traffic(0, group(), Duration::from_secs(20), Traffic::fixed(4096)).await?;
        let addr = relay.addr;
        let mut idle = TcpStream::connect(addr).await?;
        let mut sender = TcpStream::connect(addr).await?;
        // Incomplete HTTP header: prove the limit also applies before login.
        sender
            .write_all(b"GET /ping HTTP/1.1\r\nHost: localhost\r\nX-Fixture: ")
            .await?;
        sender.write_all(&[b'a'; 4096]).await?;
        timeout(Duration::from_secs(4), relay.closed()).await?;
        assert!(relay.used_bytes() <= 4096);
        assert!(matches!(relay.wait().await, Err(Error::Exhausted)));
        assert!(
            timeout(Duration::from_secs(1), idle.read_u8())
                .await?
                .is_err()
        );
        assert!(TcpStream::connect(addr).await.is_err());
        Ok(())
    }
}
