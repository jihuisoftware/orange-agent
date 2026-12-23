//! One explicitly requested private turn can await the Linux account lock.
//! No queue of prompts on disk, background resubmission, pool substitution
//! or preemption of an already running contributor.
use super::*;
use tokio::time::{Instant, sleep, timeout_at};

impl Shared {
    pub(super) fn await_gpu(
        &self,
        node: &mut Node,
        question: Question,
        link: Option<String>,
        deadline: Instant,
    ) {
        let (cancel, mut stopped) = watch::channel(false);
        node.tickets.invalidate();
        node.waiting = None;
        node.active = Some(Active {
            preview: None,
            scheduled: false,
            id: question.id.clone(),
            peer: question.peer.clone(),
            cancel,
        });
        let state = self.clone();
        tokio::spawn(async move {
            let permit = tokio::select! {
                biased;
                _=stopped.changed()=>None,
                result=timeout_at(deadline,state.probe_waiter(&question,link.as_deref()))=>result.ok().flatten()
            };
            let Ok(mut node) = state.lock() else { return };
            if !owns_wait(&node, &question) {
                return;
            }
            let at = now();
            let expired =
                Instant::now() >= deadline || at.as_ref().is_ok_and(|t| *t >= question.expires);
            if let (Ok(at), Some(permit)) = (at, permit)
                && !expired
                && !node.closing
                && !node.quarantined
                && node.active.as_ref().is_some_and(|a| !*a.cancel.borrow())
                && node.text_profile(&question).is_ok()
            {
                // Under the node mutex, fence pause, cancellation, revocation,
                // expiry and changed inputs before handing off the sole permit.
                match node.store.claim_waiter(&question, link.as_deref(), at) {
                    Ok(true) => {
                        state.launch(&mut node, question, None, permit);
                        return;
                    }
                    Err(_) => node.quarantined = true,
                    Ok(false) => {}
                }
            }
            if node.store.drop_waiter(&question.id, expired).is_err() {
                node.quarantined = true;
            }
            node.active = None;
        });
    }

    async fn probe_waiter(&self, q: &Question, link: Option<&str>) -> Option<Permit> {
        loop {
            sleep(Duration::from_millis(250)).await;
            let board = {
                let node = self.lock().ok()?;
                let at = now().ok()?;
                if at >= q.expires
                    || q.expires > at + TTL
                    || node.closing
                    || node.quarantined
                    || !owns_wait(&node, q)
                    || node.store.paused().ok()?
                    || node.store.read(&q.peer, &q.id, at).ok()?.phase != Phase::WaitingGpu
                    || link
                        .is_some_and(|id| node.store.linked_peer(id).as_ref().ok() != Some(&q.peer))
                {
                    return None;
                }
                node.text_profile(q).ok()?.nvidia.clone()?
            };
            // Signal priority only once, on the initial submission.
            if let Some(permit) = Permit::attempt(Some(&board), false).await.ok()? {
                return Some(permit);
            }
        }
    }
}

fn owns_wait(node: &Node, q: &Question) -> bool {
    node.active
        .as_ref()
        .is_some_and(|a| !a.scheduled && a.preview.is_none() && a.id == q.id && a.peer == q.peer)
}
