//! Owner-only lifecycle controls. A status probe never connects to a device,
//! loads weights, resumes work, or returns individual tasks to the terminal.
use super::*;

fn report(instance: &str, value: &Value) -> Result<Value> {
    let jobs = value["jobs"].as_array().ok_or_else(reject)?;
    let count = |phase: &str| jobs.iter().filter(|row| row["phase"] == phase).count();
    Ok(json!({
        "instance":instance,
        "protocol":VERSION,
        "suspended":value["suspended"],
        "local":value["local"]["state"],
        "owned_enabled":value["owned"],
        "missions_enabled":value["missions"],
        "running":value["active"],
        "queued":count("queued"),
        "unconfirmed":count("unknown"),
        "mission_running":value["mission_running"],
        "blocked":value["blocked"],
        "scheduler_issue":value["scheduler_issue"]
    }))
}

pub(super) async fn health(profile: &Path) -> Result<()> {
    let reply = ipc::exchange(profile, None, Command::Status)
        .await
        .map_err(transport)?;
    if let Some(e) = reply.error {
        return Err(e);
    }
    println!("{}", report(&reply.instance, &reply.value)?);
    Ok(())
}

pub(super) async fn stop(profile: &Path, instance: &str) -> Result<()> {
    if !Uuid::parse_str(instance).is_ok_and(|id| id.to_string() == instance) {
        return Err(reject());
    }
    let reply = ipc::exchange(profile, Some(instance.to_owned()), Command::Shutdown)
        .await
        .map_err(transport)?;
    if let Some(e) = reply.error {
        return Err(e);
    }
    if reply.value["stopping"] != true {
        return Err(reject());
    }
    // Confirm socket removal, never signal an operating system PID or
    // repeat a shutdown if another process took over the profile.
    let socket = ipc::socket(profile).map_err(transport)?;
    for _ in 0..100 {
        match socket.symlink_metadata() {
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                println!("orange-agentd listener closed");
                return Ok(());
            }
            Err(e) => return Err(transport(e)),
            Ok(_) => tokio::time::sleep(Duration::from_millis(50)).await,
        }
    }
    Err("STOP_UNCONFIRMED".into())
}

impl State {
    // Recheck after acquiring the lock: a previous owner may have closed
    // admission while this request was waiting for a model transition.
    fn ensure_open(&self) -> Result<()> {
        if self.closing.load(std::sync::atomic::Ordering::Acquire) {
            return Err("SERVICE_STOPPING".into());
        }
        Ok(())
    }

    pub(super) async fn admit(&self) -> Result<tokio::sync::MutexGuard<'_, ()>> {
        let gate = self.admission.lock().await;
        self.ensure_open()?;
        Ok(gate)
    }
    pub(super) fn try_admit(&self) -> Result<tokio::sync::MutexGuard<'_, ()>> {
        let gate = self.admission.try_lock().map_err(|_| "MODEL_BUSY")?;
        self.ensure_open()?;
        Ok(gate)
    }
    pub(super) async fn request_stop(&self) -> Result<Value> {
        let _gate = self.admit().await?;
        let h = self.handle.clone();
        host::control_host_dispatch(h.clone(), "suspend".into(), None, None)
            .await
            .map_err(code)?;
        // A claim may already be in the journal before the scheduler publishes
        // its activity snapshot. Check both while new dispatch is suspended.
        let jobs = self.jobs().await?;
        let view = host::watch_host_activity(h, "0".into(), 0)
            .await
            .map_err(code)?;
        if !view.suspended
            || view.active_jobs != 0
            || view.running_id.is_some()
            || jobs
                .iter()
                .any(|j| matches!(j.phase.as_str(), "running" | "stopping"))
        {
            return Err("DRAINING".into());
        }
        self.closing
            .store(true, std::sync::atomic::Ordering::Release);
        Ok(json!({"stopping":true}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn health_contains_only_counters_and_owner_instance() {
        let summary=report("owner",&json!({"jobs":[{"phase":"queued","id":"private"},{"phase":"unknown","model":"private"}],
            "local":{"state":"attached","instance_id":"private"},"suspended":true,
            "mission_running":true,"blocked":1,"scheduler_issue":false})).unwrap();
        assert_eq!(summary["queued"], 1);
        assert_eq!(summary["unconfirmed"], 1);
        assert_eq!(summary["local"], "attached");
        assert!(!summary.to_string().contains("private"));
    }
}
