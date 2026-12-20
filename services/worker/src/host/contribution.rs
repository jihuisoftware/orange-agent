//! Local authority only. The server can further restrict offers, never relax
//! these inputs. No raw activity timestamps are persisted or transmitted.
use serde::Deserialize;
use std::time::{Duration, Instant, SystemTime};

fn default_idle() -> u16 {
    10
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
#[serde(tag = "mode", rename_all = "snake_case", deny_unknown_fields)]
pub enum Contribution {
    Automatic {
        #[serde(default = "default_idle")]
        idle_minutes: u16,
    },
    Manual {},
    Continuous {},
}
impl Default for Contribution {
    fn default() -> Self {
        Self::Automatic {
            idle_minutes: default_idle(),
        }
    }
}
impl Contribution {
    pub(super) fn valid(&self) -> bool {
        !matches!(self, Self::Automatic{idle_minutes} if !(1..=1440).contains(idle_minutes))
    }
}

#[derive(Clone, Copy, Default)]
struct Observation {
    ac: Option<bool>,
    idle: Option<u64>,
}

impl Observation {
    fn state(self, minutes: u16) -> &'static str {
        match (self.ac, self.idle) {
            (None, _) => "power_unavailable",
            (Some(false), _) => "on_battery",
            (_, None) => "idle_unavailable",
            (_, Some(seconds)) if seconds < u64::from(minutes) * 60 => "user_active",
            _ => "ready_auto",
        }
    }
}

#[cfg(any(target_os = "macos", test))]
fn ac(bytes: &[u8]) -> Option<bool> {
    match std::str::from_utf8(bytes).ok()?.lines().next()?.trim() {
        "Now drawing from 'AC Power'" => Some(true),
        "Now drawing from 'Battery Power'" | "Now drawing from 'UPS Power'" => Some(false),
        _ => None,
    }
}

#[cfg(any(target_os = "macos", test))]
fn idle(bytes: &[u8]) -> Option<u64> {
    let mut fields = std::str::from_utf8(bytes)
        .ok()?
        .lines()
        .filter_map(|line| line.trim().strip_prefix("\"HIDIdleTime\" = "));
    let raw = fields.next()?;
    if fields.next().is_some() || raw.is_empty() || !raw.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let nanos = raw.parse::<u64>().ok()?;
    // Reject sentinel or implausible counter values.
    (nanos < 3_155_760_000_000_000_000).then_some(nanos / 1_000_000_000)
}

#[cfg(target_os = "macos")]
async fn observe() -> Observation {
    use crate::probe_command::read;
    use std::path::Path;
    let timeout = Duration::from_millis(850);
    let (power, hid) = tokio::join!(
        read(Path::new("/usr/bin/pmset"), &["-g", "batt"], timeout),
        read(
            Path::new("/usr/sbin/ioreg"),
            &["-r", "-c", "IOHIDSystem", "-d", "1", "-l"],
            timeout
        )
    );
    Observation {
        ac: power.ok().as_deref().and_then(ac),
        idle: hid.ok().as_deref().and_then(idle),
    }
}

#[cfg(any(target_os = "linux", test))]
mod linux;
#[cfg(target_os = "linux")]
use linux::observe;

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
async fn observe() -> Observation {
    Observation::default()
}

/// Non-authorizing CLI diagnostic. Never report the local idle time.
pub async fn probe_contribution() -> serde_json::Value {
    let observation = observe().await;
    serde_json::json!({"version":1,"automatic_state":observation.state(default_idle()),
        "idle_supported":observation.idle.is_some(),"power_supported":observation.ac.is_some(),
        "default_idle_minutes":default_idle(),"admission_granted":false})
}

pub(super) struct Gate {
    policy: Contribution,
    armed: bool,
    previous: Option<(Instant, SystemTime)>,
}
impl Gate {
    pub(super) fn new(policy: Contribution, armed: bool) -> Self {
        Self {
            policy,
            armed,
            previous: None,
        }
    }
    fn decide(&mut self, data: Observation, clock: (Instant, SystemTime)) -> &'static str {
        let discontinuity = self.previous.replace(clock).is_some_and(|(mono, wall)| {
            let Ok(delta) = clock.1.duration_since(wall) else {
                return true;
            };
            let Some(elapsed) = clock.0.checked_duration_since(mono) else {
                return true;
            };
            delta > Duration::from_secs(6)
                || elapsed > Duration::from_secs(6)
                || elapsed.abs_diff(delta) > Duration::from_secs(2)
        });
        if discontinuity {
            self.armed = false;
            return "checking";
        }
        match self.policy {
            Contribution::Manual {} if self.armed => "ready_manual",
            Contribution::Manual {} => "manual_wait",
            Contribution::Continuous {} => "ready_continuous",
            Contribution::Automatic { idle_minutes } => data.state(idle_minutes),
        }
    }
    pub(super) async fn sample(&mut self) -> &'static str {
        let start = Instant::now();
        let data = if matches!(self.policy, Contribution::Automatic { .. }) {
            observe().await
        } else {
            Observation::default()
        };
        let state = self.decide(data, (Instant::now(), SystemTime::now()));
        if start.elapsed() > Duration::from_secs(1) {
            "checking"
        } else {
            state
        }
    }
    // Consume a manual allowance at the reservation boundary. Reconnects,
    // retries or supervisor failures cannot mint a replacement allowance.
    pub(super) fn consume(&mut self, state: &str) -> bool {
        let permitted = match self.policy {
            Contribution::Automatic { .. } => state == "ready_auto",
            Contribution::Continuous {} => state == "ready_continuous",
            Contribution::Manual {} => state == "ready_manual" && self.armed,
        };
        if permitted {
            self.armed = false;
        }
        permitted
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn defaults_require_both_ac_and_ten_idle_minutes() {
        assert_eq!(
            Contribution::default(),
            serde_json::from_str(r#"{"mode":"automatic"}"#).unwrap()
        );
        for minutes in [0, 1441] {
            assert!(
                !Contribution::Automatic {
                    idle_minutes: minutes
                }
                .valid()
            );
        }
        for bad in [
            r#"{"mode":"always"}"#,
            r#"{"mode":"manual","armed":true}"#,
            r#"{"mode":"automatic","ac":false}"#,
        ] {
            assert!(serde_json::from_str::<Contribution>(bad).is_err());
        }
        for (ac, idle, expected) in [
            (None, Some(800), "power_unavailable"),
            (Some(false), Some(600), "on_battery"),
            (Some(true), None, "idle_unavailable"),
            (Some(true), Some(599), "user_active"),
            (Some(true), Some(600), "ready_auto"),
        ] {
            assert_eq!(Observation { ac, idle }.state(10), expected);
        }
    }
    #[test]
    fn no_assumed_power_or_activity_on_ambiguous_output() {
        assert_eq!(ac(b"Now drawing from 'AC Power'\n"), Some(true));
        assert_eq!(ac(b"Now drawing from 'Battery Power'\n"), Some(false));
        assert_eq!(ac(b"unknown AC Power"), None);
        assert_eq!(idle(b"  \"HIDIdleTime\" = 599999999999"), Some(599));
        assert_eq!(idle(b"  \"HIDIdleTime\" = 600000000000"), Some(600));
        assert_eq!(idle(b"\"HIDIdleTime\" = 18446744073709551615"), None);
        assert_eq!(idle(b"\"HIDIdleTime\" = 1\n\"HIDIdleTime\" = 2"), None);
    }
    #[test]
    fn user_return_and_battery_before_reservation_veto_an_earlier_offer() {
        let mut g = Gate::new(Contribution::default(), false);
        let sample = || (Instant::now(), SystemTime::now());
        let mut data = Observation {
            ac: Some(true),
            idle: Some(700),
        };
        assert_eq!(g.decide(data, sample()), "ready_auto");
        data.idle = Some(0);
        let fresh = g.decide(data, sample());
        assert!(!g.consume(fresh));
        data.idle = Some(900);
        data.ac = Some(false);
        let fresh = g.decide(data, sample());
        assert!(!g.consume(fresh));
    }
    #[test]
    fn manual_approval_is_volatile_and_spent_once() {
        let now = (Instant::now(), SystemTime::now());
        let mut gate = Gate::new(Contribution::Manual {}, true);
        assert_eq!(gate.decide(Observation::default(), now), "ready_manual");
        assert!(!gate.consume("ready_continuous"));
        assert!(!gate.consume("ready_auto"));
        assert!(gate.consume("ready_manual"));
        assert!(!gate.consume("ready_manual"));
        assert_eq!(gate.decide(Observation::default(), now), "manual_wait");
        let mut gate = Gate::new(Contribution::Manual {}, true);
        gate.decide(Observation::default(), now);
        let wake = (now.0, now.1 + Duration::from_secs(30));
        assert_eq!(gate.decide(Observation::default(), wake), "checking");
        assert_eq!(gate.decide(Observation::default(), wake), "manual_wait");
    }
}
