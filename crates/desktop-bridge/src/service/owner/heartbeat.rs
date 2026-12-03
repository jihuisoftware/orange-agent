//! The owned helper expects a control frame even while the journal or model manager is busy.
use rustix::fs::{OFlags, fcntl_getfl, fcntl_setfl};
use std::{
    fs::File,
    io::{self, Write},
    os::fd::AsFd,
    sync::{Arc, Mutex, mpsc},
    thread,
    time::{Duration, Instant},
};

#[derive(Clone, Copy)]
pub(super) struct Sample {
    pub last: Instant,
    pub max_gap_ms: u64,
    pub failed: bool,
}

pub(super) struct Heartbeat {
    stop: Option<mpsc::Sender<()>>,
    thread: Option<thread::JoinHandle<()>>,
    sample: Arc<Mutex<Sample>>,
}
impl Heartbeat {
    pub fn start(pipe: &impl AsFd, interval: Duration) -> io::Result<Self> {
        let fd = pipe.as_fd().try_clone_to_owned()?;
        let flags = fcntl_getfl(&fd)?;
        fcntl_setfl(&fd, flags | OFlags::NONBLOCK)?;
        let mut writer = File::from(fd);
        let (stop, ending) = mpsc::channel();
        let sample = Arc::new(Mutex::new(Sample {
            last: Instant::now(),
            max_gap_ms: 0,
            failed: false,
        }));
        let observed = sample.clone();
        let thread = thread::Builder::new()
            .name("orange-model-heartbeat".into())
            .spawn(move || {
                loop {
                    // One tiny write per frame (less than PIPE_BUF). No queued spare heartbeats.
                    let sent = loop {
                        match writer.write(b"ping\n") {
                            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                            value => break value.is_ok_and(|n| n == 5),
                        }
                    };
                    let Ok(mut stats) = observed.lock() else {
                        return;
                    };
                    if !sent {
                        stats.failed = true;
                        return;
                    }
                    let now = Instant::now();
                    stats.max_gap_ms = stats.max_gap_ms.max(
                        u64::try_from(now.duration_since(stats.last).as_millis())
                            .unwrap_or(u64::MAX),
                    );
                    stats.last = now;
                    drop(stats);
                    if ending.recv_timeout(interval) != Err(mpsc::RecvTimeoutError::Timeout) {
                        return;
                    }
                }
            })?;
        Ok(Self {
            stop: Some(stop),
            thread: Some(thread),
            sample,
        })
    }
    pub fn sample(&self) -> Option<Sample> {
        self.sample.lock().ok().map(|s| *s)
    }
}
impl Drop for Heartbeat {
    fn drop(&mut self) {
        // Wake the writer, close its duplicate pipe, then let the sole owner request shutdown.
        self.stop.take();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    #[test]
    fn heartbeat_is_delivered_without_polling_the_owner_and_drops_before_shutdown() {
        let (mut reader, mut writer) = std::io::pipe().expect("control pipe");
        let watch = Heartbeat::start(&writer, Duration::from_millis(15)).expect("heartbeat thread");
        let (ready, received) = mpsc::channel();
        let observer = thread::spawn(move || {
            let mut first = [0u8; 15];
            reader
                .read_exact(&mut first)
                .expect("three complete frames");
            ready.send(first).expect("timer observer");
            let mut remaining = Vec::new();
            reader.read_to_end(&mut remaining).expect("owned pipe EOF");
            remaining
        });
        assert_eq!(
            &received
                .recv_timeout(Duration::from_secs(3))
                .expect("no owner runtime polling"),
            b"ping\nping\nping\n"
        );
        assert!(!watch.sample().expect("timing sample").failed);
        drop(watch);
        writer.write_all(b"shutdown\n").expect("sole final writer");
        drop(writer);
        let bytes = observer.join().expect("reader thread");
        let prefix = bytes
            .strip_suffix(b"shutdown\n")
            .expect("explicit shutdown last");
        assert!(prefix.chunks(5).all(|v| v == b"ping\n"));
    }
}
