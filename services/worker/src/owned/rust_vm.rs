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

const CARGO_LOG: usize = 128 * 1024;
pub(super) const SERIAL_LIMIT: usize = 2 * CARGO_LOG + 4096;

// Associate the transient test executable with its source before discarding
// Cargo's build metadata. Multiple packages can all have tests/rules.rs.
fn cargo_transcript(log: &str) -> Option<String> {
    use std::collections::{BTreeMap, BTreeSet};
    let mut artifacts = BTreeMap::new();
    let mut paths = BTreeSet::new();
    let mut built = false;
    let mut out = String::new();
    for line in log.lines() {
        if !built {
            if !line.starts_with('{') {
                if line.trim_start().starts_with("Running ") {
                    return None;
                }
                continue;
            }
            let row: serde_json::Value = serde_json::from_str(line).ok()?;
            match row["reason"].as_str()? {
                "compiler-artifact"
                    if row["profile"]["test"] == true && !row["executable"].is_null() =>
                {
                    let target = &row["target"];
                    let path = target["src_path"].as_str()?.strip_prefix("/project/")?;
                    let exe = row["executable"]
                        .as_str()?
                        .strip_prefix("/work/out/x86_64-unknown-linux-musl/debug/deps/")?;
                    let (stem, suffix) = exe.rsplit_once('-')?;
                    if stem.is_empty()
                        || !stem
                            .bytes()
                            .all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c))
                        || suffix.len() != 16
                        || !suffix
                            .bytes()
                            .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
                        || !super::workspace_wire::cargo_path(path)
                        || !path.ends_with(".rs")
                        || !paths.insert(path.to_owned())
                        || paths.len() > super::workspace_wire::CARGO_FILES
                    {
                        return None;
                    }
                    let kind = match target["kind"].as_array()?.first()?.as_str()? {
                        "lib" | "bin" => "unittests ",
                        "test" => "",
                        _ => return None,
                    };
                    if artifacts
                        .insert(exe.to_owned(), (kind, path.to_owned()))
                        .is_some()
                    {
                        return None;
                    }
                }
                "build-finished" => {
                    if row["success"] != true || artifacts.is_empty() {
                        return None;
                    }
                    built = true;
                }
                _ => (),
            }
            continue;
        }
        if let Some(header) = line.trim_start().strip_prefix("Running ") {
            let (label, binary) = header.strip_suffix(')')?.rsplit_once(" (")?;
            let binary = binary.strip_prefix("/work/").unwrap_or(binary);
            let exe = binary.strip_prefix("out/x86_64-unknown-linux-musl/debug/deps/")?;
            let (kind, path) = artifacts.remove(exe)?;
            let shown = label.strip_prefix(kind)?;
            let shown = shown.strip_prefix("/project/").unwrap_or(shown);
            if shown.is_empty()
                || (shown != path && !path.strip_suffix(shown).is_some_and(|p| p.ends_with('/')))
            {
                return None;
            }
            out.push_str(&format!("     Running {kind}/project/{path} ({binary})\n"));
        } else {
            out.push_str(line);
            out.push('\n');
        }
        if out.len() > 8192 {
            return None;
        }
    }
    (built && artifacts.is_empty()).then_some(out)
}

pub(super) fn cargo_report(bytes: &[u8]) -> Option<String> {
    let (compile, tests, log) = frame(bytes, "OA_CARGO_2 ", CARGO_LOG)?;
    let log = if compile == 0 {
        cargo_transcript(&log)?
    } else {
        log
    };
    let report = super::workspace_wire::CargoReport::from_guest(compile, tests, log)?;
    let body = serde_json::to_string(&report).ok()?;
    (body.len() <= super::workspace_wire::MAX_OUTPUT).then_some(body)
}
fn frame(bytes: &[u8], prefix: &str, limit: usize) -> Option<(i32, i32, String)> {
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
    if log.len() > limit || log.trim().is_empty() || fields.next().is_some() {
        return None;
    }
    Some((compile, tests, log))
}
pub(super) fn report(bytes: &[u8]) -> Option<String> {
    let (compile, tests, log) = frame(bytes, "OA_RUST_1 ", 8192)?;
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
    #[test]
    fn frozen_artifacts_bind_duplicate_relative_targets() {
        const DIR: &str = "out/x86_64-unknown-linux-musl/debug/deps";
        let artifact = |member: &str, id: &str| {
            serde_json::json!({
            "reason":"compiler-artifact","profile":{"test":true},
            "target":{"src_path":format!("/project/{member}/tests/shared.rs"),"kind":["test"]},
            "executable":format!("/work/{DIR}/shared-{id}")})
            .to_string()
        };
        let one = "abcdef0123456789";
        let two = "0123456789abcdef";
        let header = |id: &str| format!("     Running tests/shared.rs ({DIR}/shared-{id})\n");
        let log = format!(
            "{}\n{}\n{}\n{}{}",
            artifact("a", one),
            artifact("b", two),
            r#"{"reason":"build-finished","success":true}"#,
            header(two),
            header(one)
        );
        let result = super::cargo_transcript(&log).expect("matched targets");
        assert!(
            result
                .lines()
                .next()
                .unwrap()
                .contains("/project/b/tests/shared.rs")
        );
        assert!(
            result
                .lines()
                .last()
                .unwrap()
                .contains("/project/a/tests/shared.rs")
        );
        for bad in [
            log.replace(one, two),
            log.replace("b/tests", "a/tests"),
            log.replace("b/tests", "../tests"),
            log.replace("Running tests", "Running src"),
            log.replace(&header(one), ""),
            log.replace(&header(two), &header(one)),
            log.replace("success\":true", "success\":false"),
            format!("{log}{}", "x".repeat(8192)),
        ] {
            assert!(super::cargo_transcript(&bad).is_none());
        }
    }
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
