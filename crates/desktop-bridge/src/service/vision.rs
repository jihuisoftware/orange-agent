//! A CPU-only, single question model. The executable and its manifest are
//! authenticated by Settings. Only an application-private Unix socket is used.
use super::Settings;
use crate::{
    api::{host::BridgeError, vision::VisionReply},
    host::failure,
};
use orange_model_runtime::cache::VerifiedArtifact;
use serde_json::Value;
type Result<T> = std::result::Result<T, BridgeError>;
const ALIAS: &str = "orange-vision-v1";
fn rejected() -> BridgeError {
    failure("VISION_RESPONSE_INVALID")
}
fn response(value: Value, image_sha256: String) -> Result<VisionReply> {
    let choices = value["choices"].as_array().ok_or_else(rejected)?;
    if choices.len() != 1 || value["model"] != ALIAS || value.get("error").is_some() {
        return Err(rejected());
    }
    let item = &choices[0];
    let msg = &item["message"];
    let text = msg["content"].as_str().ok_or_else(rejected)?.trim();
    if item["index"] != 0
        || item["finish_reason"] != "stop"
        || msg["role"] != "assistant"
        || msg.get("tool_calls").is_some()
        || msg.get("function_call").is_some()
        || text.is_empty()
        || text.len() > 8192
        || text.contains('\0')
    {
        return Err(rejected());
    }
    let count = |key: &str| {
        value["usage"][key]
            .as_u64()
            .and_then(|n| u32::try_from(n).ok())
            .ok_or_else(rejected)
    };
    let input_tokens = count("prompt_tokens")?;
    let output_tokens = count("completion_tokens")?;
    if !(1..=2048).contains(&input_tokens)
        || !(1..=192).contains(&output_tokens)
        || input_tokens + output_tokens > 2048
        || count("total_tokens")? != input_tokens + output_tokens
    {
        return Err(rejected());
    }
    Ok(VisionReply {
        text: text.into(),
        input_tokens,
        output_tokens,
        image_sha256,
    })
}

#[cfg(unix)]
mod lifetime;
#[cfg(unix)]
pub(crate) use lifetime::reserve;

#[cfg(unix)]
mod local {
    use super::*;
    use crate::service::io;
    use base64::{Engine, engine::general_purpose::STANDARD};
    use lifetime::Lifetime;
    use std::{
        path::Path,
        process::{Child, Command},
        time::Duration,
    };
    use uuid::Uuid;
    fn offline() -> BridgeError {
        failure("VISION_UNAVAILABLE")
    }
    struct Process {
        child: Child,
        lifetime: Lifetime,
    }
    impl Process {
        fn check(&mut self) -> Result<bool> {
            if self.child.try_wait().map_err(|_| offline())?.is_some() {
                return Err(offline());
            }
            self.lifetime.observe()
        }
        fn retire(&mut self) -> Result<()> {
            if self.child.try_wait().map_err(|_| offline())?.is_none() {
                if self.child.kill().is_err()
                    && self.child.try_wait().map_err(|_| offline())?.is_none()
                {
                    return Err(offline());
                }
                self.child.wait().map_err(|_| offline())?;
            }
            self.lifetime.finish()
        }
    }
    impl Drop for Process {
        fn drop(&mut self) {
            let _ = self.retire();
        }
    }
    fn launch(
        lifetime: Lifetime,
        backend: &Path,
        ipc: &Path,
        model: &Path,
        projection: &Path,
        socket: &Path,
        key: &str,
    ) -> Result<Process> {
        let mut command = Command::new(backend);
        command
            .env_clear()
            .current_dir(ipc)
            .arg("-m")
            .arg(model)
            .arg("--mmproj")
            .arg(projection)
            .arg("--host")
            .arg(socket)
            .args([
                "--alias",
                ALIAS,
                "--offline",
                "--no-ui",
                "--no-ui-mcp-proxy",
                "--no-slots",
                "-c",
                "2048",
                "-ngl",
                "0",
                "-np",
                "1",
                "--threads",
                "2",
                "--threads-batch",
                "2",
                "--no-mmproj-offload",
                "--no-warmup",
                "--cache-ram",
                "0",
                "--jinja",
                "--no-context-shift",
                "--sleep-idle-seconds",
                "30",
            ]);
        lifetime.attach(&mut command, key)?;
        let child = command.spawn().map_err(|_| offline())?;
        Ok(Process { child, lifetime })
    }
    #[cfg(all(test, feature = "vision-process-tests"))]
    mod crash;
    pub(super) async fn run(
        settings: Settings,
        model: VerifiedArtifact,
        projection: VerifiedArtifact,
        pixels: Vec<u8>,
        question: String,
        image_sha: String,
    ) -> Result<VisionReply> {
        settings.bundle.verify_programs()?;
        let ipc = io::directory(&settings.ipc)?;
        let lifetime = Lifetime::begin(&ipc)?;
        let socket = lifetime.path()?;
        let client = reqwest::Client::builder()
            .unix_socket(socket.as_path())
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .connect_timeout(Duration::from_secs(2))
            .timeout(Duration::from_secs(80))
            .build()
            .map_err(|_| offline())?;
        let key = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
        let mut process = launch(
            lifetime,
            &settings.bundle.backend,
            &ipc,
            model.path(),
            projection.path(),
            &socket,
            &key,
        )?;
        loop {
            if process.check()?
                && client
                    .get("http://localhost/health")
                    .bearer_auth(&key)
                    .timeout(Duration::from_secs(1))
                    .send()
                    .await
                    .is_ok_and(|v| v.status() == 200)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(80)).await;
        }
        // Check that this is the authenticated API, not an accidentally anonymous listener.
        if !process.check()?
            || client
                .get("http://localhost/v1/models")
                .timeout(Duration::from_secs(3))
                .send()
                .await
                .map_err(|_| offline())?
                .status()
                != 401
        {
            return Err(offline());
        }
        let body = serde_json::json!({"model":ALIAS,"temperature":0,"max_tokens":192,"stream":false,
        "messages":[{"role":"user","content":[
            {"type":"image_url","image_url":{"url":format!("data:image/png;base64,{}",STANDARD.encode(&pixels))}},
            {"type":"text","text":question}]}]});
        let mut r = client
            .post("http://localhost/v1/chat/completions")
            .bearer_auth(&key)
            .json(&body)
            .send()
            .await
            .map_err(|_| offline())?;
        if r.status() != 200 || r.content_length().is_some_and(|n| n > 65536) {
            return Err(rejected());
        }
        let mut raw = Vec::new();
        while let Some(chunk) = r.chunk().await.map_err(|_| offline())? {
            if raw.len() + chunk.len() > 65536 {
                return Err(rejected());
            }
            raw.extend_from_slice(&chunk);
        }
        process.retire().map_err(|_| failure("VISION_CLEANUP"))?;
        response(
            serde_json::from_slice(&raw).map_err(|_| rejected())?,
            image_sha,
        )
    }
}
pub(crate) async fn infer(
    settings: Settings,
    model: VerifiedArtifact,
    projection: VerifiedArtifact,
    pixels: Vec<u8>,
    question: String,
    image_sha: String,
) -> Result<VisionReply> {
    #[cfg(unix)]
    {
        local::run(settings, model, projection, pixels, question, image_sha).await
    }
    #[cfg(not(unix))]
    {
        let _ = (settings, model, projection, pixels, question, image_sha);
        Err(failure("MODEL_PLATFORM_UNAVAILABLE"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn no_tools_truncation_foreign_models_or_unaccounted_output() {
        let good = json!({"model":ALIAS,"choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":" blue "}}],
            "usage":{"prompt_tokens":178,"completion_tokens":2,"total_tokens":180}});
        assert_eq!(
            response(good.clone(), "hash".into())
                .expect("parse response")
                .text,
            "blue"
        );
        for (pointer, value) in [
            ("/model", json!("other")),
            ("/choices/0/finish_reason", json!("length")),
            ("/usage/total_tokens", json!(0)),
            ("/choices/0/message/content", json!(" ")),
            ("/choices/0/message/role", json!("tool")),
        ] {
            let mut bad = good.clone();
            *bad.pointer_mut(pointer).expect("locate test field") = value;
            assert!(response(bad, "x".into()).is_err());
        }
        let mut bad = good;
        bad["choices"][0]["message"]["tool_calls"] = json!([{"name":"x"}]);
        assert!(response(bad, "x".into()).is_err());
    }
}
