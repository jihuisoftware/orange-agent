//! Only the authenticated local socket can authorize this workflow. Source
//! text is materialized for preview or on a due tick, never in the timer.
use super::*;
use orange_agent_host::digest::Schedule;

impl State {
    pub(super) async fn preview_digest(&self, schedule: Schedule) -> Result<Value> {
        if !schedule.valid() {
            return Err("DIGEST_CALENDAR".into());
        }
        let _guard = self.admission.lock().await;
        let target = self.target(&schedule.target).await?;
        let (offer, prompts) =
            DaemonDigest::preview(self.handle.clone(), schedule.clone(), target.name)
                .await
                .map_err(code)?;
        for text in &prompts {
            if text.len() + schedule.limit as usize + 64 > target.context as usize {
                return Err("CHAT_LIMIT".into());
            }
        }
        let mut pending = self.digests.lock().await;
        pending.retain(|_, d| d.expires() > Instant::now());
        if pending.len() >= 8 {
            return Err("REVIEW_LIMIT".into());
        }
        let key = ticket();
        let review = offer.review(&key, &prompts);
        pending.insert(key, offer);
        Ok(review)
    }
    pub(super) async fn approve_digest(&self, key: String) -> Result<Value> {
        let _guard = self.admission.lock().await;
        let offer = self.digests.lock().await.remove(&key).ok_or_else(reject)?;
        if offer.expires() <= Instant::now() {
            return Err(reject());
        }
        self.target(offer.target()).await?;
        let id = offer.approve(self.handle.clone()).await.map_err(code)?;
        self.calendar
            .store(true, std::sync::atomic::Ordering::Release);
        Ok(json!({"id":id}))
    }

    // No timer can authorize a new provider, path, larger limit or fresh
    // outbound text. Busy resources may become available within the slot.
    pub(super) async fn digest_tick(&self) -> Result<()> {
        let Ok(_gate) = self.admission.try_lock() else {
            return Ok(());
        };
        let h = &self.handle;
        let ready = || async {
            Ok::<bool, String>(
                !*self.shutdown.borrow()
                    && !host::watch_host_activity(h.clone(), "0".into(), 0)
                        .await
                        .map_err(code)?
                        .suspended,
            )
        };
        if !ready().await? {
            return Ok(());
        }
        let (enabled, work) = DaemonDigest::due(h.clone()).await.map_err(code)?;
        self.calendar
            .store(enabled, std::sync::atomic::Ordering::Release);
        for due in work {
            if !ready().await? {
                break;
            }
            let owned = due.target.starts_with("peer-");
            if !owned && self.local.lock().await.auto_sleep {
                // Only wake an explicitly managed model that the inactivity
                // timer released, never one the user stopped.
                if self.wake_locked().await.is_err() {
                    due.hold(h.clone(), "DIGEST_TARGET".into())
                        .await
                        .map_err(code)?;
                    continue;
                }
            }
            let targets = match self.targets(owned).await {
                Ok(targets) => targets,
                Err(_) => {
                    due.hold(h.clone(), "DIGEST_TARGET".into())
                        .await
                        .map_err(code)?;
                    continue;
                }
            };
            let Some(target) = targets.into_iter().find(|t| t.key == due.target) else {
                due.hold(h.clone(), "DIGEST_TARGET".into())
                    .await
                    .map_err(code)?;
                continue;
            };
            if !target.available {
                continue;
            }
            if !ready().await? {
                break;
            }
            let result = due
                .clone()
                .dispatch(
                    h.clone(),
                    target.local,
                    target.peer,
                    target.network_review,
                    target.context,
                )
                .await;
            if let Err(error) = result {
                match error.code.as_str() {
                    // Stale cursor or concurrent withdrawal: no new effect.
                    "STUDIO_CHANGED" | "STUDIO_QUEUE_FULL" => (),
                    _ => due.hold(h.clone(), error.code).await.map_err(code)?,
                }
            }
        }
        Ok(())
    }
}
