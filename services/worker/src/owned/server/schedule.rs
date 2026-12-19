use super::super::{
    run_wire::{Receipt as RunReceipt, SetHold, State as RunState, Submit, Wait, WaitReason},
    store::Dispatch,
};
use super::*;

pub(super) struct Blocked {
    front: (String, u32),
    reason: WaitReason,
    stamp: std::time::Instant,
}
impl Node {
    fn describe(&self, mut receipt: RunReceipt, at: i64) -> Result<Json<RunReceipt>> {
        if receipt.state == RunState::Queued {
            let next = receipt.next_at.ok_or(Error::Config)?;
            let control_revision = self.store.control_revision(&receipt.id)?;
            let reason = if control_revision % 2 == 1 {
                WaitReason::Held
            } else if self.closing {
                WaitReason::Closing
            } else if self.quarantined {
                WaitReason::Recovery
            } else if self.store.paused()? {
                WaitReason::Paused
            } else if next > at {
                if receipt.completed == 0 {
                    WaitReason::Scheduled
                } else {
                    WaitReason::StepDelay
                }
            } else if self.active.is_some() {
                WaitReason::Busy
            } else {
                let key = (receipt.id.clone(), receipt.completed);
                if self.store.front(at)?.as_ref() != Some(&key) {
                    WaitReason::Behind
                } else {
                    self.waiting
                        .as_ref()
                        .filter(|b| b.front == key && b.stamp.elapsed() < Duration::from_secs(8))
                        .map_or(WaitReason::Dispatch, |b| b.reason)
                }
            };
            let wait = Wait {
                control_revision,
                observed_at: at,
                reason,
            };
            if !wait.valid(
                next,
                receipt.deadline,
                receipt.completed,
                self.config.backend(),
                &self.store.queued_model(&receipt.id)?,
            ) {
                return Err(Error::Config);
            }
            receipt.waiting = Some(wait);
        }
        Ok(Json(receipt))
    }
}

pub(super) async fn enqueue(
    State(shared): State<Shared>,
    h: HeaderMap,
    Json(req): Json<Submit>,
) -> Result<Json<RunReceipt>> {
    let node = shared.lock()?;
    let peer = node.peer(&h)?;
    if node.closing || node.quarantined {
        return Err(Error::Busy);
    }
    let at = now()?;
    node.describe(
        node.store.enqueue(&peer, &req, node.config.backend(), at)?,
        at,
    )
}
pub(super) async fn read(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<RunReceipt>> {
    let node = shared.lock()?;
    let at = now()?;
    node.describe(node.store.run(&node.peer(&h)?, &id, at)?, at)
}
/// Explicit status-only GET. No answer or intermediate output leaves SQLite.
pub(super) async fn progress(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<RunReceipt>> {
    let node = shared.lock()?;
    let at = now()?;
    node.describe(node.store.snapshot(&node.peer(&h)?, &id, at, false)?, at)
}
pub(super) async fn hold(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
    Json(cmd): Json<SetHold>,
) -> Result<Json<RunReceipt>> {
    let mut node = shared.lock()?;
    let peer = node.peer(&h)?;
    let at = now()?;
    if node.closing {
        return Err(Error::Busy);
    }
    let receipt = node.store.set_hold(&peer, &id, &cmd, at)?;
    node.tickets.invalidate();
    if node.waiting.as_ref().is_some_and(|b| b.front.0 == id) {
        node.waiting = None;
    }
    node.describe(receipt, at)
}

pub(super) async fn cancel(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<RunReceipt>> {
    let node = shared.lock()?;
    let peer = node.peer(&h)?;
    let view = node.store.cancel_run(&peer, &id, now()?)?;
    if let Some(active) = &node.active
        && active.scheduled
        && active.id == id
        && active.peer == peer
    {
        active.cancel.send_replace(true);
    }
    Ok(Json(view))
}
pub(super) async fn forget(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<RunReceipt>> {
    let node = shared.lock()?;
    Ok(Json(node.store.forget_run(&node.peer(&h)?, &id, now()?)?))
}

impl Shared {
    pub(super) async fn dispatch(&self) -> Result<()> {
        let (gpu, front, model) = {
            let mut node = self.lock()?;
            let at = now()?;
            if node.active.is_some() || node.closing || node.quarantined {
                return Ok(());
            }
            node.store.expire_runs(at)?;
            if node.store.paused()? {
                node.waiting = None;
                return Ok(());
            }
            let Some(front) = node.store.front(at)? else {
                node.waiting = None;
                return Ok(());
            };
            let model = node.store.queued_model(&front.0)?;
            let config = if model == node.config.model_id.digest() {
                &node.config
            } else {
                &node
                    .studio
                    .as_ref()
                    .filter(|s| s.config.model_id.digest() == model)
                    .ok_or(Error::Config)?
                    .config
            };
            (config.nvidia.clone(), front, model)
        };
        // No step has been claimed yet. Preserve the original deadline and
        // durable queued state while another process holds the GPU.
        let attempt = Permit::for_plan(gpu.as_ref()).await;

        let mut node = self.lock()?;
        if node.active.is_some() || node.closing || node.quarantined {
            return Ok(());
        }
        let at = now()?;
        if node.store.paused()? || node.store.front(at)?.as_ref() != Some(&front) {
            node.waiting = None;
            return Ok(());
        }
        let permit = match attempt {
            Ok(permit) => permit,
            Err(reason) => {
                node.waiting = Some(Blocked {
                    front,
                    reason,
                    stamp: std::time::Instant::now(),
                });
                return Ok(());
            }
        };
        node.waiting = None;
        if let Some(d) = node.store.claim_for(node.config.backend(), &model, at)? {
            let q = d.question.clone();
            self.launch(&mut node, q, Some(d), permit);
        }
        Ok(())
    }
    pub(super) fn launch(
        &self,
        node: &mut Node,
        q: Question,
        dispatch: Option<Dispatch>,
        permit: Permit,
    ) {
        let (cancel, rx) = watch::channel(false);
        let id = dispatch
            .as_ref()
            .map_or_else(|| q.id.clone(), |d| d.id.clone());
        node.waiting = None;
        node.tickets.invalidate();
        let (preview, prefixes) = watch::channel(String::new());
        node.active = Some(Active {
            preview: dispatch.is_none().then_some(prefixes),
            peer: q.peer.clone(),
            id: id.clone(),
            cancel: cancel.clone(),
            scheduled: dispatch.is_some(),
        });
        let state = self.clone();
        let (slot, engine, cfg) = match &node.studio {
            Some(extra)
                if extra.config.accepts(&q)
                    && (dispatch.is_none() || node.store.plan_nine_enabled()) =>
            {
                (
                    extra.slot.clone(),
                    extra.engine.clone(),
                    extra.config.clone(),
                )
            }
            _ => (node.slot.clone(), node.engine.clone(), node.config.clone()),
        };
        tokio::spawn(async move {
            let mut task = tokio::spawn(leased(
                slot,
                permit,
                cfg,
                engine,
                q,
                rx,
                cancel.clone(),
                preview,
            ));
            let result = if let Some(d) = &dispatch {
                // Deadline is also checked on commit. Always wait for slot cleanup.
                let until = Duration::from_secs(
                    d.deadline
                        .saturating_sub(now().unwrap_or(d.deadline))
                        .max(0) as u64,
                );
                tokio::select! {
                    result=&mut task=>result,
                    _=tokio::time::sleep(until)=>{cancel.send_replace(true);task.await}
                }
            } else {
                task.await
            };
            let (answer, released, fault) = result.unwrap_or((None, false, None));
            if let Ok(mut node) = state.lock() {
                let recorded = now().and_then(|at| match &dispatch {
                    Some(d) => node.store.finish_run(d, answer.as_deref(), released, at),
                    None => node
                        .store
                        .finish_detail(&id, answer.as_deref(), released, at, fault),
                });
                node.quarantined |= !released || recorded.is_err();
                node.active = None;
            }
        });
    }
}
pub(super) async fn scheduler(shared: Shared) {
    let mut tick = tokio::time::interval(Duration::from_millis(500));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tick.tick().await;
        let enabled = shared.lock().is_ok_and(|n| n.workspace_enabled);
        if shared.dispatch().await.is_err() || (enabled && shared.dispatch_workspace().is_err()) {
            if let Ok(mut node) = shared.lock() {
                node.quarantined = true;
            }
            return;
        }
    }
}
