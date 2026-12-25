//! Binding of the process-independent scheduler to this authenticated Host.
//! A wakeup is never a substitute for model, workspace or receipt validation.
use super::*;
use crate::host::{collaboration, studio};
use orange_agent_host::{
    journal::Claim,
    scheduler::{Backend, Control, Due, Outcome},
};
use std::time::Duration;

pub(super) struct Desktop(pub String);
fn code(e: BridgeError) -> String {
    e.code
}
impl Backend for Desktop {
    async fn take(&self, allow_local: bool) -> Outcome<(Option<Claim>, Option<i64>)> {
        studio::queue::take(self.0.clone(), allow_local)
            .await
            .map_err(code)
    }
    async fn execute(&self, claim: Claim) -> Outcome<()> {
        studio::queue::execute(self.0.clone(), claim)
            .await
            .map(|_| ())
            .map_err(code)
    }
    async fn due(&self) -> Outcome<Vec<Due>> {
        collaboration::list(self.0.clone())
            .await
            .map_err(code)?
            .into_iter()
            .filter(|m| m.automatic && m.state == "active")
            .map(|m| {
                Ok(Due {
                    id: m.id,
                    revision: m.revision,
                    start: m
                        .start_unix
                        .parse()
                        .map_err(|_| "MISSION_STORAGE".to_string())?,
                })
            })
            .collect()
    }
    async fn advance(&self, due: &Due) -> Outcome<(String, bool)> {
        let m = collaboration::advance(self.0.clone(), due.id.clone(), due.revision.clone(), true)
            .await
            .map_err(code)?;
        Ok((m.revision, m.state == "active"))
    }
    async fn pause(&self, id: &str, revision: &str) -> Outcome<String> {
        collaboration::control(
            self.0.clone(),
            id.to_string(),
            revision.to_string(),
            "pause".into(),
        )
        .await
        .map(|m| m.revision)
        .map_err(code)
    }
}

pub(crate) fn control(handle: &str) -> Result<Control, BridgeError> {
    let locked = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let s = locked
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?;
    Ok(s.dispatch.clone())
}

pub(crate) async fn updates(
    handle: String,
    after: String,
    wait_ms: u32,
) -> Result<crate::api::host::HostActivity, BridgeError> {
    use crate::api::host::{HostActivity, HostEvent, HostHold};
    let sequence = after.parse().map_err(|_| failure("HOST_INVALID_CURSOR"))?;
    let current = control(&handle)?;
    let update = current
        .wait(sequence, Duration::from_millis(wait_ms.into()))
        .await;
    control(&handle)?;
    let view = update.snapshot;
    Ok(HostActivity {
        sequence: view.sequence.to_string(),
        reset: update.reset,
        suspended: view.suspended,
        active_jobs: view.active.len() as u32,
        running_id: view.running.as_ref().map(|r| r.id.clone()),
        running_revision: view.running.map(|r| r.revision),
        pause_requested: view.pause_requested,
        blocked: view
            .blocked
            .into_iter()
            .map(|(id, (revision, code))| HostHold { id, revision, code })
            .collect(),
        events: update
            .events
            .into_iter()
            .map(|e| HostEvent {
                sequence: e.sequence.to_string(),
                kind: e.kind,
                id: e.id,
                revision: e.revision,
            })
            .collect(),
        issue: view.issue,
    })
}
