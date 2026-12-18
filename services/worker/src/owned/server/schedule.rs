use super::super::{
    run_wire::{Receipt as RunReceipt, Submit},
    store::Dispatch,
};
use super::*;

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
    Ok(Json(node.store.enqueue(
        &peer,
        &req,
        node.config.backend(),
        now()?,
    )?))
}
pub(super) async fn read(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<RunReceipt>> {
    let node = shared.lock()?;
    Ok(Json(node.store.run(&node.peer(&h)?, &id, now()?)?))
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
        let gpu = {
            let node = self.lock()?;
            let at = now()?;
            if node.active.is_some() || node.closing || node.quarantined {
                return Ok(());
            }
            node.store.expire_runs(at)?;
            if node.store.paused()? || !node.store.scheduled_due(at)? {
                return Ok(());
            }
            node.config.nvidia.clone()
        };
        // No step has been claimed yet. Preserve the original deadline and
        // durable queued state while another process holds the GPU.
        let Ok(permit) = Permit::acquire(gpu.as_ref()).await else {
            return Ok(());
        };

        let mut node = self.lock()?;
        if node.active.is_some() || node.closing || node.quarantined {
            return Ok(());
        }
        if let Some(d) = node.store.claim(node.config.backend(), now()?)? {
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
        node.tickets.invalidate();
        node.active = Some(Active {
            peer: q.peer.clone(),
            id: id.clone(),
            cancel: cancel.clone(),
            scheduled: dispatch.is_some(),
        });
        let (state, slot, engine, cfg) = (
            self.clone(),
            node.slot.clone(),
            node.engine.clone(),
            node.config.clone(),
        );
        tokio::spawn(async move {
            let mut task = tokio::spawn(leased(slot, permit, cfg, engine, q, rx, cancel.clone()));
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
            let (answer, released) = result.unwrap_or((None, false));
            if let Ok(mut node) = state.lock() {
                let recorded = now().and_then(|at| match &dispatch {
                    Some(d) => node.store.finish_run(d, answer.as_deref(), released, at),
                    None => node.store.finish(&id, answer.as_deref(), released, at),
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
