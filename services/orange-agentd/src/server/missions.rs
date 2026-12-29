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
    json!({"id":m.id,"revision":m.revision,"objective":m.plan.objective,"model":m.model_label,
        "state":m.state,"budget":m.plan.budget,"spent":m.spent,"steps":steps,
        "window":m.plan.window_seconds,"expires":m.expires_unix,
        "conflicts":m.merge_conflicts})
}

impl State {
    pub(super) async fn mission(&self, cmd: Command) -> Result<Value> {
        if !self.missions {
            return Err("MISSIONS_DISABLED".into());
        }
        let h = self.handle.clone();
        match cmd {
            Command::PreviewMission { objective } => {
                let _gate = self.admission.lock().await;
                let plan = DaemonMission::preview(h, objective).await.map_err(code)?;
                let mut plans = self.plans.lock().await;
                plans.retain(|_, v| v.until > Instant::now());
                if plans.len() >= 8 {
                    return Err("REVIEW_LIMIT".into());
                }
                let key = ticket();
                let reply = json!({"ticket":key,"plan":view(plan.plan()),"valid_seconds":90});
                plans.insert(
                    key,
                    Preview {
                        plan,
                        until: Instant::now() + Duration::from_secs(90),
                    },
                );
                Ok(reply)
            }
            Command::DelegateMission { ticket } => {
                let _gate = self.admission.lock().await;
                let offer = self
                    .plans
                    .lock()
                    .await
                    .remove(&ticket)
                    .filter(|v| v.until > Instant::now())
                    .ok_or_else(reject)?;
                let m = offer.plan.submit(h.clone()).await.map_err(code)?;
                host::control_host_dispatch(h, "refresh".into(), None, None)
                    .await
                    .map_err(code)?;
                Ok(view(&m))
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
                item["can_end_uncertain"] =
                    json!(m.state == "uncertain" && frame.running_id.as_deref() != Some(&m.id));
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
                let _gate = self.admission.lock().await;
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
