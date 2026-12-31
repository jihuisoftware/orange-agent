//! Personal node wire contract. One destination, text model and purpose per confirmation.
//! No remote tools, implicit uploads, prices, payment credentials or alternative destinations.
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const PROTOCOL: &str = "orange-owned-text-v1";
pub const MODEL: &str = "74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db";
pub const QWEN3_14B: &str = "a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e";
pub const QWEN35_9B: &str = "02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d";

// Legacy offers and pair requests could only refer to the original 0.5B.
fn default_model() -> String {
    MODEL.to_owned()
}
fn is_default_model(value: &str) -> bool {
    value == MODEL
}
pub fn supported_model(backend: &str, sha: &str) -> bool {
    match backend {
        "cpu-llama.cpp" => sha == MODEL,
        "nvidia-llama.cpp" => matches!(sha, MODEL | QWEN3_14B | QWEN35_9B),
        _ => false,
    }
}
pub const PURPOSE: &str = "answer-text-on-own-device";
pub const TTL: i64 = 120;
pub const INTERACTIVE: &str = "private-studio-chat-v1";

pub fn cpu_backend() -> String {
    "cpu-llama.cpp".into()
}
fn is_cpu(backend: &str) -> bool {
    backend == "cpu-llama.cpp"
}
pub fn supported_backend(backend: &str) -> bool {
    is_cpu(backend) || backend == "nvidia-llama.cpp"
}
pub fn digest(bytes: impl AsRef<[u8]>) -> String {
    hex::encode(Sha256::digest(bytes))
}
pub fn hex64(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
pub fn uuid4(value: &str) -> bool {
    uuid::Uuid::parse_str(value).is_ok_and(|id| {
        id.get_version_num() == 4
            && id.get_variant() == uuid::Variant::RFC4122
            && id.to_string() == value
    })
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Offer {
    pub protocol: String,
    pub device: String,
    pub endpoint: String,
    pub cert_hex: String,
    #[serde(default = "cpu_backend", skip_serializing_if = "is_cpu")]
    pub backend: String,
    #[serde(default = "default_model", skip_serializing_if = "is_default_model")]
    pub model_sha256: String,
    pub code: String,
    pub expires: i64,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Pair {
    pub device: String,
    #[serde(default = "default_model", skip_serializing_if = "is_default_model")]
    pub model_sha256: String,
    pub code: String,
    pub peer: String,
    pub verifier: String,
}
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Device {
    pub protocol: String,
    pub device: String,
    pub peer: String,
    pub model_sha256: String,
    pub backend: String,
    pub context: u32,
}
/// Capability advertised by the paired endpoint, inside the authenticated
/// model reply. A list alone conveys no interactive chat permission.
#[derive(Serialize, Deserialize, Debug)]
#[serde(untagged, deny_unknown_fields)]
pub enum NetworkModels {
    Studio {
        profiles: Vec<Device>,
        interactive: String,
    },
    Legacy(Vec<Device>),
}
#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct Question {
    pub id: String,
    pub device: String,
    pub peer: String,
    pub purpose: String,
    #[serde(default = "cpu_backend", skip_serializing_if = "is_cpu")]
    pub backend: String,
    pub model_sha256: String,
    pub text: String,
    pub max_tokens: u32,
    pub expires: i64,
}
impl Question {
    pub fn valid(&self) -> bool {
        self.purpose == PURPOSE && self.max_tokens <= 512 && self.valid_submission()
    }

    /// Direct chat only. Pool tickets and schedules still call valid().
    pub fn valid_submission(&self) -> bool {
        let limit = match self.purpose.as_str() {
            PURPOSE => 512,
            INTERACTIVE if self.model_sha256 == QWEN35_9B => 8192,
            INTERACTIVE if self.model_sha256 == QWEN3_14B => 4096,
            INTERACTIVE => 2048,
            _ => return false,
        };
        uuid4(&self.id)
            && uuid4(&self.peer)
            && hex64(&self.device)
            && supported_model(&self.backend, &self.model_sha256)
            && !self.text.trim().is_empty()
            && self.text.len() <= 3000
            && !self.text.contains('\0')
            && (1..=limit).contains(&self.max_tokens)
    }
    pub fn approval(&self) -> String {
        // Struct order is part of v1. Bind the operation identity as well as the exact UTF-8 bytes.
        digest(serde_json::to_vec(&(PROTOCOL, self)).expect("serializable strings and integers"))
    }
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Submission {
    pub question: Question,
    pub approval: String,
}
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    /// Accepted by the paired node, no GPU grant or model start yet.
    WaitingGpu,
    Running,
    Cancelling,
    Completed,
    Cancelled,
    Failed,
    Unknown,
    Expired,
    Deleted,
}
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Receipt {
    pub id: String,
    pub peer: String,
    pub device: String,
    pub approval: String,
    pub phase: Phase,
    pub result: Option<String>,
    /// Present only for a confirmed, text-only length stop. Never a result.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub partial: Option<String>,
    pub expires: i64,
}
