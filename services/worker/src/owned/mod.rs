//! Private one-owner inference. No registration with the shared dispatch or settlement plane.
#[path = "../../../../contracts/personal-node/cargo_layout.rs"]
pub mod cargo_layout;
mod guest;
mod resources;
pub mod rust_vm;
pub use guest::execute_guest;
#[path = "../../../../contracts/personal-node/pool_v4.rs"]
pub mod pool_wire;
#[path = "../../../../contracts/personal-node/run_v2.rs"]
pub mod run_wire;
mod server;
mod store;
#[path = "../../../../contracts/personal-node/v1.rs"]
pub mod wire;
#[path = "../../../../contracts/personal-node/workspace_v3.rs"]
pub mod workspace_wire;
use orange_model_runtime::supervisor::CpuProfile;
use serde::{Deserialize, Serialize};
pub use server::{control, serve, serve_with_options, serve_with_vm, serve_with_workspaces};
pub use server::{inference_guard, inspect_recovery};
use std::{path::PathBuf, time::Duration};

#[derive(Deserialize, Serialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub bind: std::net::SocketAddr,
    pub allow_private_lan: bool,
    pub executable: PathBuf,
    pub executable_sha256: String,
    pub model: PathBuf,
    #[serde(default)]
    pub nvidia: Option<resources::Nvidia>,
}
impl Config {
    fn backend(&self) -> &'static str {
        if self.nvidia.is_some() {
            "nvidia-llama.cpp"
        } else {
            "cpu-llama.cpp"
        }
    }
    fn profile(&self) -> CpuProfile {
        CpuProfile {
            socket_directory: None,
            executable: self.executable.clone(),
            executable_sha256: self.executable_sha256.clone(),
            model: self.model.clone(),
            model_sha256: wire::MODEL.to_owned(),
            model_bytes: 491400032,
            model_version: "orange-private-qwen-v1".into(),
            context_tokens: 4096,
            startup_timeout: Duration::from_secs(90),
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
