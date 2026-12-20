//! One short-lived, isolated relay per personal binding. No IP routing,
//! port forwarding API or network-wide endpoint registry. Expose only on
//! loopback; a remote deployment requires an authorized HTTPS ingress.
use iroh_relay::server::{
    Access, AccessControl, ClientRateLimit, ClientRequest, RelayConfig, Server, ServerConfig,
};
use std::{
    collections::BTreeSet,
    net::{Ipv4Addr, SocketAddr},
    num::NonZeroU32,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("expected three distinct approved endpoint IDs and a bounded lifetime")]
    Invalid,
    #[error("relay unavailable")]
    Unavailable,
}

#[derive(Debug)]
struct PrivateGroup {
    endpoints: BTreeSet<String>,
    expires: Instant,
    denied: AtomicU64,
}
impl AccessControl for PrivateGroup {
    async fn on_connect(&self, request: &ClientRequest) -> Access {
        if Instant::now() < self.expires
            && self.endpoints.contains(&request.endpoint_id().to_string())
        {
            Access::Allow
        } else {
            self.denied.fetch_add(1, Ordering::Relaxed);
            Access::Deny { reason: None }
        }
    }
}

pub struct Relay {
    addr: SocketAddr,
    group: Arc<PrivateGroup>,
    task: tokio::task::JoinHandle<Result<(), Error>>,
    quit: Option<tokio::sync::oneshot::Sender<()>>,
}
impl Relay {
    pub async fn start(port: u16, ids: [String; 3], lifetime: Duration) -> Result<Self, Error> {
        let endpoints = BTreeSet::from(ids);
        if endpoints.len() != 3
            || endpoints
                .iter()
                .any(|id| !orange_network_protocol::hex_digest(id))
            || lifetime.is_zero()
            || lifetime > Duration::from_secs(3600)
        {
            return Err(Error::Invalid);
        }
        let group = Arc::new(PrivateGroup {
            endpoints,
            expires: Instant::now() + lifetime,
            denied: AtomicU64::new(0),
        });
        let mut relay = RelayConfig::new((Ipv4Addr::LOCALHOST, port));
        relay.access = group.clone();
        relay.limits.client_rx = NonZeroU32::new(512 * 1024).map(ClientRateLimit::new);
        let mut config = ServerConfig::default();
        config.relay = Some(relay);
        let mut server = Server::spawn(config)
            .await
            .map_err(|_| Error::Unavailable)?;
        let addr = server.http_addr().ok_or(Error::Unavailable)?;
        let (quit, rx) = tokio::sync::oneshot::channel();
        let expiry = tokio::time::Instant::from_std(group.expires);
        let task = tokio::spawn(async move {
            tokio::select! {
                _=rx=>{}
                _=tokio::time::sleep_until(expiry)=>{}
                _=server.join()=>return Err(Error::Unavailable),
            }
            server.shutdown().await.map_err(|_| Error::Unavailable)
        });
        Ok(Self {
            addr,
            group,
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
