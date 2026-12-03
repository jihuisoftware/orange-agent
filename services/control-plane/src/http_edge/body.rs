use super::{Limits, Slots};
use axum::body::{Body, Bytes};
use http_body::{Body as HttpBody, Frame, SizeHint};
use std::{
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    task::{Context, Poll},
    time::Duration,
};
use tokio::time::{Instant, Sleep, sleep_until};

pub(super) struct TimedInput {
    inner: Body,
    _slots: Arc<Slots>,
    deadline: Pin<Box<Sleep>>,
    end: Instant,
    idle: Duration,
    timed: Arc<AtomicBool>,
    done: bool,
    waiting: bool,
}
impl TimedInput {
    pub(super) fn new(
        inner: Body,
        limits: Limits,
        timed: Arc<AtomicBool>,
        slots: Arc<Slots>,
    ) -> Self {
        let now = Instant::now();
        let idle = Duration::from_secs(limits.body_idle_seconds);
        Self {
            inner,
            _slots: slots,
            deadline: Box::pin(sleep_until(
                now + Duration::from_secs(limits.body_total_seconds),
            )),
            end: now + Duration::from_secs(limits.body_total_seconds),
            idle,
            timed,
            done: false,
            waiting: false,
        }
    }
}
impl HttpBody for TimedInput {
    type Data = Bytes;
    type Error = axum::Error;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Self::Error>>> {
        if self.done {
            return Poll::Ready(None);
        }
        let now = Instant::now();
        if now < self.end {
            let polled = Pin::new(&mut self.inner).poll_frame(cx);
            if let Poll::Ready(frame) = &polled
                && !matches!(frame,Some(Ok(f)) if f.data_ref().is_some_and(|b|b.is_empty()))
            {
                self.waiting = false;
                return polled;
            }
            if !self.waiting {
                self.waiting = true;
                let due = self.end.min(now + self.idle);
                self.deadline.as_mut().reset(due);
            }
            if self.deadline.as_mut().poll(cx).is_pending() {
                return polled;
            }
        }
        self.done = true;
        self.timed.store(true, Ordering::Release);
        Poll::Ready(Some(Err(axum::Error::new(std::io::Error::from(
            std::io::ErrorKind::TimedOut,
        )))))
    }
    fn is_end_stream(&self) -> bool {
        self.done || self.inner.is_end_stream()
    }
    fn size_hint(&self) -> SizeHint {
        self.inner.size_hint()
    }
}
pub(super) struct HeldOutput {
    inner: Body,
    _slots: Arc<Slots>,
}
impl HeldOutput {
    pub(super) fn new(inner: Body, slots: Arc<Slots>) -> Self {
        Self {
            inner,
            _slots: slots,
        }
    }
}
impl HttpBody for HeldOutput {
    type Data = Bytes;
    type Error = axum::Error;
    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Self::Error>>> {
        Pin::new(&mut self.inner).poll_frame(cx)
    }
    fn is_end_stream(&self) -> bool {
        self.inner.is_end_stream()
    }
    fn size_hint(&self) -> SizeHint {
        self.inner.size_hint()
    }
}
