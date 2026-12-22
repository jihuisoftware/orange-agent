//! Private attachment storage is separate from model admission and spending.
//! No path, display name, bearer or caller-provided URL crosses this boundary.
use crate::artifacts::{ArtifactRetentionView, ArtifactView};
use serde::{Deserialize, Serialize};

pub const MEDIA_BYTES: usize = 16 * 1024 * 1024;
pub const TEXT_BYTES: usize = 64 * 1024;
pub const MAX_SIDE: u32 = 4096;
pub const MAX_PIXELS: u32 = 8_388_608;
pub const MAX_SECONDS: u32 = 600;
pub const PAGE: usize = 16;
pub const UPLOAD_CONSENT: &str = "upload_personal_attachment_v1";
pub const DELETE_CONSENT: &str = "delete_personal_attachment_v1";

#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
pub enum Format {
    #[serde(rename = "image/png")]
    Png,
    #[serde(rename = "audio/wav")]
    Wav,
    #[serde(rename = "text/plain")]
    Text,
}
impl Format {
    pub fn mime(self) -> &'static str {
        match self {
            Self::Png => "image/png",
            Self::Wav => "audio/wav",
            Self::Text => "text/plain",
        }
    }
    pub fn extension(self) -> &'static str {
        match self {
            Self::Png => "png",
            Self::Wav => "wav",
            Self::Text => "txt",
        }
    }
    pub fn limit(self) -> usize {
        if self == Self::Text {
            TEXT_BYTES
        } else {
            MEDIA_BYTES
        }
    }
    pub fn parse(mime: &str) -> Option<Self> {
        [Self::Png, Self::Wav, Self::Text]
            .into_iter()
            .find(|f| f.mime() == mime)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Capabilities {
    pub formats: Vec<Format>,
    pub png_bytes: u32,
    pub png_side: u32,
    pub png_pixels: u32,
    pub wav_bytes: u32,
    pub wav_seconds: u32,
    pub text_bytes: u32,
    pub staging_seconds: u32,
    pub published_seconds: u32,
}
impl Capabilities {
    pub fn storage() -> Self {
        Self {
            formats: vec![Format::Png, Format::Wav, Format::Text],
            png_bytes: MEDIA_BYTES as u32,
            png_side: MAX_SIDE,
            png_pixels: MAX_PIXELS,
            wav_bytes: MEDIA_BYTES as u32,
            wav_seconds: MAX_SECONDS,
            text_bytes: TEXT_BYTES as u32,
            staging_seconds: 3600,
            published_seconds: 86400,
        }
    }
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MediaRow {
    pub file: ArtifactView,
    pub retention: ArtifactRetentionView,
    pub expired: bool,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MediaPage {
    pub user_id: String,
    pub owner_id: String,
    pub capabilities: Capabilities,
    pub data: Vec<MediaRow>,
    pub next_cursor: Option<String>,
}
