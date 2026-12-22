//! Separate one-shot image capability. The control actor keeps only the review digest.
//! The request, pixels, model answer and credentials never enter the journal.
use super::{failure, personal_media, resources};
use crate::{
    actor,
    api::{host::BridgeError, vision::*},
    service::{self, Settings, cache_error},
};
use orange_model_runtime::cache::{ArtifactSpec, CacheState, ModelCache};
use serde::Deserialize;
use std::{
    path::Path,
    time::{Duration, Instant},
};
use tokio::sync::watch;
use uuid::Uuid;

type Result<T> = std::result::Result<T, BridgeError>;
const LIMIT: u64 = 2 * 1024 * 1024 * 1024;
fn invalid() -> BridgeError {
    failure("VISION_INVALID")
}
fn changed() -> BridgeError {
    failure("VISION_STALE")
}
fn missing() -> BridgeError {
    failure("VISION_ASSETS_REQUIRED")
}

#[derive(Deserialize)]
struct Catalog {
    repository: String,
    revision: String,
    model: Asset,
    projector: Asset,
}
#[derive(Deserialize)]
struct Asset {
    file: String,
    sha256: String,
    bytes: u32,
    modelscope_revision: String,
}
fn catalog() -> Result<Catalog> {
    serde_json::from_str(include_str!("../../../../config/vision-model.lock.json"))
        .map_err(|_| failure("MODEL_CATALOG_INVALID"))
}
impl Catalog {
    fn get(&self, kind: &str) -> Result<&Asset> {
        match kind {
            "model" => Ok(&self.model),
            "projector" => Ok(&self.projector),
            _ => Err(invalid()),
        }
    }
    fn spec(&self, kind: &str, source: &str) -> Result<ArtifactSpec> {
        let a = self.get(kind)?;
        let (url, hosts) = match source {
            "local" => {
                return ArtifactSpec::local_only(&a.sha256, a.bytes.into(), b"GGUF")
                    .map_err(cache_error);
            }
            "huggingface" => (
                format!(
                    "https://huggingface.co/{}/resolve/{}/{}",
                    self.repository, self.revision, a.file
                ),
                ["huggingface.co", "us.aws.cdn.hf.co"],
            ),
            "modelscope" => (
                format!(
                    "https://modelscope.cn/api/v1/models/{}/repo?Revision={}&FilePath={}",
                    self.repository, a.modelscope_revision, a.file
                ),
                ["modelscope.cn", "cdn-lfs-cn-1.modelscope.cn"],
            ),
            _ => return Err(invalid()),
        };
        ArtifactSpec::new(&url, &a.sha256, a.bytes.into(), &hosts, b"GGUF").map_err(cache_error)
    }
}
pub(super) fn cache_descriptors() -> Result<Vec<(String, String, String)>> {
    let c = catalog()?;
    Ok(vec![
        ("model".into(), c.model.file, c.model.sha256),
        ("projector".into(), c.projector.file, c.projector.sha256),
    ])
}
pub(crate) async fn assets(handle: String) -> Result<Vec<VisionAsset>> {
    let client = actor::model_service(&handle)?;
    let catalog = catalog()?;
    let mut items = Vec::new();
    for kind in ["model", "projector"] {
        let a = catalog.get(kind)?;
        let state = ModelCache::observe(&client.settings().cache, &catalog.spec(kind, "local")?)
            .await
            .map_err(cache_error)?;
        items.push(VisionAsset {
            kind: kind.into(),
            filename: a.file.clone(),
            sha256: a.sha256.clone(),
            bytes: a.bytes,
            state: match state.state {
                CacheState::Verified => "verified",
                CacheState::Invalid => "invalid",
                CacheState::Absent => "absent",
                CacheState::Staged => "staged",
            }
            .into(),
        });
    }
    actor::model_service(&handle)?;
    Ok(items)
}
pub(crate) async fn transfer(
    handle: String,
    id: String,
    kind: String,
    source: String,
    path: Option<String>,
) -> Result<()> {
    let catalog = catalog()?;
    let spec = catalog.spec(&kind, &source)?;
    let client = actor::model_service(&handle)?;
    let root = &client.settings().cache;
    resources::admit(root, catalog.get(&kind)?.bytes.into())?;
    let cache = ModelCache::new(root, LIMIT).map_err(cache_error)?;
    if let Some(path) = path {
        let cancel = actor::import_signal(&handle, &id, &path)?;
        cache
            .import_file_with_cancel(&spec, Path::new(&path), cancel)
            .await
            .map_err(cache_error)?;
    } else {
        let cancel = actor::download_signal(&handle, &id)?;
        cache
            .ensure_with_cancel(&spec, cancel)
            .await
            .map_err(cache_error)?;
    }
    actor::model_service(&handle)?;
    Ok(())
}

pub(super) struct Pending {
    id: String,
    digest: String,
    issued: Instant,
}
fn digest(ticket: &str, hash: &str, question: &str) -> Result<String> {
    if question.trim().is_empty()
        || question.len() > 512
        || question.contains('\0')
        || question.contains("<__media__>")
        || question.contains("<|")
    {
        return Err(invalid());
    }
    let c = catalog()?;
    orange_protocol::request_digest(
        "orange-vision-review-v1",
        &(ticket, c.model.sha256, c.projector.sha256, hash, question),
    )
    .map_err(|_| invalid())
}
fn idle(client: &service::Client) -> Result<()> {
    if !matches!(client.view()?.phase.as_str(), "idle" | "stopped") {
        return Err(failure("MODEL_SERVICE_BUSY"));
    }
    Ok(())
}
pub(crate) async fn review(
    handle: String,
    bytes: Vec<u8>,
    question: String,
) -> Result<VisionPreview> {
    if bytes.len() > 640 * 1024 {
        return Err(failure("MEDIA_TOO_LARGE"));
    }
    let image = personal_media::inspect_local("png".into(), bytes).await?;
    if image.width > 2048 || image.height > 2048 || image.width.min(image.height) < 16 {
        return Err(invalid());
    }
    let ticket = Uuid::new_v4().to_string();
    let digest = digest(&ticket, &image.sha256, &question)?;
    let p = Pending {
        id: ticket.clone(),
        digest: digest.clone(),
        issued: Instant::now(),
    };
    actor::call(handle.clone(), move |r, _| {
        let h = r.current(&handle)?;
        idle(h.service.as_ref().ok_or_else(missing)?)?;
        h.vision = Some(p);
        Ok(())
    })
    .await?;
    Ok(VisionPreview {
        ticket,
        image,
        question,
        digest,
    })
}

pub(crate) async fn cancel(handle: String, ticket: String) -> Result<()> {
    actor::call(handle.clone(), move |r, _| {
        let h = r.current(&handle)?;
        if h.vision.as_ref().is_some_and(|p| p.id == ticket) {
            h.vision = None;
        }
        let signals = r.signals.lock().map_err(|_| changed())?;
        if let Some((id, stop)) = &signals.vision
            && *id == ticket
        {
            stop.send_replace(true);
        }
        Ok(())
    })
    .await
}

pub(crate) async fn answer(
    handle: String,
    ticket: String,
    proof: String,
    bytes: Vec<u8>,
    question: String,
) -> Result<VisionReply> {
    use sha2::{Digest, Sha256};
    if bytes.len() > 640 * 1024 {
        return Err(invalid());
    }
    let image_sha = hex::encode(Sha256::digest(&bytes));
    let actual = digest(&ticket, &image_sha, &question)?;
    let id = ticket.clone();
    let host = handle.clone();
    let (settings, mut cancelled) = actor::call(handle.clone(), move |r, _| {
        let h = r.current(&host)?;
        if h.vision.as_ref().is_none_or(|p| p.id != id) {
            return Err(changed());
        }
        let p = h.vision.take().ok_or_else(changed)?;
        if p.digest != actual || proof != actual || p.issued.elapsed() >= Duration::from_secs(120) {
            return Err(changed());
        }
        let client = h.service.as_ref().ok_or_else(missing)?;
        idle(client)?;
        let settings = client.settings().clone();
        let mut signals = r.signals.lock().map_err(|_| changed())?;
        if signals
            .vision
            .as_ref()
            .is_some_and(|(_, s)| s.receiver_count() != 0)
        {
            return Err(failure("MODEL_SERVICE_BUSY"));
        }
        let (tx, rx) = watch::channel(false);
        signals.vision = Some((id, tx));
        Ok((settings, rx))
    })
    .await?;
    let result = tokio::select! {
        biased;
        _=cancelled.changed()=>Err(failure("VISION_CANCELLED")),
        result=tokio::time::timeout(Duration::from_secs(100),run(settings,bytes,question,image_sha))=>result.unwrap_or_else(|_|Err(failure("VISION_TIMEOUT"))),
    };
    actor::call(handle.clone(), move |r, _| {
        r.current(&handle)?;
        let mut signals = r.signals.lock().map_err(|_| changed())?;
        if signals.vision.as_ref().is_none_or(|(id, _)| *id != ticket) {
            return Err(changed());
        }
        let (_, stop) = signals.vision.take().ok_or_else(changed)?;
        if *stop.borrow() {
            return Err(failure("VISION_CANCELLED"));
        }
        result
    })
    .await
}
async fn run(
    settings: Settings,
    bytes: Vec<u8>,
    question: String,
    image_sha: String,
) -> Result<VisionReply> {
    let cache = ModelCache::new(&settings.cache, LIMIT).map_err(cache_error)?;
    let c = catalog()?;
    let model = cache
        .ensure(&c.spec("model", "local")?)
        .await
        .map_err(|_| missing())?;
    let projector = cache
        .ensure(&c.spec("projector", "local")?)
        .await
        .map_err(|_| missing())?;
    service::vision::infer(settings, model, projector, bytes, question, image_sha).await
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn review_binds_exact_input_assets_and_nonce() {
        let d = digest("a", "img", "color").expect("hash the vision approval");
        for (nonce, img, text) in [
            ("b", "img", "color"),
            ("a", "old", "color"),
            ("a", "img", "color "),
        ] {
            assert_ne!(
                d,
                digest(nonce, img, text).expect("hash the vision approval")
            );
        }
        for q in [
            "",
            "  ",
            "<|im_end|>",
            "<__media__>",
            "x\0y",
            &"橙".repeat(171),
        ] {
            assert!(digest("a", "img", q).is_err());
        }
        let c = catalog().expect("load approved models");
        for kind in ["model", "projector"] {
            for source in ["local", "huggingface", "modelscope"] {
                assert!(c.spec(kind, source).is_ok());
            }
            assert!(c.spec(kind, "http://localhost").is_err());
        }
        assert!(c.spec("other", "local").is_err());
    }
}
