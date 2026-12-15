//! Owner-pinned, local-only KVM profile. Never run a submitted executable on the node.
use super::{Error, Result, wire::hex64};
use std::path::PathBuf;
#[derive(Clone)]
pub struct Profile {
    pub(super) dir: PathBuf,
    pin: String,
}
impl Profile {
    pub fn pin(&self) -> &str {
        &self.pin
    }
    pub fn open(dir: PathBuf, pin: String) -> Result<Self> {
        if !hex64(&pin) || !cfg!(all(target_os = "linux", target_arch = "x86_64")) {
            return Err(Error::Config);
        }
        let this = Self { dir, pin };
        #[cfg(target_os = "linux")]
        linux::verify(&this)?;
        Ok(this)
    }
}

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
pub use linux::launch;

pub(super) fn cargo_report(bytes: &[u8]) -> Option<String> {
    let (compile, tests, log) = frame(bytes, "OA_CARGO_1 ")?;
    let report = super::workspace_wire::CargoReport::from_guest(compile, tests, log)?;
    let body = serde_json::to_string(&report).ok()?;
    (body.len() <= super::workspace_wire::MAX_OUTPUT).then_some(body)
}
fn frame(bytes: &[u8], prefix: &str) -> Option<(i32, i32, String)> {
    let text = std::str::from_utf8(bytes).ok()?;
    let mut lines = text.lines().filter_map(|l| l.strip_prefix(prefix));
    let frame = lines.next()?.strip_suffix(" END")?;
    if lines.next().is_some() {
        return None;
    }
    let mut fields = frame.split(' ');
    let compile = fields.next()?.parse::<i32>().ok()?;
    let tests = fields.next()?.parse::<i32>().ok()?;
    let log = String::from_utf8(hex::decode(fields.next()?).ok()?).ok()?;
    if log.len() > 8192 || log.trim().is_empty() || fields.next().is_some() {
        return None;
    }
    Some((compile, tests, log))
}
pub(super) fn report(bytes: &[u8]) -> Option<String> {
    let (compile, tests, log) = frame(bytes, "OA_RUST_1 ")?;
    let verdict = match (compile, tests) {
        (1, -1) => "compile_error",
        (0, 101) => "test_failed",
        (0, 0) => {
            let summary = log
                .lines()
                .rev()
                .find(|s| !s.trim().is_empty())?
                .strip_prefix("test result: ok. ")?;
            let (count, rest) = summary.split_once(" passed; 0 failed; ")?;
            let n = count.parse::<u32>().ok()?;
            if n == 0 || !rest.starts_with("0 ignored; 0 measured; 0 filtered out;") {
                "incomplete"
            } else {
                "passed"
            }
        }
        _ => return None,
    };
    let report = serde_json::json!({"version":1,"verdict":verdict,"log":log}).to_string();
    (report.len() <= super::workspace_wire::MAX_OUTPUT).then_some(report)
}

#[cfg(test)]
mod tests {
    use super::report;
    fn encoded(c: i32, t: i32, body: &str) -> String {
        format!("OA_RUST_1 {c} {t} {} END\r\n", hex::encode(body))
    }
    #[test]
    fn classify_only_one_complete_guest_record() {
        let passed = encoded(
            0,
            0,
            "running 2 tests\ntest result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s\n",
        );
        for (data, expected) in [
            (passed.clone(), "passed"),
            (
                encoded(
                    0,
                    0,
                    "test result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;",
                ),
                "incomplete",
            ),
            (
                encoded(
                    0,
                    0,
                    "test result: ok. 1 passed; 0 failed; 1 ignored; 0 measured; 0 filtered out;",
                ),
                "incomplete",
            ),
            (encoded(1, -1, "error[E0308]"), "compile_error"),
            (encoded(0, 101, "failures: bounded"), "test_failed"),
        ] {
            let text = report(data.as_bytes()).expect("report");
            let value: serde_json::Value = serde_json::from_str(&text).expect("json");
            assert_eq!(value["verdict"], expected);
        }
        for data in [
            passed.repeat(2),
            encoded(0, 0, ""),
            encoded(0, 0, "no tests"),
            encoded(127, -1, "bad init"),
            encoded(0, 101, &"a".repeat(8193)),
            "OA_RUST_1 0 0 zz END".into(),
        ] {
            assert!(report(data.as_bytes()).is_none());
        }
    }
}
