//! Forwarding allowance for exactly one relay binding. Count both directions
//! at the loopback ingress, including HTTP upgrades and control frames.
//! No request parsing or payload logging occurs here.
use super::Error;
use std::{sync::Arc, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::Mutex,
    time::timeout,
};

pub const DEFAULT_BYTES: u64 = 256 * 1024 * 1024;
pub const BLOCK_BYTES: u64 = 64 * 1024;
const BUFFER: usize = 16 * 1024;
const STALL: Duration = Duration::from_secs(60);

/// The database commits a bounded allowance before the relay may use it.
/// A process loss can strand a reservation, but cannot spend it twice.
pub trait Allowance: Send + Sync + 'static {
    fn reserve(&self, bytes: u64) -> Result<u64, Error>;
}

pub struct Traffic {
    credit: Mutex<u64>,
    source: Option<Arc<dyn Allowance>>,
    used: std::sync::atomic::AtomicU64,
}

impl Traffic {
    pub fn fixed(bytes: u64) -> Self {
        Self {
            credit: Mutex::new(bytes),
            source: None,
            used: 0.into(),
        }
    }
    pub fn durable(source: impl Allowance) -> Self {
        Self {
            credit: Mutex::new(0),
            source: Some(Arc::new(source)),
            used: 0.into(),
        }
    }
    pub fn used(&self) -> u64 {
        self.used.load(std::sync::atomic::Ordering::Relaxed)
    }
    async fn debit(&self, n: usize) -> Result<(), Error> {
        let required = n as u64;
        let mut credit = self.credit.lock().await;
        if required > *credit {
            let source = self.source.clone().ok_or(Error::Exhausted)?;
            let next = tokio::task::spawn_blocking(move || source.reserve(BLOCK_BYTES))
                .await
                .map_err(|_| Error::Unavailable)??;
            if next > BLOCK_BYTES {
                return Err(Error::Unavailable);
            }
            *credit += next;
        }
        *credit = credit.checked_sub(required).ok_or(Error::Exhausted)?;
        self.used
            .fetch_add(required, std::sync::atomic::Ordering::Relaxed);
        Ok(())
    }
    pub(super) async fn copy(
        &self,
        mut input: impl AsyncRead + Unpin,
        mut output: impl AsyncWrite + Unpin,
    ) -> Result<(), Error> {
        let mut bytes = vec![0; BUFFER];
        loop {
            let n = timeout(STALL, input.read(&mut bytes))
                .await
                .map_err(|_| Error::Disconnected)?
                .map_err(|_| Error::Disconnected)?;
            if n == 0 {
                let _ = output.shutdown().await;
                return Ok(());
            }
            self.debit(n).await?;
            timeout(STALL, output.write_all(&bytes[..n]))
                .await
                .map_err(|_| Error::Disconnected)?
                .map_err(|_| Error::Disconnected)?;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn concurrent_copies_never_forward_unfunded_bytes() {
        let traffic = Traffic::fixed(10);
        let mut first = Vec::new();
        let mut second = Vec::new();
        let (a, b) = tokio::join!(
            traffic.copy(&b"abcdef"[..], &mut first),
            traffic.copy(&b"ghijkl"[..], &mut second)
        );
        assert!(matches!(
            (a, b),
            (Ok(()), Err(Error::Exhausted)) | (Err(Error::Exhausted), Ok(()))
        ));
        assert_eq!(first.len() + second.len(), 6);
        assert_eq!(traffic.used(), 6);
        traffic
            .copy(&b"1234"[..], &mut first)
            .await
            .expect("remaining");
        assert!(matches!(traffic.debit(1).await, Err(Error::Exhausted)));
        assert_eq!(traffic.used(), 10);
    }
}
