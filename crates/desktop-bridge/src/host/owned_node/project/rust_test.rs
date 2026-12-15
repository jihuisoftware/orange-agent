//! Validate the report separately from the transport receipt. A completed
//! upload or VM execution by itself is never evidence that tests passed.
use super::super::workspace_wire::{MAX_INPUTS, rust_source};
use super::{Result, changed, invalid};
use serde::Deserialize;

pub(super) const PIN: &str = "489351039a52cb764b2735d63c00de8f708eb011f638500f51c30fba319770c3";

pub(super) fn selection(paths: &[String], delay: u32) -> Result<()> {
    if !(2..=MAX_INPUTS + 1).contains(&paths.len())
        || delay > 82800
        || paths[0] != "src/lib.rs"
        || !paths[1..].iter().all(|p| rust_source(p))
    {
        return Err(invalid());
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Report {
    version: u8,
    pub verdict: String,
    pub log: String,
}

pub(super) fn report(text: &str) -> Result<Report> {
    let r: Report = serde_json::from_str(text).map_err(|_| changed())?;
    if r.version != 1
        || r.log.len() > 8192
        || r.log.trim().is_empty()
        || r.log.chars().any(|c| {
            (c.is_control() && !matches!(c, '\n' | '\t' | '\r'))
                || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
        })
    {
        return Err(changed());
    }
    match r.verdict.as_str() {
        "compile_error" | "test_failed" | "incomplete" => (),
        "passed" => {
            let summary = r
                .log
                .lines()
                .rev()
                .find(|line| !line.trim().is_empty())
                .and_then(|s| s.strip_prefix("test result: ok. "))
                .and_then(|s| {
                    s.split_once(" passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;")
                })
                .ok_or_else(changed)?;
            let n = summary.0.parse::<u32>().map_err(|_| changed())?;
            let unit = if n == 1 { "test" } else { "tests" };
            if n == 0
                || r.log.lines().find(|s| !s.trim().is_empty())
                    != Some(format!("running {n} {unit}").as_str())
                || r.log
                    .lines()
                    .filter(|s| s.starts_with("test ") && s.ends_with(" ... ok"))
                    .count()
                    != n as usize
            {
                return Err(changed());
            }
        }
        _ => return Err(changed()),
    }
    Ok(r)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn requires_explicit_crate_root_and_bounded_start() {
        let mut files = vec!["src/lib.rs".to_owned(), "src/nested/mod.rs".to_owned()];
        assert!(selection(&files, 82800).is_ok());
        assert!(selection(&files, 82801).is_err());
        assert!(selection(&files[..1], 0).is_err());
        for bad in [
            "lib.rs",
            "Cargo.toml",
            "src/lib.rs",
            "other/example.rs",
            "src/a.rs/b.rs",
        ] {
            files[1] = bad.into();
            assert!(selection(&files, 0).is_err());
        }
        files.swap(0, 1);
        assert!(selection(&files, 0).is_err());
    }
    #[test]
    fn never_promote_empty_ignored_or_contradictory_reports() {
        let valid = "\nrunning 1 test\ntest calc ... ok\n\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s\n";
        let data =
            |log: &str| serde_json::json!({"version":1,"verdict":"passed","log":log}).to_string();
        assert!(report(&data(valid)).is_ok());
        for log in [
            valid.replace("1 passed", "0 passed"),
            valid.replace("0 ignored", "1 ignored"),
            valid.replace("1 test", "2 tests"),
            valid.replace(" ... ok", " ... FAILED"),
            "\u{1b}[0m".to_owned(),
            "x".repeat(8193),
        ] {
            assert!(report(&data(&log)).is_err());
        }
        assert!(
            report(
                &data(valid)
                    .replace("1,", "2,")
                    .replace("\"version\":1", "\"version\":2")
            )
            .is_err()
        );
        assert!(report(&data(valid).replace("{", "{\"unexpected\":true,")).is_err());
        for verdict in ["compile_error", "test_failed", "incomplete"] {
            assert_eq!(
                report(
                    &serde_json::json!({"version":1,"verdict":verdict,"log":"test failed"})
                        .to_string()
                )
                .expect("report")
                .verdict,
                verdict
            );
        }
    }
}
