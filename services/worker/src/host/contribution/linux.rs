//! Local observations only. Never read the user's input events, applications,
//! process command lines, display contents, or individual session identifiers.
use std::{
    fs::{File, read_dir},
    io::Read,
    path::Path,
};

fn field(path: &Path, name: &str) -> Option<String> {
    let mut value = String::new();
    File::open(path.join(name))
        .ok()?
        .take(64)
        .read_to_string(&mut value)
        .ok()?;
    let value = value.strip_suffix('\n')?;
    if value.is_empty() || value.contains(['\r', '\n']) {
        return None;
    }
    Some(value.to_string())
}

fn external_power(root: &Path) -> Option<bool> {
    let mut line = None;
    let mut battery = false;
    for (i, item) in read_dir(root).ok()?.enumerate() {
        if i >= 64 {
            return None;
        }
        let dir = item.ok()?.path();
        if dir.join("scope").try_exists().ok()? && field(&dir, "scope")? == "Device" {
            continue;
        }
        match field(&dir, "type")?.as_str() {
            "Mains" | "USB_PD" | "USB_C" | "USB_PD_DRP" => {
                let on = match field(&dir, "online")?.as_str() {
                    "0" => false,
                    "1" => true,
                    _ => return None,
                };
                line = Some(line.unwrap_or(false) || on);
            }
            "Battery" | "UPS" => match field(&dir, "status")?.as_str() {
                "Discharging" => battery = true,
                "Charging" | "Full" | "Not charging" => {}
                _ => return None,
            },
            _ => {}
        }
    }
    if battery { Some(false) } else { line }
}

fn idle_duration(bytes: &[u8], now_us: u64) -> Option<u64> {
    // logind reports aggregate idle and the monotonic instant of transition.
    let mut fields = std::str::from_utf8(bytes).ok()?.lines();
    let idle = match fields.next()? {
        "b true" => true,
        "b false" => false,
        _ => return None,
    };
    let raw = fields.next()?.strip_prefix("t ")?;
    if fields.next().is_some() || !raw.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let since = raw.parse::<u64>().ok()?;
    if !idle {
        return Some(0);
    }
    if since == 0 {
        return None;
    }
    now_us.checked_sub(since).map(|elapsed| elapsed / 1_000_000)
}

#[cfg(target_os = "linux")]
pub(super) async fn observe() -> super::Observation {
    use crate::probe_command::read;
    use rustix::time::{ClockId, clock_gettime};
    use std::time::Duration;
    let deadline = Duration::from_millis(800);
    let power =
        tokio::task::spawn_blocking(|| external_power(Path::new("/sys/class/power_supply")));
    let query = read(
        Path::new("/usr/bin/busctl"),
        &[
            "--address=unix:path=/run/dbus/system_bus_socket",
            "--no-pager",
            "--auto-start=no",
            "get-property",
            "org.freedesktop.login1",
            "/org/freedesktop/login1",
            "org.freedesktop.login1.Manager",
            "IdleHint",
            "IdleSinceHintMonotonic",
        ],
        deadline,
    );
    let (ac, info) = tokio::join!(tokio::time::timeout(deadline, power), query);
    let t = clock_gettime(ClockId::Monotonic);
    let us = u64::try_from(t.tv_sec)
        .ok()
        .and_then(|s| s.checked_mul(1_000_000))
        .and_then(|s| s.checked_add(u64::try_from(t.tv_nsec).ok()? / 1000));
    super::Observation {
        ac: ac.ok().and_then(Result::ok).flatten(),
        idle: info.ok().and_then(|b| idle_duration(&b, us?)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::{create_dir, write};
    #[test]
    fn aggregate_idle_only_accepts_elapsed_monotonic_microseconds() {
        assert_eq!(idle_duration(b"b true\nt 1000000\n", 601000000), Some(600));
        assert_eq!(idle_duration(b"b false\nt 1000000\n", 601000000), Some(0));
        for bad in [
            "b true\nt 0",
            "b true\nt 999999999",
            "b true\nt 1\nt 3",
            "b true\nt -1",
            "b true\nt 2.0",
            "b true",
            "b 1\nt 1",
        ] {
            assert_eq!(idle_duration(bad.as_bytes(), 601000000), None);
        }
    }
    #[test]
    fn device_batteries_and_ambiguous_power_never_authorize_contribution() {
        let tmp = tempfile::tempdir().expect("scratch");
        let root = tmp.path();
        assert_eq!(external_power(root), None);
        let ac = root.join("AC");
        create_dir(&ac).unwrap();
        write(ac.join("type"), "Mains\n").unwrap();
        write(ac.join("online"), "1\n").unwrap();
        let battery = root.join("BAT");
        create_dir(&battery).unwrap();
        write(battery.join("type"), "Battery\n").unwrap();
        write(battery.join("status"), "Discharging\n").unwrap();
        assert_eq!(external_power(root), Some(false));
        write(battery.join("scope"), "Device\n").unwrap();
        assert_eq!(external_power(root), Some(true));
        write(ac.join("online"), "0\n").unwrap();
        assert_eq!(external_power(root), Some(false));
        write(ac.join("online"), "1\n0\n").unwrap();
        assert_eq!(external_power(root), None);
    }
}
