//! Data only, shared with the offline project runner. Reports carry no authority.
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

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
        "rust" => {
            matches!(path, "Cargo.toml" | "Cargo.lock")
                || ((path.starts_with("src/") || path.starts_with("tests/"))
                    && path.ends_with(".rs"))
        }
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
impl Report {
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
        let schema = match (self.version, &self.coding) {
            (1, None) => true,
            (2, Some(c)) => {
                !c.goal.trim().is_empty()
                    && c.goal.len() <= 800
                    && safe_text(&c.goal)
                    && hash(&c.model_sha256)
                    && hash(&c.suite_sha256)
                    && c.steps.len() == self.attempts as usize
                    && c.steps.len() <= 12
                    && c.steps.iter().all(|t| {
                        matches!(t.method.as_str(), "model" | "test_literal")
                            && self.files.contains_key(&t.path)
                            && (t.path.starts_with("src/") || t.path.starts_with("lib/"))
                            && !t.symbol.is_empty()
                            && t.symbol.len() <= 128
                            && safe_text(&t.symbol)
                            && matches!(
                                t.state.as_str(),
                                "rejected"
                                    | "duplicate"
                                    | "compile_failed"
                                    | "regression"
                                    | "unchanged"
                                    | "improved"
                                    | "verified"
                                    | "partial"
                            )
                            && t.passed.is_none_or(|n| n <= 10000)
                    })
                    && (match self.phase.as_str() {
                        "applied" | "proposed" | "reverted" => c.steps.last().is_some_and(|t| {
                            t.state == "verified"
                                && t.passed
                                    == Some(
                                        self.baseline.passed.saturating_add(self.baseline.failed),
                                    )
                        }),
                        "unresolved" => true,
                        _ => false,
                    })
            }
            _ => false,
        };
        schema
            && self.files.len() <= MAX_FILES
            && !self.files.is_empty()
            && self
                .files
                .iter()
                .all(|(name, h)| supported(name, &self.language) && hash(h))
            && self.attempts <= 24
            && self.diff.len() <= 32768
            && result(&self.baseline)
            && self.verified.as_ref().is_none_or(result)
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
