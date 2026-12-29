//! Explicit delegation to this local daemon. No guest command can reach this
//! dispatcher. The UI can submit an objective, never arbitrary role programs.
use super::*;
use orange_desktop_bridge::{
    DaemonMission,
    api::collaboration::{self, Mission},
};

pub(super) struct Preview {
    pub(super) until: Instant,
    plan: DaemonMission,
    target: Option<String>,
}

pub(super) struct Step {
    id: String,
    revision: String,
    token: String,
    review: String,
    digest: String,
}

fn device(m: &Mission) -> bool {
    m.model_id.starts_with("owned-9b:")
}

fn view(m: &Mission) -> Value {
    // Do not expose the model's internal request handles or approval hashes.
    let steps = m
        .plan
        .assignments
        .iter()
        .zip(&m.progress)
        .map(|(a, p)| {
            json!({
                "slot":a.slot,"inputs":a.inputs,"instruction":a.instruction,
                "required":a.required_text,"limit":a.limit,
                "state":p.state,"issue":p.issue,"output":p.output,
                "attempts":p.attempts,"spent":p.spent
            })
        })
        .collect::<Vec<_>>();
    json!({"device":device(m),"id":m.id,"revision":m.revision,"objective":m.plan.objective,"model":m.model_label,
        "state":m.state,"budget":m.plan.budget,"spent":m.spent,"steps":steps,
        "window":m.plan.window_seconds,"expires":m.expires_unix,
        "conflicts":m.merge_conflicts})
}

impl State {
    pub(super) async fn discard_step(&self, token: &str) -> Result<()> {
        let old = self.step.lock().await.take_if(|v| v.token == token);
        if let Some(old) = old {
            orange_desktop_bridge::api::owned_node::discard_owned_review(
                self.handle.clone(),
                old.review,
            )
            .await
            .map_err(code)?;
        }
        Ok(())
    }

    async fn checked_device(&self, id: &str, revision: &str, sending: bool) -> Result<()> {
        if !self.owned {
            return Err("OWNED_DISABLED".into());
        }
        let m = DaemonMission::inspect(self.handle.clone(), id.into())
            .await
            .map_err(code)?;
        if !device(&m)
            || m.revision != revision
            || m.state != if sending { "active" } else { "uncertain" }
        {
            return Err("MISSION_CHANGED".into());
        }
        if sending
            && host::watch_host_activity(self.handle.clone(), "0".into(), 0)
                .await
                .map_err(code)?
                .suspended
        {
            return Err("DISPATCH_PAUSED".into());
        }
        Ok(())
    }

    pub(super) async fn mission(&self, cmd: Command) -> Result<Value> {
        if !self.missions {
            return Err("MISSIONS_DISABLED".into());
        }
        let h = self.handle.clone();
        match cmd {
            Command::PreviewMission { .. } | Command::PreviewDeviceMission { .. } => {
                let _gate = self.admit().await?;
                let (plan, target) = match cmd {
                    Command::PreviewMission { objective } => (
                        DaemonMission::preview(h, objective).await.map_err(code)?,
                        None,
                    ),
                    Command::PreviewDeviceMission { target, objective }
                        if self.owned && target.starts_with("peer-") =>
                    {
                        let route = self.target(&target).await?;
                        let peer = route.peer.ok_or_else(reject)?;
                        (
                            DaemonMission::preview_device(h, objective, peer.peer)
                                .await
                                .map_err(code)?,
                            Some(target),
                        )
                    }
                    _ => return Err("OWNED_DISABLED".into()),
                };
                let mut plans = self.plans.lock().await;
                plans.retain(|_, v| v.until > Instant::now());
                if plans.len() >= 8 {
                    return Err("REVIEW_LIMIT".into());
                }
                let key = ticket();
                let reply = json!({"ticket":key,"plan":view(plan.plan()),"target":target,"valid_seconds":90});
                plans.insert(
                    key,
                    Preview {
                        plan,
                        target,
                        until: Instant::now() + Duration::from_secs(90),
                    },
                );
                Ok(reply)
            }
            Command::DelegateMission { ticket } => {
                let _gate = self.admit().await?;
                let offer = self
                    .plans
                    .lock()
                    .await
                    .remove(&ticket)
                    .filter(|v| v.until > Instant::now())
                    .ok_or_else(reject)?;
                if let Some(target) = &offer.target {
                    let peer = self.target(target).await?.peer.ok_or_else(reject)?;
                    if offer.plan.plan().model_id != format!("owned-9b:{}", peer.peer)
                        || offer.until <= Instant::now()
                    {
                        return Err(reject());
                    }
                }
                let m = offer.plan.submit(h.clone()).await.map_err(code)?;
                host::control_host_dispatch(h, "refresh".into(), None, None)
                    .await
                    .map_err(code)?;
                Ok(view(&m))
            }
            Command::ReviewMissionStep { id, revision } => {
                let _gate = self.admit().await?;
                self.checked_device(&id, &revision, true).await?;
                let review =
                    collaboration::review_device_assignment(h, id.clone(), revision.clone())
                        .await
                        .map_err(code)?;
                let token = ticket();
                let payload = json!({"id":id,"revision":revision,"ticket":token,"question":review.question,
                    "limit":review.output_limit,"expires":review.expires_unix,"endpoint":review.endpoint,
                    "backend":review.backend,"model_sha256":review.model_sha256,"path":review.path_label});
                *self.step.lock().await = Some(Step {
                    id,
                    revision,
                    token,
                    review: review.review_id,
                    digest: review.digest,
                });
                Ok(payload)
            }
            Command::ConfirmMissionStep {
                id,
                revision,
                ticket,
            } => {
                let _gate = self.admit().await?;
                let step = self
                    .step
                    .lock()
                    .await
                    .take_if(|p| p.id == id && p.revision == revision && p.token == ticket)
                    .ok_or_else(reject)?;
                self.checked_device(&id, &revision, true).await?;
                let sent = orange_desktop_bridge::api::owned_node::confirm_owned_action(
                    h.clone(),
                    step.review.clone(),
                    step.digest,
                )
                .await;
                let after = DaemonMission::inspect(h, id).await.map_err(code)?;
                if !after
                    .progress
                    .iter()
                    .any(|p| p.request.as_ref() == Some(&step.review))
                {
                    return Err(sent.err().map(code).unwrap_or_else(reject));
                }
                Ok(view(&after))
            }
            Command::SyncMissionStep { id, revision } => {
                let _gate = self.admit().await?;
                self.checked_device(&id, &revision, false).await?;
                collaboration::sync_device_assignment(h.clone(), id.clone(), revision)
                    .await
                    .map_err(code)?;
                Ok(view(&DaemonMission::inspect(h, id).await.map_err(code)?))
            }
            Command::DelegatedMissions {} => {
                let rows = collaboration::list_missions(h).await.map_err(code)?;
                Ok(json!(
                    rows.into_iter()
                        .map(|m| json!({"id":m.id,"title":m.title,
                    "state":m.state,"completed":m.completed,"total":m.total}))
                        .collect::<Vec<_>>()
                ))
            }
            Command::InspectMission { id } => {
                let m = DaemonMission::inspect(h.clone(), id).await.map_err(code)?;
                let mut item = view(&m);
                let frame = host::watch_host_activity(h, "0".into(), 0)
                    .await
                    .map_err(code)?;
                item["can_end_uncertain"] = json!(
                    !device(&m)
                        && m.state == "uncertain"
                        && frame.running_id.as_deref() != Some(&m.id)
                );
                item["hold"] = json!(
                    frame
                        .blocked
                        .iter()
                        .find(|b| b.id == m.id && b.revision == m.revision)
                        .map(|b| &b.code)
                );
                Ok(item)
            }
            Command::ControlMission {
                id,
                revision,
                action,
                proof,
            } => {
                let _gate = self.admit().await?;
                if action == "end_uncertain" {
                    let frame = host::watch_host_activity(h.clone(), "0".into(), 0)
                        .await
                        .map_err(code)?;
                    if frame.running_id.as_deref() == Some(&id) {
                        return Err("MISSION_BUSY".into());
                    }
                }
                let preview = action == "preview_replan";
                let m = DaemonMission::control(h.clone(), id, revision, action, proof)
                    .await
                    .map_err(code)?;
                let mut item = view(&m);
                if preview {
                    item["proof"] = json!(m.approval);
                } else {
                    host::control_host_dispatch(h, "refresh".into(), None, None)
                        .await
                        .map_err(code)?;
                }
                Ok(item)
            }
            _ => Err(reject()),
        }
    }
}
