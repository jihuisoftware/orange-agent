use super::*;

type Key = (String, String);

#[derive(Default)]
pub(super) struct ScheduleControl {
    running: Option<watch::Sender<bool>>,
    withdrawing: bool,
}

pub(crate) struct SchedulePermit {
    signals: Arc<Mutex<Signals>>,
    key: Key,
    withdrawal: bool,
    pub cancel: watch::Receiver<bool>,
}

impl Drop for SchedulePermit {
    fn drop(&mut self) {
        if let Ok(mut signals) = self.signals.lock()
            && let Some(slot) = signals.schedules.get_mut(&self.key)
        {
            if self.withdrawal {
                slot.withdrawing = false;
            } else {
                slot.running = None;
            }
            if slot.running.is_none() && !slot.withdrawing {
                signals.schedules.remove(&self.key);
            }
        }
    }
}

/// Reserve before queuing journal work. Withdrawal can stop a waiting model
/// even while the owner thread holds SQLite. Only a durable withdrawal acknowledges success.
pub(crate) fn schedule_permit(
    handle: &str,
    schedule: &str,
    grant: &str,
    withdrawal: bool,
) -> Result<SchedulePermit, BridgeError> {
    if ![schedule, grant].into_iter().all(|s| {
        uuid::Uuid::parse_str(s).is_ok_and(|u| u.get_version_num() == 4 && u.to_string() == s)
    }) {
        return Err(failure("INVALID_SCHEDULE_ADDRESS"));
    }
    let registry = SESSION.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    let signals = registry
        .as_ref()
        .filter(|s| s.view.handle == handle && !s.closed.load(Ordering::Acquire))
        .ok_or_else(|| failure("STALE_HOST_HANDLE"))?
        .signals
        .clone();
    drop(registry);
    reserve(signals, (schedule.to_owned(), grant.to_owned()), withdrawal)
}

fn reserve(
    signals: Arc<Mutex<Signals>>,
    key: Key,
    withdrawal: bool,
) -> Result<SchedulePermit, BridgeError> {
    let mut shared = signals.lock().map_err(|_| failure("HOST_INTERNAL"))?;
    if shared.schedules.len() >= 64 && !shared.schedules.contains_key(&key) {
        return Err(failure("HOST_BUSY"));
    }
    let slot = shared.schedules.entry(key.clone()).or_default();
    if slot.withdrawing || (!withdrawal && slot.running.is_some()) {
        return Err(failure("HOST_BUSY"));
    }
    let (tx, cancel) = watch::channel(false);
    if withdrawal {
        slot.withdrawing = true;
        if let Some(running) = &slot.running {
            running.send_replace(true);
        }
    } else {
        slot.running = Some(tx);
    }
    drop(shared);
    Ok(SchedulePermit {
        signals,
        key,
        withdrawal,
        cancel,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn withdraw_fences_only_the_matching_queued_tick_until_durable_work_returns() {
        let state = Arc::new(Mutex::new(Signals::default()));
        let key = ("schedule".to_owned(), "consent".to_owned());
        let other = ("schedule".to_owned(), "replacement".to_owned());
        let started = reserve(state.clone(), key.clone(), false).expect("admit first tick");
        let sibling = reserve(state.clone(), other, false).expect("separate grant");
        assert!(reserve(state.clone(), key.clone(), false).is_err());
        let withdrawal =
            reserve(state.clone(), key.clone(), true).expect("withdraw before actor is free");
        assert!(*started.cancel.borrow());
        assert!(!*sibling.cancel.borrow());
        assert!(reserve(state.clone(), key.clone(), false).is_err());
        drop(started);
        assert!(reserve(state.clone(), key.clone(), false).is_err());
        drop(withdrawal);
        let later =
            reserve(state.clone(), key, false).expect("durable journal rechecks later requests");
        assert!(!*later.cancel.borrow());
        drop(later);
        drop(sibling);
        assert!(state.lock().expect("registry").schedules.is_empty());
    }
}
