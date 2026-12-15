//! One immutable, virtual input tree and a single verified text output.
//! File names are guest labels. No host paths, environment or commands are accepted.
use super::wire::{digest, hex64, uuid4};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

pub const PROTOCOL: &str = "orange-owned-workspace-v3";
pub const PROFILE: &str = "wasmi-2.0.6-pure-frame-v1";
pub const RUST_VM: &str = "rustc-1.97.1-kvm-v1:";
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
    pub fn vm_pin(&self) -> Option<&str> {
        self.profile.strip_prefix(RUST_VM).filter(|pin| hex64(pin))
    }

    pub fn valid(&self) -> bool {
        let mut names = BTreeSet::new();
        uuid4(&self.id)
            && uuid4(&self.peer)
            && hex64(&self.device)
            && ((self.profile == PROFILE && self.module.name == "program.wasm")
                || (self.vm_pin().is_some()
                    && self.module.name == "src/lib.rs"
                    && self.required.is_empty()
                    && self.files.iter().all(|f| rust_source(&f.name))))
            && self.module.valid()
            && self.module.bytes >= 8
            && (1..=MAX_INPUTS).contains(&self.files.len())
            && self
                .files
                .iter()
                .all(|f| f.valid() && f.name != self.module.name && names.insert(&f.name))
            && self.files.iter().map(|f| f.bytes).sum::<u32>() <= MAX_TOTAL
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
