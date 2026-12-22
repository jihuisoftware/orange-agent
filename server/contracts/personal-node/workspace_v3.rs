//! One immutable, virtual input tree and a single verified text output.
//! File names are guest labels. No host paths, environment or commands are accepted.
use super::wire::{digest, hex64, uuid4};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

pub const PROTOCOL: &str = "orange-owned-workspace-v3";
pub const PROFILE: &str = "wasmi-2.0.6-pure-frame-v1";
pub const RUST_VM: &str = "rustc-1.97.1-kvm-v1:";
pub const CARGO_PIN: &str = "bbf92a2eca027b5a06220515484d9a1b0572879dafbb9b7ab5f81b0d40dc1f74";
pub const CARGO_PROFILE: &str =
    "cargo-1.97.1-kvm-v2:bbf92a2eca027b5a06220515484d9a1b0572879dafbb9b7ab5f81b0d40dc1f74";
pub const CARGO_FILES: usize = 96;
pub const CARGO_TOTAL: u32 = 2 * 1024 * 1024;
pub const CRATE_PIN: &str = "8f42a60cbdf9a97f5d2305f08a87dc4e09308d1276d28c869c684d7777685682";
pub const CARGO_ARCHIVES: &[(&str, &str)] = &[
    ("itoa-1.0.18", CRATE_PIN),
    (
        "form_urlencoded-1.2.2",
        "cb4cb245038516f5f85277875cdaa4f7d2c9a0fa0468de06ed190163b1581fcf",
    ),
    (
        "percent-encoding-2.3.2",
        "9b4f627cb1b25917193a259e49bdad08f671f8d9708acfd5fe0a8c1455d87220",
    ),
    (
        "ryu-1.0.23",
        "9774ba4a74de5f7b1c1451ed6cd5285a32eddb5cccb8cc655a4e50009e06477f",
    ),
    (
        "memchr-2.8.3",
        "cf8baf1c55e62ffcace7a9f06f4bd9cd3f0c4beb022d3b367256b91b87513d98",
    ),
    (
        "base64-0.22.1",
        "72b3254f16251a8381aa12e40e3c4d2f0199f8c6508fbecb9d91f575e0fbb8c6",
    ),
    (
        "fnv-1.0.7",
        "3f9eec918d3f24069decb9af1554cad7c880e2da24a9afd88aca000531ab82c1",
    ),
];
pub fn rust_source(name: &str) -> bool {
    name.starts_with("src/")
        && name.ends_with(".rs")
        && name != "src/lib.rs"
        && !name
            .split('/')
            .take(name.split('/').count() - 1)
            .any(|part| part.ends_with(".rs"))
}
pub const MAX_FILE: u32 = 65536;
pub const MAX_INPUTS: usize = 16;
pub const MAX_TOTAL: u32 = 262144;
pub const MAX_OUTPUT: usize = 32768;
pub const FUEL: u64 = 10_000_000;
pub const MEMORY: usize = 4 * 1024 * 1024;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FileSpec {
    pub name: String,
    pub bytes: u32,
    pub sha256: String,
}
impl FileSpec {
    fn valid(&self) -> bool {
        self.bytes <= MAX_FILE
            && hex64(&self.sha256)
            && self.name.len() <= 160
            && self.name.split('/').count() <= 8
            && self.name.split('/').all(|part| {
                !part.is_empty()
                    && !part.starts_with('.')
                    && part
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
            })
    }
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Workspace {
    pub id: String,
    pub peer: String,
    pub device: String,
    pub profile: String,
    pub module: FileSpec,
    pub files: Vec<FileSpec>,
    pub required: String,
    pub approve_by: i64,
    pub start_at: i64,
    pub deadline: i64,
}
impl Workspace {
    pub fn cargo(&self) -> bool {
        self.profile == CARGO_PROFILE
    }
    pub fn vm_pin(&self) -> Option<&str> {
        if self.cargo() {
            return Some(CARGO_PIN);
        }
        self.profile
            .strip_prefix(RUST_VM)
            .filter(|pin| hex64(pin) && *pin != CARGO_PIN)
    }

    pub fn valid(&self) -> bool {
        let mut names = BTreeSet::new();
        uuid4(&self.id)
            && uuid4(&self.peer)
            && hex64(&self.device)
            && ((self.profile == PROFILE && self.module.name == "program.wasm")
                || (self.cargo()
                    && self.module.name == "Cargo.toml"
                    && self.required.is_empty()
                    && self.files.iter().any(|f| f.name == "Cargo.lock")
                    && self.files.iter().all(|f| cargo_path(&f.name))
                    && self
                        .files
                        .windows(2)
                        .all(|pair| pair[0].name < pair[1].name))
                || (!self.cargo()
                    && self.vm_pin().is_some()
                    && self.module.name == "src/lib.rs"
                    && self.required.is_empty()
                    && self.files.iter().all(|f| rust_source(&f.name))))
            && self.module.valid()
            && self.module.bytes >= 8
            && !self.files.is_empty()
            && self.files.len()
                <= if self.cargo() {
                    CARGO_FILES - 1
                } else {
                    MAX_INPUTS
                }
            && self
                .files
                .iter()
                .all(|f| f.valid() && f.name != self.module.name && names.insert(&f.name))
            && self.files.iter().map(|f| f.bytes).sum::<u32>()
                <= if self.cargo() {
                    CARGO_TOTAL - self.module.bytes
                } else {
                    MAX_TOTAL
                }
            && self.required.len() <= 160
            && !self.required.chars().any(char::is_control)
            && (self.required.is_empty() || !self.required.trim().is_empty())
            && self.approve_by > 0
            && self.start_at > 0
            && self.deadline > self.start_at
            && self.deadline <= self.approve_by.saturating_add(86400)
    }
    pub fn items(&self) -> impl Iterator<Item = &FileSpec> {
        std::iter::once(&self.module).chain(self.files.iter())
    }
    pub fn fingerprint(&self) -> String {
        digest(serde_json::to_vec(&(PROTOCOL, self)).expect("workspace fields"))
    }
    pub fn approval(&self, action: &str) -> String {
        digest(
            serde_json::to_vec(&(PROTOCOL, self.fingerprint(), action))
                .expect("workspace approval"),
        )
    }
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Begin {
    pub workspace: Workspace,
    pub approval: String,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Commit {
    pub approval: String,
}
#[derive(Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct WorkspaceReceipt {
    pub id: String,
    pub peer: String,
    pub device: String,
    pub fingerprint: String,
    pub state: String,
    pub received: Vec<u32>,
    pub expires: i64,
    pub result: Option<String>,
    pub sha256: Option<String>,
}

// This policy is shared by the owning desktop and the personal node.
// No build configuration, vendor directory, binary archive or command in the upload.
pub fn cargo_path(name: &str) -> bool {
    if name.len() > 160
        || name.split('/').count() > 8
        || !name.split('/').all(|p| {
            !p.is_empty()
                && !p.starts_with('.')
                && p.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        })
    {
        return false;
    }
    super::cargo_layout::relative(name).is_some_and(|s| {
        matches!(s, "Cargo.toml" | "Cargo.lock")
            || ((s.starts_with("src/") || s.starts_with("tests/")) && s.ends_with(".rs"))
    })
}
pub fn cargo_snapshot(files: &std::collections::BTreeMap<String, String>) -> Option<usize> {
    use super::cargo_layout;
    if files.is_empty()
        || files.len() > CARGO_FILES
        || files
            .iter()
            .any(|(p, s)| !cargo_path(p) || s.len() > MAX_FILE as usize || s.contains('\0'))
        || files.values().map(String::len).sum::<usize>() > CARGO_TOTAL as usize
    {
        return None;
    }
    let mut ws = cargo_layout::Layout::parse(files.get("Cargo.toml")?).ok()?;
    for group in ws.groups.clone() {
        let prefix = format!("{group}/");
        let mut dirs = BTreeSet::new();
        for name in files.keys().filter_map(|p| p.strip_prefix(&prefix)) {
            dirs.insert(name.split_once('/')?.0.to_owned());
        }
        ws.expand(&group, dirs.into_iter().collect()).ok()?;
    }
    let archives = cargo_layout::validate(&ws, files).ok()?;
    if archives
        .iter()
        .any(|a| !CARGO_ARCHIVES.contains(&(a.name.as_str(), a.checksum.as_str())))
    {
        return None;
    }
    let mut identities = BTreeSet::new();
    for path in files.keys() {
        if !identities.insert(path.to_ascii_lowercase()) {
            return None;
        }
        for (index, _) in path.match_indices('/') {
            if files.contains_key(&path[..index]) {
                return None;
            }
        }
        if !matches!(path.as_str(), "Cargo.lock" | "Cargo.toml") {
            let rel = cargo_layout::relative(path)?;
            if !ws.packages.contains(path.strip_suffix(rel)?) {
                return None;
            }
        }
    }
    Some(ws.packages.len())
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct CargoReport {
    pub version: u8,
    pub verdict: String,
    pub log: String,
    pub compile_exit: i32,
    pub test_exit: i32,
    pub passed: u32,
    pub failed: u32,
    pub ignored: u32,
}

impl CargoReport {
    pub fn from_guest(compile_exit: i32, test_exit: i32, log: String) -> Option<Self> {
        if log.trim().is_empty()
            || log.len() > 8192
            || log.chars().any(|c| {
                (c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
                    || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
            })
        {
            return None;
        }
        let mut result = Self {
            version: 2,
            verdict: String::new(),
            log,
            compile_exit,
            test_exit,
            passed: 0,
            failed: 0,
            ignored: 0,
        };
        if (compile_exit, test_exit) == (101, -1) {
            result.verdict = "compile_error".into();
            return Some(result);
        }
        if compile_exit != 0 || !matches!(test_exit, 0 | 101) {
            return None;
        }
        let mut current = None;
        let mut rows = [0u32; 3];
        let mut suites = 0;
        for s in result.log.lines() {
            if let Some(header) = s.strip_prefix("running ") {
                let (n, kind) = header.split_once(' ')?;
                if current.is_some() || !matches!(kind, "tests" | "test") {
                    return None;
                }
                current = Some(n.parse::<u32>().ok()?);
                rows = [0; 3];
            } else if let Some(line) = s.strip_prefix("test result: ") {
                let (outcome, line) = line.split_once(". ")?;
                let (pass, line) = line.split_once(" passed; ")?;
                let (fail, line) = line.split_once(" failed; ")?;
                let (ignore, line) = line.split_once(" ignored; ")?;
                let counts = [
                    pass.parse::<u32>().ok()?,
                    fail.parse().ok()?,
                    ignore.parse().ok()?,
                ];
                if rows != counts
                    || !line.starts_with("0 measured; 0 filtered out;")
                    || current.take()? != rows.iter().sum::<u32>()
                    || outcome != if rows[1] == 0 { "ok" } else { "FAILED" }
                {
                    return None;
                }
                result.passed += rows[0];
                result.failed += rows[1];
                result.ignored += rows[2];
                suites += 1;
            } else if let Some((_, status)) =
                s.strip_prefix("test ").and_then(|s| s.rsplit_once(" ... "))
            {
                current?;
                match status {
                    "ok" => rows[0] += 1,
                    "FAILED" => rows[1] += 1,
                    v if v == "ignored" || v.starts_with("ignored, ") => rows[2] += 1,
                    _ => return None,
                }
            }
        }
        if current.is_some() || suites == 0 || (test_exit == 0) != (result.failed == 0) {
            return None;
        }
        result.verdict = if result.failed > 0 {
            "test_failed"
        } else if result.passed == 0 || result.ignored > 0 {
            "incomplete"
        } else {
            "passed"
        }
        .into();
        Some(result)
    }
}

#[cfg(test)]
mod cargo_tests {
    use super::*;
    const ONE: &str = "running 1 test\ntest same ... ok\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0s\n";
    #[test]
    fn aggregation_must_match_all_targets_and_exit() {
        let r = CargoReport::from_guest(0, 0, ONE.repeat(2)).expect("two packages");
        assert_eq!((r.verdict.as_str(), r.passed), ("passed", 2));
        let no_tests = "running 0 tests\ntest result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;\n";
        assert_eq!(
            CargoReport::from_guest(0, 0, no_tests.into())
                .expect("empty")
                .verdict,
            "incomplete"
        );
        let ignored = ONE
            .replace("... ok", "... ignored")
            .replace("1 passed", "0 passed")
            .replace("0 ignored", "1 ignored");
        assert_eq!(
            CargoReport::from_guest(0, 0, format!("{ONE}{ignored}"))
                .expect("ignored")
                .verdict,
            "incomplete"
        );
        let fail = ONE
            .replace("... ok", "... FAILED")
            .replace("ok.", "FAILED.")
            .replace("1 passed; 0 failed", "0 passed; 1 failed");
        let r = CargoReport::from_guest(0, 101, format!("{ONE}{fail}")).expect("failure");
        assert_eq!(
            (r.verdict.as_str(), r.passed, r.failed),
            ("test_failed", 1, 1)
        );
        for malformed in [
            ONE.replace("1 passed", "2 passed"),
            format!("{ONE}running 1 test\n"),
            ONE.replace("1 test", "2 tests"),
            fail,
            format!("{ONE}\u{001b}[0m"),
        ] {
            assert!(CargoReport::from_guest(0, 0, malformed).is_none());
        }
        assert!(CargoReport::from_guest(0, 101, ONE.into()).is_none());
        assert_eq!(
            CargoReport::from_guest(101, -1, "error[E0308]".into())
                .expect("diagnostics")
                .verdict,
            "compile_error"
        );
    }
    #[test]
    fn reject_unsupported_dependency_or_foreign_member() {
        let mut files = std::collections::BTreeMap::from([
            (
                "Cargo.toml".into(),
                "[workspace]\nmembers=['libs/*']".into(),
            ),
            (
                "libs/demo/Cargo.toml".into(),
                "[package]\nname='demo'\nversion='0.1.0'".into(),
            ),
            ("libs/demo/src/lib.rs".into(), "pub fn hi(){}".into()),
            (
                "Cargo.lock".into(),
                format!(
                    "version=4\n[[package]]\nname='demo'\nversion='0.1.0'\n[[package]]\nname='itoa'\nversion='1.0.18'\nsource='registry+https://github.com/rust-lang/crates.io-index'\nchecksum='{CRATE_PIN}'"
                ),
            ),
        ]);
        assert_eq!(cargo_snapshot(&files), Some(1));
        for bad in [
            "private/src/data.rs",
            "libs/demo/build.rs",
            "libs/demo/.cargo/config.toml",
            "libs/demo/../src/lib.rs",
            "libs/demo/src/lib.rs/code.rs",
            "src/lib.rs",
        ] {
            files.insert(bad.into(), "secret".into());
            assert!(cargo_snapshot(&files).is_none(), "{bad}");
            files.remove(bad);
        }
        let lock = files["Cargo.lock"].clone();
        for bad in [
            lock.replace("itoa", "unknown"),
            lock.replace(CRATE_PIN, &"0".repeat(64)),
            lock.replace("1.0.18", "1.0.17"),
        ] {
            files.insert("Cargo.lock".into(), bad);
            assert!(cargo_snapshot(&files).is_none());
        }
    }
}
