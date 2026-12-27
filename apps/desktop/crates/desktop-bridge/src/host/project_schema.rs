//! Data only, shared with the offline project runner. Reports carry no authority.
#[path = "cargo_layout.rs"]
pub mod cargo_layout;
#[path = "project_scope.rs"]
pub mod scope;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

pub const SCRIPT_REPORT: u8 = 7;
/// Full project repair. All languages bind the same original test inventory.
pub const SOURCE_REPORT: u8 = 8;
/// The original package did not compile. The first green isolated build
/// binds the actual suite, with the old diagnostics pinned for rollback.
pub const BUILD_REPORT: u8 = 9;
#[path = "project_patch.rs"]
pub mod patch;
pub fn script_manifest(lang: &str) -> Option<&'static str> {
    match lang {
        "python" => Some("pyproject.toml"),
        "typescript" => Some("package.json"),
        _ => None,
    }
}
pub fn script_source(path: &str) -> bool {
    path.starts_with("src/")
        && (path.ends_with(".py") || path.ends_with(".ts"))
        && !path.ends_with(".test.ts")
        && !path.ends_with(".spec.ts")
        && !path
            .rsplit('/')
            .next()
            .is_some_and(|file| file.starts_with("test_") || file == "__init__.py")
        && !path.split('/').any(|s| {
            matches!(
                s,
                "tests" | "__tests__" | "test" | "node_modules" | "__pycache__"
            )
        })
}
pub const REPORT: &str = "orange-project.json";
pub const FILE_LIMIT: usize = 128 * 1024;
pub const TOTAL_LIMIT: usize = 2 * 1024 * 1024;
pub const MAX_FILES: usize = 96;
pub fn digest(data: impl AsRef<[u8]>) -> String {
    hex::encode(Sha256::digest(data))
}
pub fn supported(path: &str, language: &str) -> bool {
    if path.len() > 220
        || !path.split('/').all(|part| {
            !part.starts_with('.')
                && !part.is_empty()
                && part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        })
    {
        return false;
    }
    match language {
        "python" | "typescript" => {
            script_manifest(language) == Some(path)
                || ((path.starts_with("src/") || path.starts_with("tests/"))
                    && if language == "python" {
                        path.ends_with(".py")
                    } else {
                        path.ends_with(".ts")
                    })
        }
        "rust" => cargo_layout::relative(path).is_some_and(|name| {
            matches!(name, "Cargo.toml" | "Cargo.lock")
                || ((name.starts_with("src/") || name.starts_with("tests/"))
                    && name.ends_with(".rs"))
        }),
        "dart" => {
            path == "pubspec.yaml"
                || ((path.starts_with("lib/") || path.starts_with("test/"))
                    && path.ends_with(".dart"))
        }
        _ => false,
    }
}
#[derive(Clone, Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Outcome {
    pub passed: u32,
    pub failed: u32,
    pub diagnostics: String,
    #[serde(skip)]
    pub cases: Vec<(String, bool)>,
}
impl Outcome {
    pub fn success(&self) -> bool {
        self.passed > 0 && self.failed == 0
    }
}
#[derive(Clone, Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Report {
    /// A scoped verification pins test identities separately from the source manifest.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scoped_suite: Option<String>,
    pub version: u8,
    pub language: String,
    pub phase: String,
    pub files: BTreeMap<String, String>,
    pub baseline: Outcome,
    pub verified: Option<Outcome>,
    pub attempts: u32,
    pub diff: String,
    pub receipt: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub coding: Option<Coding>,
}
#[derive(Clone, Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Coding {
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub created: BTreeMap<String, String>,
    pub goal: String,
    pub model_sha256: String,
    pub suite_sha256: String,
    pub steps: Vec<Trial>,
}
#[derive(Clone, Serialize, Deserialize, Debug)]
#[serde(deny_unknown_fields)]
pub struct Trial {
    pub method: String,
    pub path: String,
    pub symbol: String,
    pub state: String,
    pub passed: Option<u32>,
}
pub fn safe_text(s: &str) -> bool {
    !s.chars()
        .any(|c| c.is_control() || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
}
/// Only conventional production modules, never manifests, harnesses or executables.
pub fn module_path<'a>(path: &'a str, lang: &str) -> Option<(&'a str, &'a str)> {
    if !supported(path, lang) {
        return None;
    }
    let (prefix, name) = match lang {
        "rust" => {
            let rel = cargo_layout::relative(path)?;
            let name = rel.strip_prefix("src/")?.strip_suffix(".rs")?;
            if matches!(
                name,
                "lib" | "main" | "mod" | "build" | "test" | "tests" | "bin"
            ) {
                return None;
            }
            (path.strip_suffix(rel)?, name)
        }
        "dart" => {
            let rel = path.strip_prefix("lib/")?.strip_suffix(".dart")?;
            let name = rel.rsplit('/').next()?;
            if matches!(name, "main" | "test") || name.ends_with("_test") {
                return None;
            }
            ("", name)
        }
        _ => return None,
    };
    (name.len() <= 64
        && name.starts_with(|c: char| c.is_ascii_lowercase())
        && name
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_'))
    .then_some((prefix, name))
}

impl Report {
    pub fn max_files(&self) -> usize {
        if self.version == scope::VERSION {
            scope::INPUT_COUNT
        } else {
            MAX_FILES
        }
    }
    pub fn max_bytes(&self) -> usize {
        if self.version == scope::VERSION {
            scope::INPUT_BYTES
        } else {
            TOTAL_LIMIT
        }
    }

    pub fn compilation_blocked(&self) -> bool {
        matches!(self.version, 3 | BUILD_REPORT)
            || (matches!(self.version, 4 | 5)
                && self.baseline.passed == 0
                && self.baseline.failed == 0)
    }
    fn additions_valid(&self, c: &Coding) -> bool {
        if self.version != 4 && (self.version != 5 || c.created.is_empty()) {
            return c.created.is_empty();
        }
        if !(1..=4).contains(&c.created.len())
            || self.phase == "unresolved"
            || self.files.len()
                + if self.phase == "applied" {
                    0
                } else {
                    c.created.len()
                }
                > MAX_FILES
            || self.diff.matches("--- /dev/null\n").count() != c.created.len()
            || self.diff.contains("+++ /dev/null\n")
        {
            return false;
        }
        if !self.compilation_blocked()
            && self.version != 5
            && self
                .verified
                .as_ref()
                .is_none_or(|v| v.passed.saturating_add(v.failed) != self.required_passes())
        {
            return false;
        }
        for (name, hash) in &c.created {
            let Some((prefix, _)) = module_path(name, &self.language) else {
                return false;
            };
            if (self.language == "rust"
                && !self.files.contains_key(&format!("{prefix}src/lib.rs"))
                && !self.files.contains_key(&format!("{prefix}src/main.rs")))
                || (if self.phase == "applied" {
                    self.files.get(name) != Some(hash)
                } else {
                    self.files.contains_key(name)
                })
                || !c.steps.iter().any(|t| {
                    t.path == *name
                        && t.method == "create"
                        && matches!(t.state.as_str(), "generated" | "verified" | "compiled")
                })
            {
                return false;
            }
            let marker = format!("--- /dev/null\n+++ b/new/{name}\n");
            let Some((_, tail)) = self.diff.split_once(&marker) else {
                return false;
            };
            let Some((hunk, lines)) = tail.split_once('\n') else {
                return false;
            };
            let mut content = String::new();
            let mut count = 0;
            for line in lines.split_inclusive('\n') {
                if line.starts_with("diff --git ") {
                    break;
                }
                let Some(rest) = line.strip_prefix('+') else {
                    return false;
                };
                content.push_str(rest);
                count += 1;
            }
            let n = if count == 1 {
                "1".into()
            } else {
                format!("1,{count}")
            };
            if count == 0
                || hunk != format!("@@ -0,0 +{n} @@")
                || !content.ends_with('\n')
                || digest(content) != *hash
            {
                return false;
            }
        }
        true
    }

    pub fn required_passes(&self) -> u32 {
        if self.version == BUILD_REPORT {
            return self.verified.as_ref().map_or(0, |v| v.passed);
        }
        if self.compilation_blocked() {
            return self
                .coding
                .as_ref()
                .and_then(|c| c.steps.last())
                .and_then(|s| s.passed)
                .unwrap_or(0);
        }
        self.baseline.passed.saturating_add(self.baseline.failed)
    }

    // A v5 report is bound to the complete Dart entrypoint inventory.
    // The first successful compile establishes the only allowed suite.
    fn dart_trace(&self, c: &Coding) -> bool {
        if self.version != 5 {
            return true;
        }
        let entries = self
            .files
            .keys()
            .filter(|p| p.starts_with("test/") && p.ends_with("_test.dart"))
            .collect::<Vec<_>>();
        if !(1..=8).contains(&entries.len()) {
            return false;
        }
        let total = entries.len() as u32;
        let historical = self.phase == "reverted" && !self.compilation_blocked();
        if historical && self.required_passes() != total {
            return false;
        }
        let mut runnable = historical;
        for (index, t) in c.steps.iter().enumerate() {
            if !t.path.starts_with("lib/")
                || t.path.ends_with("_test.dart")
                || t.method == "test_literal"
                || t.passed.is_some_and(|n| n > total)
            {
                return false;
            }
            match t.state.as_str() {
                "generated" if historical && t.method == "create" => (),
                "compiled" if !runnable && t.passed.is_some_and(|n| n < total) => runnable = true,
                "verified"
                    if index + 1 == c.steps.len()
                        && t.passed == Some(total)
                        && self.phase != "unresolved" =>
                {
                    runnable = true
                }
                "compile_progress" | "generated" if !runnable && t.passed.is_none() => (),
                "improved" | "unchanged" | "regression" | "partial"
                    if runnable && t.passed.is_some() => {}
                "rejected" | "duplicate" | "compile_failed" if t.passed.is_none() => (),
                _ => return false,
            }
        }
        if !runnable {
            return self.phase == "unresolved" && c.suite_sha256.is_empty();
        }
        serde_json::to_vec(&entries).is_ok_and(|v| digest(v) == c.suite_sha256)
    }
    pub fn valid(&self) -> bool {
        let hash = |s: &str| {
            s.len() == 64
                && s.bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        };
        let result = |r: &Outcome| {
            r.passed <= 10000
                && r.failed <= 10000
                && r.passed + r.failed > 0
                && r.diagnostics.len() <= 6000
                && (r.cases.is_empty() || r.cases.len() == (r.passed + r.failed) as usize)
        };
        let old_dart_rollback =
            self.version == 5 && self.phase == "reverted" && !self.compilation_blocked();
        if self.version == 5
            && (!self.files.contains_key("pubspec.yaml")
                || !self
                    .files
                    .keys()
                    .any(|p| p.starts_with("test/") && p.ends_with("_test.dart"))
                || self.language != "dart"
                || (!old_dart_rollback && !self.compilation_blocked()))
        {
            return false;
        }
        let blocked = |o: &Outcome| {
            let diagnostic = if self.version == BUILD_REPORT
                && matches!(self.language.as_str(), "python" | "typescript")
            {
                let (prefix, ext) = if self.language == "python" {
                    ("python compilation failed\n", ".py")
                } else {
                    ("typescript compilation failed\n", ".ts")
                };
                o.diagnostics.strip_prefix(prefix).is_some_and(|rest| {
                    !rest.trim().is_empty()
                        && rest.lines().all(|line| {
                            let mut fields = line.splitn(4, ':');
                            let Some(path) = fields.next() else {
                                return false;
                            };
                            self.files.contains_key(path)
                                && path.ends_with(ext)
                                && safe_text(line)
                                && (0..2).all(|_| {
                                    fields
                                        .next()
                                        .is_some_and(|v| v.parse::<u32>().is_ok_and(|n| n > 0))
                                })
                                && fields.next().is_some_and(|msg| {
                                    msg.trim_start().starts_with(if ext == ".py" {
                                        "SyntaxError "
                                    } else {
                                        "TS"
                                    })
                                })
                        })
                })
            } else if self.version == 5 || self.version == BUILD_REPORT && self.language == "dart" {
                o.diagnostics
                    .strip_prefix("dart analysis or compilation failed\n")
                    .is_some_and(|rest| {
                        !rest.is_empty()
                            && rest.lines().all(|line| {
                                let mut fields = line.splitn(4, ':');
                                let Some(path) = fields.next() else {
                                    return false;
                                };
                                if !self.files.contains_key(path) || !path.ends_with(".dart") {
                                    return false;
                                }
                                let Some(row) = fields.next() else {
                                    return false;
                                };
                                let Some((column, code)) =
                                    fields.next().and_then(|v| v.split_once(' '))
                                else {
                                    return false;
                                };
                                row.parse::<u32>().is_ok_and(|i| i > 0)
                                    && column.parse::<u32>().is_ok_and(|i| i > 0)
                                    && !code.trim().is_empty()
                                    && safe_text(line)
                            })
                    })
            } else {
                self.language == "rust"
                    && o.diagnostics
                        .starts_with("cargo compilation or execution failed\n")
            };
            diagnostic
                && o.passed == 0
                && o.failed == 0
                && o.cases.is_empty()
                && o.diagnostics.len() <= 6000
        };
        if (matches!(self.version, scope::VERSION | SCRIPT_REPORT | SOURCE_REPORT)
            || self.version == BUILD_REPORT
                && matches!(self.phase.as_str(), "proposed" | "applied" | "reverted"))
            != self.scoped_suite.is_some()
        {
            return false;
        }
        let schema = match (self.version, &self.coding) {
            (scope::VERSION, None) => {
                self.language == "dart"
                    && self.scoped_suite.as_deref().is_some_and(hash)
                    && scope::prefix(self.files.keys()).is_some()
                    && match self.phase.as_str() {
                        "checked" => self.attempts == 0,
                        "unresolved" => self.attempts > 0,
                        "proposed" | "applied" | "reverted" => {
                            self.attempts > 0
                                && self.baseline.failed > 0
                                && self
                                    .verified
                                    .as_ref()
                                    .is_some_and(|v| v.passed + v.failed == self.required_passes())
                        }
                        _ => false,
                    }
            }
            (BUILD_REPORT, None) => {
                let manifest = match self.language.as_str() {
                    "rust" => Some("Cargo.toml"),
                    "dart" => Some("pubspec.yaml"),
                    other => script_manifest(other),
                };
                manifest.is_some_and(|key| self.files.contains_key(key))
                    && match self.phase.as_str() {
                        "checked" => self.attempts == 0,
                        "unresolved" => self.attempts == 1,
                        "proposed" | "applied" | "reverted" => {
                            self.attempts == 1 && self.scoped_suite.as_deref().is_some_and(hash)
                        }
                        _ => false,
                    }
            }
            (SOURCE_REPORT, None) => {
                let manifest = match self.language.as_str() {
                    "rust" => Some("Cargo.toml"),
                    "dart" => Some("pubspec.yaml"),
                    other => script_manifest(other),
                };
                manifest.is_some_and(|p| self.files.contains_key(p))
                    && self.scoped_suite.as_deref().is_some_and(hash)
                    && self.baseline.failed > 0
                    && match self.phase.as_str() {
                        "unresolved" => true,
                        "proposed" | "applied" | "reverted" => {
                            self.attempts > 0
                                && self
                                    .verified
                                    .as_ref()
                                    .is_some_and(|v| v.passed + v.failed == self.required_passes())
                        }
                        _ => false,
                    }
            }
            (SCRIPT_REPORT, None) => {
                script_manifest(&self.language).is_some_and(|f| self.files.contains_key(f))
                    && self.files.keys().any(|k| script_source(k))
                    && self.files.keys().any(|k| k.starts_with("tests/"))
                    && self.scoped_suite.as_deref().is_some_and(hash)
                    && match self.phase.as_str() {
                        "checked" => self.attempts == 0,
                        "unresolved" => self.baseline.failed > 0,
                        "proposed" | "applied" | "reverted" => {
                            self.attempts > 0
                                && self.baseline.failed > 0
                                && self.verified.as_ref().is_some_and(|v| {
                                    v.passed + v.failed
                                        == self.baseline.passed + self.baseline.failed
                                })
                        }
                        _ => false,
                    }
            }
            (1, None) => matches!(self.language.as_str(), "rust" | "dart"),
            (5, None) if old_dart_rollback => true,
            (3 | 5, None) => self.phase == "checked" && self.attempts == 0,
            (2..=5, Some(c)) => {
                self.additions_valid(c)
                    && self.dart_trace(c)
                    && !c.goal.trim().is_empty()
                    && c.goal.len() <= 800
                    && safe_text(&c.goal)
                    && hash(&c.model_sha256)
                    && (hash(&c.suite_sha256)
                        || (matches!(self.version, 3 | 5)
                            && self.phase == "unresolved"
                            && c.suite_sha256.is_empty()))
                    && c.steps.len() == self.attempts as usize
                    && c.steps.len() <= 12
                    && c.steps.iter().all(|t| {
                        (matches!(t.method.as_str(), "model" | "test_literal")
                            || (self.language == "rust"
                                && matches!(
                                    t.method.as_str(),
                                    "bounded_cast"
                                        | "model_expression"
                                        | "model_guard"
                                        | "model_conversion"
                                        | "model_text"
                                ))
                            || (self.language == "dart"
                                && t.method == "model_echo"
                                && t.state == "rejected"
                                && t.passed.is_none())
                            || (self.language == "dart"
                                && t.method == "regroup"
                                && matches!(
                                    t.state.as_str(),
                                    "compile_failed"
                                        | "regression"
                                        | "unchanged"
                                        | "improved"
                                        | "verified"
                                ))
                            || (matches!(self.version, 4 | 5)
                                && self.language == "dart"
                                && t.method == "operator")
                            || (self.language == "rust"
                                && self.compilation_blocked()
                                && t.method == "rustc")
                            || (matches!(self.version, 4 | 5)
                                && t.method == "create"
                                && c.created.contains_key(&t.path)))
                            && (self.files.contains_key(&t.path) || c.created.contains_key(&t.path))
                            && (cargo_layout::source(&t.path)
                                || (self.language == "dart" && t.path.starts_with("lib/")))
                            && !t.symbol.is_empty()
                            && t.symbol.len() <= 128
                            && safe_text(&t.symbol)
                            && ((matches!(self.version, 4 | 5)
                                && t.method == "create"
                                && t.state == "generated")
                                || (self.compilation_blocked()
                                    && matches!(t.state.as_str(), "compile_progress" | "compiled"))
                                || matches!(
                                    t.state.as_str(),
                                    "rejected"
                                        | "duplicate"
                                        | "compile_failed"
                                        | "regression"
                                        | "unchanged"
                                        | "improved"
                                        | "verified"
                                        | "partial"
                                ))
                            && t.passed.is_none_or(|n| n <= 10000)
                    })
                    && (match self.phase.as_str() {
                        "applied" | "proposed" | "reverted" => c.steps.last().is_some_and(|t| {
                            t.state == "verified"
                                && self.required_passes() > 0
                                && t.passed == Some(self.required_passes())
                        }),
                        "unresolved" => true,
                        _ => false,
                    })
            }
            _ => false,
        };
        schema
            && self.files.len() <= self.max_files()
            && !self.files.is_empty()
            && self.files.iter().all(|(name, h)| {
                hash(h)
                    && if self.version == scope::VERSION {
                        scope::supported(name)
                    } else {
                        supported(name, &self.language)
                    }
            })
            && self.attempts <= 24
            && self.diff.len() <= 32768
            && if self.compilation_blocked() {
                blocked(&self.baseline)
            } else {
                result(&self.baseline)
            }
            && self.verified.as_ref().is_none_or(|v| {
                if old_dart_rollback {
                    return self.baseline.failed > 0 && blocked(v);
                }
                if self.compilation_blocked() && self.phase == "reverted" {
                    return blocked(v) && v.diagnostics == self.baseline.diagnostics;
                }
                result(v) && (!self.compilation_blocked() || v.passed == self.required_passes())
            })
            && self.receipt.as_deref().is_none_or(hash)
            && match self.phase.as_str() {
                "checked" | "unresolved" => {
                    self.receipt.is_none() && self.diff.is_empty() && self.verified.is_none()
                }
                "proposed" | "applied" => {
                    self.receipt.is_some()
                        && !self.diff.is_empty()
                        && self.verified.as_ref().is_some_and(Outcome::success)
                }
                "reverted" => {
                    self.receipt.is_none() && self.verified.is_some() && !self.diff.is_empty()
                }
                _ => false,
            }
    }
}
