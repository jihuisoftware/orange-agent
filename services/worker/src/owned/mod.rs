//! Private one-owner inference. No registration with the shared dispatch or settlement plane.
#[path = "../../../../server/contracts/personal-node/cargo_layout.rs"]
pub mod cargo_layout;
mod guest;
pub(crate) mod resources;
pub mod rust_vm;
pub use guest::execute_guest;
#[path = "../../../../server/contracts/personal-node/network_v1.rs"]
pub mod network_wire;
#[path = "../../../../server/contracts/personal-node/pool_v4.rs"]
pub mod pool_wire;
#[path = "../../../../server/contracts/personal-node/run_v2.rs"]
pub mod run_wire;
mod server;
mod store;
#[path = "../../../../server/contracts/personal-node/v1.rs"]
pub mod wire;
#[path = "../../../../server/contracts/personal-node/workspace_v3.rs"]
pub mod workspace_wire;
use orange_model_runtime::supervisor::CpuProfile;
use serde::{Deserialize, Serialize};
pub use server::{control, serve, serve_with_options, serve_with_vm, serve_with_workspaces};
pub use server::{inference_guard, inspect_recovery};
use std::{path::PathBuf, time::Duration};

#[derive(Deserialize, Serialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct Config {
    #[serde(default)]
    pub model_id: PersonalModel,
    pub bind: std::net::SocketAddr,
    pub allow_private_lan: bool,
    pub executable: PathBuf,
    pub executable_sha256: String,
    pub model: PathBuf,
    #[serde(default)]
    pub nvidia: Option<resources::Nvidia>,
}
/// A profile is chosen only by the node owner. No request supplies a path,
/// expected file length, memory limit or command-line options.
#[derive(Deserialize, Serialize, Clone, Copy, Default, PartialEq, Eq, Debug)]
pub enum PersonalModel {
    #[default]
    #[serde(rename = "qwen2.5-0.5b")]
    Half,
    #[serde(rename = "qwen3.5-9b")]
    Nine,
    #[serde(rename = "qwen3-14b")]
    Fourteen,
}

impl PersonalModel {
    fn spec(self) -> (&'static str, u64, &'static str, u32) {
        match self {
            Self::Half => (wire::MODEL, 491_400_032, "orange-private-qwen-v1", 1024),
            Self::Nine => (
                wire::QWEN35_9B,
                5_629_109_120,
                "orange-private-qwen35-9b",
                10500,
            ),
            Self::Fourteen => (
                wire::QWEN3_14B,
                9_276_184_896,
                "orange-private-qwen3-14b",
                13500,
            ),
        }
    }
    fn digest(self) -> &'static str {
        self.spec().0
    }
}

impl Config {
    fn validate_model(&self) -> Result<()> {
        if !wire::supported_model(self.backend(), self.model_id.digest())
            || self
                .nvidia
                .as_ref()
                .is_some_and(|g| g.min_free_mib < self.model_id.spec().3)
            || (self.model_id != PersonalModel::Half
                && self.executable_sha256
                    != "cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47")
        {
            return Err(Error::Config);
        }
        Ok(())
    }
    fn accepts(&self, question: &wire::Question) -> bool {
        question.backend == self.backend() && question.model_sha256 == self.model_id.digest()
    }

    fn backend(&self) -> &'static str {
        if self.nvidia.is_some() {
            "nvidia-llama.cpp"
        } else {
            "cpu-llama.cpp"
        }
    }
    fn profile(&self) -> CpuProfile {
        let (sha, bytes, alias, _) = self.model_id.spec();
        CpuProfile {
            socket_directory: None,
            executable: self.executable.clone(),
            executable_sha256: self.executable_sha256.clone(),
            model: self.model.clone(),
            model_sha256: sha.to_owned(),
            model_bytes: bytes,
            model_version: alias.into(),
            context_tokens: 4096,
            startup_timeout: Duration::from_secs(90),
        }
    }
}
/// Fixed, non-sensitive diagnostic codes; no model text or internal paths.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub(super) enum Fault {
    OutputLimit,
    Incomplete,
    Timeout,
    Startup,
    Invalid,
    Backend,
}
impl Fault {
    pub(super) fn code(self) -> &'static str {
        match self {
            Self::OutputLimit => "output_limit",
            Self::Incomplete => "incomplete",
            Self::Timeout => "timeout",
            Self::Startup => "startup",
            Self::Invalid => "input_limit",
            Self::Backend => "backend",
        }
    }
}

#[derive(thiserror::Error, Debug)]
pub enum Error {
    #[error("invalid personal node configuration or private state")]
    Config,
    #[error("personal device is already running or awaiting recovery")]
    Busy,
    #[error("device permission denied")]
    Denied,
    #[error("no such task")]
    Missing,
    #[error("request identity or approval conflict")]
    Conflict,
    #[error("node store unavailable")]
    Storage(#[from] rusqlite::Error),
    #[error("private file or socket unavailable")]
    Io(#[from] std::io::Error),
}
type Result<T> = std::result::Result<T, Error>;
fn now() -> Result<i64> {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|v| i64::try_from(v.as_secs()).ok())
        .ok_or(Error::Config)
}

#[cfg(test)]
mod profile_tests {
    use super::*;
    #[test]
    fn larger_profiles_require_gpu_memory_and_checked_launcher() {
        let mut config:Config=serde_json::from_value(serde_json::json!({
            "bind":"127.0.0.1:0","allow_private_lan":false,"model":"/opt/weights",
            "executable":"/opt/run","executable_sha256":"cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47"
        })).expect("default config");
        assert_eq!(config.profile().model_sha256, wire::MODEL);
        for (model, lower, bytes, sha) in [
            (PersonalModel::Nine, 10500, 5629109120, wire::QWEN35_9B),
            (PersonalModel::Fourteen, 13500, 9276184896, wire::QWEN3_14B),
        ] {
            config.model_id = model;
            config.nvidia = None;
            assert!(config.validate_model().is_err());
            config.nvidia = Some(resources::Nvidia {
                uuid: "GPU-11111111-1111-4111-8111-111111111111".into(),
                min_free_mib: lower - 1,
            });
            assert!(config.validate_model().is_err());
            config.nvidia.as_mut().expect("GPU").min_free_mib = lower;
            config.validate_model().expect("approved");
            assert_eq!(config.profile().model_sha256, sha);
            assert_eq!(config.profile().model_bytes, bytes);
        }
        config.executable_sha256 = "0".repeat(64);
        assert!(config.validate_model().is_err());
    }
}
