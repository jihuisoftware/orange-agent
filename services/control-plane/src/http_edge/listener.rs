use super::{HttpEdge, Peer};
use axum::{Router, body::Body};
use hyper::service::service_fn;
use hyper_util::{
    rt::{TokioExecutor, TokioIo, TokioTimer},
    server::{conn::auto::Builder, graceful::GracefulShutdown},
};
use std::{
    future::Future,
    io,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::{TcpListener, TcpStream},
    sync::OwnedSemaphorePermit,
    time::Instant,
};
use tower::ServiceExt;

/// Upgraded WebSocket transports retain both connection permits until the socket itself is dropped.
struct Socket {
    stream: TcpStream,
    _global: OwnedSemaphorePermit,
    _local: OwnedSemaphorePermit,
    _peer: Arc<Peer>,
}
impl AsyncRead for Socket {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_read(cx, buf)
    }
}
impl AsyncWrite for Socket {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.stream).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
    fn is_write_vectored(&self) -> bool {
        self.stream.is_write_vectored()
    }
    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.stream).poll_write_vectored(cx, buf)
    }
}
impl HttpEdge {
    pub async fn serve(
        self,
        mut listener: TcpListener,
        router: Router,
        shutdown: impl Future<Output = ()> + Send,
    ) -> io::Result<()> {
        let mut shutdown = std::pin::pin!(shutdown);
        let graceful = GracefulShutdown::new();
        let mut builder = Builder::new(TokioExecutor::new());
        let header_timeout = Duration::from_secs(self.0.limits.header_seconds);
        builder
            .http1()
            .timer(TokioTimer::new())
            .header_read_timeout(header_timeout);
        builder
            .http2()
            .timer(TokioTimer::new())
            .enable_connect_protocol()
            .max_concurrent_streams(self.0.limits.requests_per_peer as u32 + 4)
            .keep_alive_interval(Duration::from_secs(60))
            .keep_alive_timeout(Duration::from_secs(30));
        loop {
            // The accept loop owns at most one as-yet-unassigned permit, with no user-space waiting queue.
            let incoming = async {
                let permit = self
                    .0
                    .connections
                    .clone()
                    .acquire_owned()
                    .await
                    .map_err(|_| io::ErrorKind::BrokenPipe)?;
                let (socket, address) = axum::serve::Listener::accept(&mut listener).await;
                Ok::<_, io::Error>((permit, socket, address))
            };
            let (permit, stream, addr) =
                tokio::select! {biased; _=&mut shutdown=>break, item=incoming=>item?};
            let Some(peer) = self.peer(addr.ip(), Instant::now()) else {
                continue;
            };
            let Ok(local) = peer.connections.clone().try_acquire_owned() else {
                continue;
            };
            let socket = Socket {
                stream,
                _global: permit,
                _local: local,
                _peer: peer.clone(),
            };
            let seen = Arc::new(AtomicBool::new(false));
            let started = seen.clone();
            let app = router.clone();
            let service = service_fn(move |req: hyper::Request<hyper::body::Incoming>| {
                started.store(true, Ordering::Release);
                let mut req = req.map(Body::new);
                req.extensions_mut().insert(peer.clone());
                app.clone().oneshot(req)
            });
            let conn = builder
                .serve_connection_with_upgrades(TokioIo::new(socket), service)
                .into_owned();
            let watcher = graceful.watcher();
            tokio::spawn(async move {
                // Hyper's H1 header timer begins after protocol detection. Also bound silent connections
                // and incomplete H2 prefaces before the first request reaches the service.
                let task = watcher.watch(conn);
                tokio::pin!(task);
                tokio::select! {
                    _=&mut task=>{},
                    _=tokio::time::sleep(header_timeout)=>{if seen.load(Ordering::Acquire){let _=task.await;}}
                }
            });
        }
        graceful.shutdown().await;
        Ok(())
    }
}
