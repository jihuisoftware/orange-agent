//! Process-local HTTP capacity limits. Only the accepted socket identifies the peer.
mod body;
mod listener;
use axum::{
    Router,
    body::Body,
    extract::{Request, State},
    http::{HeaderValue, Method, StatusCode, Version, header},
    middleware::{self, Next},
    response::Response,
};
use http_body::Body as _;
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    net::IpAddr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::{
    sync::{OwnedSemaphorePermit, Semaphore},
    time::Instant,
};

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct Limits {
    pub connections: usize,
    pub connections_per_peer: usize,
    pub peer_entries: usize,
    pub requests: usize,
    pub requests_per_peer: usize,
    pub uploads: usize,
    pub uploads_per_peer: usize,
    pub burst: u32,
    pub requests_per_second: u32,
    pub header_seconds: u64,
    pub body_idle_seconds: u64,
    pub body_total_seconds: u64,
}
impl Default for Limits {
    fn default() -> Self {
        Self {
            connections: 256,
            connections_per_peer: 64,
            peer_entries: 4096,
            requests: 128,
            requests_per_peer: 32,
            uploads: 8,
            uploads_per_peer: 4,
            burst: 240,
            requests_per_second: 60,
            header_seconds: 15,
            body_idle_seconds: 30,
            body_total_seconds: 300,
        }
    }
}
impl Limits {
    pub fn valid(self) -> bool {
        (1..=4096).contains(&self.connections)
            && (1..=self.connections).contains(&self.connections_per_peer)
            && (1..=65536).contains(&self.peer_entries)
            && (2..=8192).contains(&self.requests)
            && (1..=self.requests).contains(&self.requests_per_peer)
            && (1..self.requests).contains(&self.uploads)
            && (1..=self.uploads.min(self.requests_per_peer)).contains(&self.uploads_per_peer)
            && (1..=100000).contains(&self.burst)
            && (1..=100000).contains(&self.requests_per_second)
            && (1..=60).contains(&self.header_seconds)
            && (1..=300).contains(&self.body_idle_seconds)
            && (self.body_idle_seconds..=1800).contains(&self.body_total_seconds)
    }
}
const SCALE: u128 = 1_000_000_000;
struct Bucket {
    credit: u128,
    last: Instant,
    burst: u32,
    rate: u32,
}
impl Bucket {
    fn new(now: Instant, burst: u32, rate: u32) -> Self {
        Self {
            credit: u128::from(burst) * SCALE,
            last: now,
            burst,
            rate,
        }
    }
    fn available(&self, now: Instant) -> u128 {
        let added = now
            .saturating_duration_since(self.last)
            .as_nanos()
            .saturating_mul(u128::from(self.rate));
        self.credit
            .saturating_add(added)
            .min(u128::from(self.burst) * SCALE)
    }
    fn take(&mut self, now: Instant) -> bool {
        self.credit = self.available(now);
        self.last = self.last.max(now);
        if self.credit < SCALE {
            return false;
        }
        self.credit -= SCALE;
        true
    }
    fn full(&self, now: Instant) -> bool {
        self.available(now) == u128::from(self.burst) * SCALE
    }
}
struct Peer {
    connections: Arc<Semaphore>,
    requests: Arc<Semaphore>,
    uploads: Arc<Semaphore>,
    tokens: Mutex<Bucket>,
    probe_tokens: Mutex<Bucket>,
}
impl Peer {
    fn new(l: Limits, now: Instant) -> Self {
        Self {
            connections: sem(l.connections_per_peer),
            requests: sem(l.requests_per_peer),
            uploads: sem(l.uploads_per_peer),
            tokens: Mutex::new(Bucket::new(now, l.burst, l.requests_per_second)),
            probe_tokens: Mutex::new(Bucket::new(now, 8, 4)),
        }
    }
    fn reusable(&self, now: Instant) -> bool {
        lock(&self.tokens).full(now) && lock(&self.probe_tokens).full(now)
    }
}
fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}
fn sem(n: usize) -> Arc<Semaphore> {
    Arc::new(Semaphore::new(n))
}
struct Registry {
    peers: HashMap<IpAddr, Arc<Peer>>,
    next_sweep: Instant,
}
#[derive(Clone)]
pub struct HttpEdge(Arc<Edge>);
struct Edge {
    limits: Limits,
    registry: Mutex<Registry>,
    connections: Arc<Semaphore>,
    requests: Arc<Semaphore>,
    uploads: Arc<Semaphore>,
    probes: Arc<Semaphore>,
}
impl HttpEdge {
    pub fn new(limits: Limits) -> Self {
        assert!(limits.valid(), "validated HTTP edge configuration");
        Self(Arc::new(Edge {
            limits,
            registry: Mutex::new(Registry {
                peers: HashMap::new(),
                next_sweep: Instant::now(),
            }),
            connections: sem(limits.connections),
            requests: sem(limits.requests),
            uploads: sem(limits.uploads),
            probes: sem(4),
        }))
    }
    pub fn protect(&self, router: Router) -> Router {
        router.layer(middleware::from_fn_with_state(self.clone(), admit))
    }
    fn peer(&self, addr: IpAddr, now: Instant) -> Option<Arc<Peer>> {
        let addr = addr.to_canonical();
        let mut r = lock(&self.0.registry);
        if let Some(peer) = r.peers.get(&addr) {
            return Some(peer.clone());
        }
        if r.peers.len() >= self.0.limits.peer_entries {
            if now < r.next_sweep {
                return None;
            }
            r.peers
                .retain(|_, p| Arc::strong_count(p) > 1 || !p.reusable(now));
            r.next_sweep = now + Duration::from_secs(1);
            if r.peers.len() >= self.0.limits.peer_entries {
                return None;
            }
        }
        let peer = Arc::new(Peer::new(self.0.limits, now));
        r.peers.insert(addr, peer.clone());
        Some(peer)
    }
}
struct Slots {
    // The transport can close before the storage task consuming its input finishes.
    _subject: Arc<Peer>,
    _request: OwnedSemaphorePermit,
    _peer: Option<OwnedSemaphorePermit>,
    _upload: Option<(OwnedSemaphorePermit, OwnedSemaphorePermit)>,
}
impl Edge {
    fn slots(
        &self,
        peer: &Arc<Peer>,
        probe: bool,
        upload: bool,
    ) -> Result<Slots, (StatusCode, &'static str)> {
        let tokens = if probe {
            &peer.probe_tokens
        } else {
            &peer.tokens
        };
        if !lock(tokens).take(Instant::now()) {
            return Err((StatusCode::TOO_MANY_REQUESTS, "HTTP_PEER_RATE_LIMIT"));
        }
        let peer_busy = (StatusCode::TOO_MANY_REQUESTS, "HTTP_PEER_BUSY");
        let busy = (StatusCode::SERVICE_UNAVAILABLE, "HTTP_EDGE_BUSY");
        if probe {
            return Ok(Slots {
                _subject: peer.clone(),
                _request: self.probes.clone().try_acquire_owned().map_err(|_| busy)?,
                _peer: None,
                _upload: None,
            });
        }
        let per_peer = peer
            .requests
            .clone()
            .try_acquire_owned()
            .map_err(|_| peer_busy)?;
        let total = self
            .requests
            .clone()
            .try_acquire_owned()
            .map_err(|_| busy)?;
        let put = if upload {
            Some((
                peer.uploads
                    .clone()
                    .try_acquire_owned()
                    .map_err(|_| peer_busy)?,
                self.uploads.clone().try_acquire_owned().map_err(|_| busy)?,
            ))
        } else {
            None
        };
        Ok(Slots {
            _subject: peer.clone(),
            _request: total,
            _peer: Some(per_peer),
            _upload: put,
        })
    }
}
fn rejection(status: StatusCode, code: &str, close: bool) -> Response {
    let retry = if status == StatusCode::REQUEST_TIMEOUT {
        "query_original"
    } else {
        "backoff"
    };
    let mut res = crate::diagnostics::typed_failure(
        status,
        orange_protocol::ApiError {
            code: code.into(),
            message: code.into(),
            request_id: uuid::Uuid::new_v4().to_string(),
            retry_class: retry.into(),
        },
    );
    let h = res.headers_mut();
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    if retry == "backoff" {
        h.insert(header::RETRY_AFTER, HeaderValue::from_static("1"));
    }
    if close {
        h.insert(header::CONNECTION, HeaderValue::from_static("close"));
    }
    res
}
async fn admit(State(edge): State<HttpEdge>, req: Request, next: Next) -> Response {
    let close =
        matches!(req.version(), Version::HTTP_10 | Version::HTTP_11) && !req.body().is_end_stream();
    let Some(peer) = req.extensions().get::<Arc<Peer>>() else {
        return rejection(StatusCode::SERVICE_UNAVAILABLE, "HTTP_EDGE_BUSY", close);
    };
    let route = req
        .extensions()
        .get::<axum::extract::MatchedPath>()
        .map(|p| p.as_str());
    let probe = matches!(*req.method(), Method::GET | Method::HEAD)
        && matches!(route, Some("/readyz" | "/livez" | "/healthz"));
    let upload = req.method() == Method::PUT
        && route == Some("/api/v1/owners/{owner}/uploads/{upload}/content");
    let slots = match edge.0.slots(peer, probe, upload) {
        Ok(s) => s,
        Err((status, code)) => return rejection(status, code, close),
    };
    // A private upload may finish in an owned storage task after its HTTP handler is cancelled.
    // Keep its admission permit on the body as well as the response.
    let slots = Arc::new(slots);
    let timed = Arc::new(AtomicBool::new(false));
    let req = if req.body().is_end_stream() {
        req
    } else {
        req.map(|b| {
            Body::new(body::TimedInput::new(
                b,
                edge.0.limits,
                timed.clone(),
                slots.clone(),
            ))
        })
    };
    let res = next.run(req).await;
    if timed.load(Ordering::Acquire) && !res.status().is_success() {
        return rejection(StatusCode::REQUEST_TIMEOUT, "HTTP_BODY_TIMEOUT", close);
    }
    if res.body().is_end_stream() {
        return res;
    }
    res.map(|b| Body::new(body::HeldOutput::new(b, slots)))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn address(n: u8) -> IpAddr {
        [127, 0, 0, n].into()
    }
    #[test]
    fn fractional_refill_and_reconnect_preserve_one_real_peer_budget() {
        let t = Instant::now();
        let mut b = Bucket::new(t, 2, 4);
        assert!(b.take(t) && b.take(t));
        assert!(!b.take(t));
        assert!(!b.take(t + Duration::from_millis(249)));
        assert!(b.take(t + Duration::from_millis(250)));
        let edge = HttpEdge::new(Limits {
            peer_entries: 1,
            burst: 1,
            requests_per_second: 1,
            ..Default::default()
        });
        let peer = edge.peer(address(1), t).expect("first slot");
        assert!(lock(&peer.tokens).take(t));
        drop(peer);
        let same = edge
            .peer("::ffff:127.0.0.1".parse().expect("mapped address"), t)
            .expect("same slot");
        assert!(!lock(&same.tokens).take(t));
        assert!(edge.peer(address(2), t).is_none());
        drop(same);
        assert!(edge.peer(address(2), t + Duration::from_secs(2)).is_some());
    }
    #[test]
    fn upload_capacity_is_shared_across_peers_and_probe_has_a_separate_lane() {
        let e = HttpEdge::new(Limits {
            requests: 3,
            requests_per_peer: 3,
            uploads: 1,
            uploads_per_peer: 1,
            ..Default::default()
        });
        let a = e.peer(address(1), Instant::now()).expect("a");
        let b = e.peer(address(2), Instant::now()).expect("b");
        let first = e.0.slots(&a, false, true).expect("upload");
        assert!(matches!(
            e.0.slots(&b, false, true),
            Err((StatusCode::SERVICE_UNAVAILABLE, "HTTP_EDGE_BUSY"))
        ));
        let read = e.0.slots(&b, false, false).expect("read");
        let another = e.0.slots(&a, false, false).expect("read");
        assert!(matches!(
            e.0.slots(&b, false, false),
            Err((StatusCode::SERVICE_UNAVAILABLE, "HTTP_EDGE_BUSY"))
        ));
        assert!(e.0.slots(&b, true, false).is_ok());
        drop((first, read, another));
        assert!(e.0.slots(&b, false, true).is_ok());
    }
    #[test]
    fn detached_input_keeps_the_original_peer_limit_after_socket_close() {
        let edge = HttpEdge::new(Limits {
            peer_entries: 1,
            ..Default::default()
        });
        let now = Instant::now();
        let peer = edge.peer(address(1), now).expect("original peer");
        let held = edge.0.slots(&peer, false, true).expect("owned upload");
        drop(peer);
        let refilled = now + Duration::from_secs(3600);
        assert!(
            edge.peer(address(2), refilled).is_none(),
            "detached input still owns the peer slot"
        );
        drop(held);
        assert!(
            edge.peer(address(2), refilled + Duration::from_secs(2))
                .is_some()
        );
    }
    #[test]
    fn full_registry_cannot_evict_a_connected_peer_and_invalid_settings_are_rejected() {
        let e = HttpEdge::new(Limits {
            peer_entries: 1,
            ..Default::default()
        });
        let t = Instant::now();
        let a = e.peer(address(1), t).expect("first");
        assert!(e.peer(address(2), t + Duration::from_secs(3600)).is_none());
        drop(a);
        assert!(e.peer(address(2), t + Duration::from_secs(3602)).is_some());
        assert!(
            !Limits {
                requests: 1,
                ..Default::default()
            }
            .valid()
        );
        assert!(
            !Limits {
                body_idle_seconds: 301,
                ..Default::default()
            }
            .valid()
        );
    }
}
