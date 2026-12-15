//! Personal node wire contract. One destination, text model and purpose per confirmation.
//! No remote tools, implicit uploads, prices, payment credentials or alternative destinations.
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const PROTOCOL: &str = "orange-owned-text-v1";
pub const MODEL: &str = "74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db";
pub const PURPOSE: &str = "answer-text-on-own-device";
pub const TTL: i64 = 120;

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
    pub code: String,
    pub expires: i64,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Pair {
    pub device: String,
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
        uuid4(&self.id)
            && uuid4(&self.peer)
            && hex64(&self.device)
            && self.purpose == PURPOSE
            && supported_backend(&self.backend)
            && self.model_sha256 == MODEL
            && !self.text.trim().is_empty()
            && self.text.len() <= 3000
            && !self.text.contains('\0')
            && (1..=512).contains(&self.max_tokens)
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
    pub expires: i64,
}
