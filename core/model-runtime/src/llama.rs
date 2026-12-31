//! Fixed-profile local llama.cpp adapter. No arbitrary URL, remote media, tool execution or paid calls.
use crate::adapter_contract::{CHAT_PATH, EMBEDDINGS_PATH, LocalAdapterSpec, RESPONSES_PATH};
use crate::responses::ResponsesAssembler;
use crate::{
    GenerateRequest, ModelError, ResponseCandidate,
    stream::{ChatAssembler, SseDecoder},
};
use reqwest::{Client, Response, Url};
use serde_json::{Value, json};
use std::time::{Duration, Instant};
use tokio::sync::watch;

/// Monotonic adapter observations, independent of token metering and billing.
#[derive(Debug, Clone, Copy, serde::Serialize)]
pub struct StreamTiming {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub first_visible_text_us: Option<u64>,
    pub complete_us: u64,
}

fn micros(duration: Duration) -> u64 {
    u64::try_from(duration.as_micros()).unwrap_or(u64::MAX)
}

#[derive(Clone, Copy, Default, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum LocalTextProtocol {
    #[default]
    ChatCompletions,
    Responses,
}
impl LocalTextProtocol {
    fn path(self) -> &'static str {
        match self {
            Self::ChatCompletions => CHAT_PATH,
            Self::Responses => RESPONSES_PATH,
        }
    }
}
/// Diagnostics contain no request body, endpoint, credentials or model output.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GenerationStage {
    Input,
    Submission,
    Stream,
    Completion,
}

#[derive(Debug, thiserror::Error)]
#[error("model {stage:?} failed (HTTP {status:?}): {cause}")]
pub struct GenerationFailure {
    pub stage: GenerationStage,
    pub status: Option<u16>,
    pub cause: ModelError,
}
impl GenerationFailure {
    fn at(stage: GenerationStage, cause: ModelError) -> Self {
        Self {
            stage,
            status: None,
            cause,
        }
    }
    fn http(stage: GenerationStage, status: reqwest::StatusCode, cause: ModelError) -> Self {
        Self {
            stage,
            status: Some(status.as_u16()),
            cause,
        }
    }
    /// Only a failed, read-only token count can be attempted again.
    pub fn transient_input(&self) -> bool {
        self.stage == GenerationStage::Input
            && matches!(self.cause, ModelError::Unavailable)
            && matches!(self.status, None | Some(408 | 502 | 503 | 504))
    }
}

/// The checked projection and its immutable request stay paired. A prepared
/// request is consumed by submission and cannot be cloned or dispatched twice.
pub struct PreparedGeneration<'a> {
    client: &'a LlamaClient,
    request: &'a GenerateRequest,
    body: Value,
    input_tokens: u64,
}
impl PreparedGeneration<'_> {
    pub fn input_tokens(&self) -> u64 {
        self.input_tokens
    }
    pub async fn submit(
        self,
        mut cancellation: watch::Receiver<bool>,
    ) -> Result<ResponseCandidate, GenerationFailure> {
        let cancelled =
            || GenerationFailure::at(GenerationStage::Submission, ModelError::Cancelled);
        if *cancellation.borrow() || cancellation.has_changed().is_err() {
            return Err(cancelled());
        }
        tokio::select! {
            biased;
            _=cancellation.changed()=>Err(cancelled()),
            result=self.client.send_checked(self.request,self.body,None)=>result.map(|(answer,_)|answer),
        }
    }
}
#[derive(Clone)]
pub struct LlamaClient {
    quotation_grammar: Option<String>,
    protocol: LocalTextProtocol,
    client: Client,
    endpoint: Url,
    key: String,
    model: String,
    context_tokens: u32,
}
impl LlamaClient {
    pub fn with_protocol(mut self, protocol: LocalTextProtocol) -> Self {
        self.protocol = protocol;
        self
    }
    /// Local llama.cpp sampling constraint for a span already authorized by the host.
    /// Caller-provided text is encoded as literal Unicode scalars, never parsed as grammar syntax.
    pub fn for_verbatim_retry(&self, text: &str) -> Result<Option<Self>, ModelError> {
        if text.is_empty() || text.len() > 65536 {
            return Err(ModelError::Limit);
        }
        use std::fmt::Write;
        let mut grammar = String::from("root ::= \"");
        for c in text.chars() {
            let value = u32::from(c);
            if value <= 0xffff {
                write!(&mut grammar, "\\u{value:04X}").expect("write scalar")
            } else {
                write!(&mut grammar, "\\U{value:08X}").expect("write scalar")
            }
        }
        grammar.push('"');
        let mut client = self.clone();
        client.quotation_grammar = Some(grammar);
        Ok(Some(client))
    }
    /// Private filesystem IPC for an owned local backend, without a TCP port race.
    #[cfg(unix)]
    pub fn private_socket(
        socket: &std::path::Path,
        key: String,
        model: String,
        context_tokens: u32,
    ) -> Result<Self, ModelError> {
        use std::os::unix::{
            ffi::OsStrExt,
            fs::{FileTypeExt, MetadataExt},
        };
        let parent = socket.parent().ok_or(ModelError::Invalid)?;
        let parent_meta = std::fs::symlink_metadata(parent).map_err(|_| ModelError::Unavailable)?;
        let metadata = std::fs::symlink_metadata(socket).map_err(|_| ModelError::Unavailable)?;
        if !socket.is_absolute()
            || socket.as_os_str().as_bytes().len() > 100
            || !parent_meta.is_dir()
            || parent_meta.mode() & 0o077 != 0
            || !metadata.file_type().is_socket()
            || key.len() < 32
            || key.len() > 256
            || !key.bytes().all(|b| b.is_ascii_alphanumeric())
            || !orange_protocol::valid_id(&model)
            || !(256..=32768).contains(&context_tokens)
        {
            return Err(ModelError::Invalid);
        }
        let client = Client::builder()
            .unix_socket(socket)
            // Do not reuse an idle HTTP connection across local test builds.
            .pool_max_idle_per_host(0)
            .retry(reqwest::retry::never())
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(120))
            .build()
            .map_err(|_| ModelError::Unavailable)?;
        Ok(Self {
            quotation_grammar: None,
            protocol: LocalTextProtocol::default(),
            client,
            endpoint: Url::parse("http://localhost/").map_err(|_| ModelError::Invalid)?,
            key,
            model,
            context_tokens,
        })
    }
    pub fn new(
        endpoint: &str,
        key: String,
        model: String,
        context_tokens: u32,
    ) -> Result<Self, ModelError> {
        let url = Url::parse(endpoint).map_err(|_| ModelError::Invalid)?;
        if url.scheme() != "http"
            || url.host_str() != Some("127.0.0.1")
            || url.port().is_none()
            || url.path() != "/"
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || key.len() < 32
            || !orange_protocol::valid_id(&model)
            || !(256..=32768).contains(&context_tokens)
        {
            return Err(ModelError::Invalid);
        }
        let client = Client::builder()
            .retry(reqwest::retry::never())
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(120))
            .build()
            .map_err(|_| ModelError::Unavailable)?;
        Ok(Self {
            quotation_grammar: None,
            protocol: LocalTextProtocol::default(),
            client,
            endpoint: url,
            key,
            model,
            context_tokens,
        })
    }
    fn require_text(&self) -> Result<(), ModelError> {
        match crate::manifest::find(&self.model) {
            // Additional private text profiles (including the reviewed code model) have a separate
            // operator pin and select this text transport explicitly. They never gain a vector route.
            Err(crate::manifest::ManifestError::NotFound) => Ok(()),
            Ok(version) if matches!(LocalAdapterSpec::for_version(&version.receipt().manifest)?, LocalAdapterSpec::Text { context_tokens, .. } if self.context_tokens <= context_tokens) => {
                Ok(())
            }
            _ => Err(ModelError::Invalid),
        }
    }
    fn url(&self, path: &str) -> Result<Url, ModelError> {
        self.endpoint.join(path).map_err(|_| ModelError::Invalid)
    }
    pub async fn health(&self) -> Result<(), ModelError> {
        let response = self
            .client
            .get(self.url("health")?)
            .bearer_auth(&self.key)
            .timeout(Duration::from_secs(2))
            .send()
            .await
            .map_err(|_| ModelError::Unavailable)?;
        let value: Value =
            serde_json::from_slice(&bounded(response).await?).map_err(|_| ModelError::Protocol)?;
        if value["status"] != "ok" {
            return Err(ModelError::Unavailable);
        }
        Ok(())
    }
    async fn post(&self, path: &str, body: &Value) -> Result<Response, ModelError> {
        self.client
            .post(self.url(path)?)
            .bearer_auth(&self.key)
            .json(body)
            .send()
            .await
            .map_err(|_| ModelError::Unavailable)
    }
    async fn json(&self, path: &str, body: Value) -> Result<Value, ModelError> {
        let response = self.post(path, &body).await?;
        serde_json::from_slice(&bounded(response).await?).map_err(|_| ModelError::Protocol)
    }
    fn request(&self, request: &GenerateRequest, stream: bool) -> Result<Value, ModelError> {
        self.require_text()?;
        request.validate()?;
        self.body(request, stream)
    }
    fn body(&self, request: &GenerateRequest, stream: bool) -> Result<Value, ModelError> {
        if request.model_version != self.model {
            return Err(ModelError::Invalid);
        }
        if matches!(self.protocol, LocalTextProtocol::Responses) {
            let mut body = crate::responses::request_body(request, stream);
            if stream && let Some(grammar) = &self.quotation_grammar {
                if !request.tools.is_empty() {
                    return Err(ModelError::Invalid);
                }
                // The pinned llama.cpp Responses endpoint merges its own extra_params.
                // Keep the native input, output items and token-count endpoint on MP-01.
                body["extra_params"] = json!({"grammar":grammar});
            }
            return Ok(body);
        }
        let messages: Vec<Value> = request.messages.iter().map(|message| {
            let mut value=json!({"role":message.role,"content":message.content});
            if let Some(id)=&message.tool_call_id {value["tool_call_id"]=json!(id);}
            if !message.tool_calls.is_empty() {
                value["tool_calls"]=Value::Array(message.tool_calls.iter().map(|call|json!({"id":call.id,"type":"function","function":{"name":call.name,"arguments":call.arguments.to_string()}})).collect());
            }
            value
        }).collect();
        let mut body = json!({"model":self.model,"messages":messages,"max_tokens":request.max_output_tokens,
            "n":1,"seed":42,"temperature":0,"stream":stream,"cache_prompt":false});
        if stream {
            body["stream_options"] = json!({"include_usage":true});
            if let Some(grammar) = &self.quotation_grammar {
                if !request.tools.is_empty() {
                    return Err(ModelError::Invalid);
                }
                body["grammar"] = json!(grammar);
            }
        }
        if !request.tools.is_empty() {
            body["tools"]=Value::Array(request.tools.iter().map(|t|json!({"type":"function","function":{"name":t.name,"description":t.description,"parameters":t.parameters}})).collect());
        }
        Ok(body)
    }
    /// Count the actual fixed model/template projection, not a client-provided hint.
    pub async fn input_tokens(&self, request: &GenerateRequest) -> Result<u64, ModelError> {
        self.count_input(request)
            .await
            .map_err(|failure| failure.cause)
    }
    async fn count_input(&self, request: &GenerateRequest) -> Result<u64, GenerationFailure> {
        let body = self
            .request(request, false)
            .map_err(|e| GenerationFailure::at(GenerationStage::Input, e))?;
        self.count_body(request, &body).await
    }
    async fn count_body(
        &self,
        request: &GenerateRequest,
        body: &Value,
    ) -> Result<u64, GenerationFailure> {
        let stage = GenerationStage::Input;
        let input = |cause| GenerationFailure::at(stage, cause);
        let response = self
            .post(&format!("{}/input_tokens", self.protocol.path()), body)
            .await
            .map_err(input)?;
        let status = response.status();
        check_status(status).map_err(|e| GenerationFailure::http(stage, status, e))?;
        let value: Value = serde_json::from_slice(&bounded(response).await.map_err(input)?)
            .map_err(|_| input(ModelError::Protocol))?;
        let count = value["input_tokens"]
            .as_u64()
            .ok_or_else(|| input(ModelError::Protocol))?;
        if count
            .checked_add(u64::from(request.max_output_tokens))
            .is_none_or(|n| n > u64::from(self.context_tokens))
        {
            return Err(input(ModelError::Limit));
        }
        Ok(count)
    }
    /// Prepare without inference. The caller must still acquire its own
    /// authorization and budget immediately before consuming the result.
    pub async fn prepare<'a>(
        &'a self,
        request: &'a GenerateRequest,
    ) -> Result<PreparedGeneration<'a>, GenerationFailure> {
        let input_tokens = self.count_input(request).await?;
        let body = self
            .request(request, true)
            .map_err(|e| GenerationFailure::at(GenerationStage::Input, e))?;
        Ok(PreparedGeneration {
            client: self,
            request,
            body,
            input_tokens,
        })
    }
    /// Text-only MP-03 route, restricted to the separately audited local embedding profile.
    pub async fn embed(
        &self,
        texts: &[String],
        mut cancellation: watch::Receiver<bool>,
    ) -> Result<crate::embeddings::BatchResult, ModelError> {
        crate::embeddings::validate_texts(texts)?;
        if !matches!(
            LocalAdapterSpec::bundled(&self.model)?,
            LocalAdapterSpec::Embedding { .. }
        ) {
            return Err(ModelError::Invalid);
        }
        if *cancellation.borrow() {
            return Err(ModelError::Cancelled);
        }
        let body = json!({"model":self.model,"input":texts,"encoding_format":"float"});
        let fetch = async {
            let response = self.post(EMBEDDINGS_PATH, &body).await?;
            match response.status().as_u16() {
                400 => return Err(ModelError::Invalid),
                413 | 422 => return Err(ModelError::Limit),
                _ => {}
            }
            serde_json::from_slice::<crate::embeddings::BatchResult>(&bounded(response).await?)
                .map_err(|_| ModelError::Protocol)
        };
        let mut batch = tokio::select! {
            _=cancellation.changed()=>return Err(ModelError::Cancelled),
            result=fetch=>result?,
        };
        batch.verify(texts.len())?;
        Ok(batch)
    }
    /// Whole-content retokenization; caller chooses a versioned canonical projection.
    pub async fn tokenize(&self, content: &str) -> Result<Vec<i64>, ModelError> {
        self.require_text()?;
        if content.len() > 1024 * 1024 {
            return Err(ModelError::Limit);
        }
        let value = self
            .json(
                "tokenize",
                json!({"content":content,"add_special":false,"parse_special":false}),
            )
            .await?;
        value["tokens"]
            .as_array()
            .ok_or(ModelError::Protocol)?
            .iter()
            .map(|v| v.as_i64().filter(|&n| n >= 0).ok_or(ModelError::Protocol))
            .collect()
    }
    pub async fn generate(
        &self,
        request: &GenerateRequest,
        cancellation: watch::Receiver<bool>,
    ) -> Result<ResponseCandidate, ModelError> {
        self.generate_measured(request, cancellation)
            .await
            .map(|(candidate, _)| candidate)
    }

    pub async fn generate_measured(
        &self,
        request: &GenerateRequest,
        cancellation: watch::Receiver<bool>,
    ) -> Result<(ResponseCandidate, StreamTiming), ModelError> {
        self.generate_observed(request, cancellation, None).await
    }

    /// A bounded latest-value channel never blocks inference. This output
    /// cannot be used for tool dispatch, persistent history or accounting.
    pub async fn generate_observed(
        &self,
        request: &GenerateRequest,
        mut cancellation: watch::Receiver<bool>,
        preview: Option<watch::Sender<String>>,
    ) -> Result<(ResponseCandidate, StreamTiming), ModelError> {
        if *cancellation.borrow() {
            return Err(ModelError::Cancelled);
        }
        // Dropped cancellation authority also fails closed. No network-level inference retries.
        tokio::select! {
            _=cancellation.changed()=>Err(ModelError::Cancelled),
            result=self.generate_inner(request,preview.filter(|_|request.tools.is_empty()))=>result,
        }
    }
    /// Private text-only chat. "length" is a final, explicitly unfinished
    /// segment. The strict tool/agent generation API remains fail-closed.
    pub async fn generate_interactive(
        &self,
        request: &GenerateRequest,
        mut cancellation: watch::Receiver<bool>,
        preview: Option<watch::Sender<String>>,
    ) -> Result<ResponseCandidate, ModelError> {
        if *cancellation.borrow() {
            return Err(ModelError::Cancelled);
        }
        self.require_text()?;
        request.validate_interactive()?;
        if !matches!(self.protocol, LocalTextProtocol::ChatCompletions)
            || self.quotation_grammar.is_some()
        {
            return Err(ModelError::Invalid);
        }
        let send = async {
            let body = self.body(request, false)?;
            self.count_body(request, &body).await.map_err(|f| f.cause)?;
            let response = self
                .client
                .post(self.url(self.protocol.path())?)
                .bearer_auth(&self.key)
                .json(&self.body(request, true)?)
                .timeout(Duration::from_secs(if request.max_output_tokens > 2048 {
                    480
                } else {
                    180
                }))
                .send()
                .await
                .map_err(|_| ModelError::Unavailable)?;
            check_status(response.status())?;
            let (stream, _, _) = self
                .receive_stream(response, preview, Instant::now())
                .await?;
            let candidate = stream.finish_interactive()?;
            if candidate
                .native_usage
                .as_ref()
                .is_some_and(|u| u.output_tokens > u64::from(request.max_output_tokens))
            {
                return Err(ModelError::Limit);
            }
            Ok(candidate)
        };
        tokio::select! {biased; _=cancellation.changed()=>Err(ModelError::Cancelled),result=send=>result}
    }
    async fn generate_inner(
        &self,
        request: &GenerateRequest,
        preview: Option<watch::Sender<String>>,
    ) -> Result<(ResponseCandidate, StreamTiming), ModelError> {
        let ready = self.prepare(request).await.map_err(|f| f.cause)?;
        self.send_checked(ready.request, ready.body, preview)
            .await
            .map_err(|f| f.cause)
    }
    async fn send_checked(
        &self,
        request: &GenerateRequest,
        body: Value,
        preview: Option<watch::Sender<String>>,
    ) -> Result<(ResponseCandidate, StreamTiming), GenerationFailure> {
        let start = Instant::now();
        let response = self
            .post(self.protocol.path(), &body)
            .await
            .map_err(|e| GenerationFailure::at(GenerationStage::Submission, e))?;
        let status = response.status();
        check_status(status)
            .map_err(|e| GenerationFailure::http(GenerationStage::Submission, status, e))?;
        let (chat, responses, first_visible_text_us) = self
            .receive_stream(response, preview, start)
            .await
            .map_err(|e| GenerationFailure::http(GenerationStage::Stream, status, e))?;
        let candidate = self
            .finish_stream(request, chat, responses)
            .map_err(|e| GenerationFailure::http(GenerationStage::Completion, status, e))?;
        Ok((
            candidate,
            StreamTiming {
                first_visible_text_us,
                complete_us: micros(start.elapsed()),
            },
        ))
    }
    async fn receive_stream(
        &self,
        mut response: Response,
        preview: Option<watch::Sender<String>>,
        start: Instant,
    ) -> Result<(ChatAssembler, ResponsesAssembler, Option<u64>), ModelError> {
        let mut first_visible_text_us = None;
        if !response
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.split(';').next() == Some("text/event-stream"))
        {
            return Err(ModelError::Protocol);
        }
        let mut decoder = SseDecoder::default();
        let mut chat = ChatAssembler::default();
        let mut responses = crate::responses::ResponsesAssembler::default();
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|_| ModelError::Unavailable)?
        {
            let received = start.elapsed();
            for event in decoder.push(&chunk)? {
                match self.protocol {
                    LocalTextProtocol::ChatCompletions => chat.event(&event)?,
                    LocalTextProtocol::Responses => responses.event(&event)?,
                }
                if let Some(sender) = &preview {
                    let text = match self.protocol {
                        LocalTextProtocol::ChatCompletions => chat.visible_prefix(),
                        LocalTextProtocol::Responses => responses.visible_prefix(),
                    };
                    if let Some(text) = text.filter(|s| {
                        !s.is_empty() && s.len() <= orange_protocol::personal_stream::PREVIEW_LIMIT
                    }) {
                        sender.send_if_modified(|old| {
                            if text.len() <= old.len() || !text.starts_with(old.as_str()) {
                                return false;
                            }
                            old.push_str(&text[old.len()..]);
                            true
                        });
                    }
                }
                if first_visible_text_us.is_none()
                    && match self.protocol {
                        LocalTextProtocol::ChatCompletions => chat.has_visible_text(),
                        LocalTextProtocol::Responses => responses.has_visible_text(),
                    }
                {
                    first_visible_text_us = Some(micros(received));
                }
            }
        }
        decoder.finish()?;
        Ok((chat, responses, first_visible_text_us))
    }
    fn finish_stream(
        &self,
        request: &GenerateRequest,
        chat: ChatAssembler,
        responses: ResponsesAssembler,
    ) -> Result<ResponseCandidate, ModelError> {
        let candidate = match self.protocol {
            LocalTextProtocol::ChatCompletions => chat.finish()?,
            LocalTextProtocol::Responses => {
                responses.finish(&self.model, request.max_output_tokens)?
            }
        };
        if candidate
            .native_usage
            .as_ref()
            .is_some_and(|usage| usage.output_tokens > u64::from(request.max_output_tokens))
        {
            return Err(ModelError::Limit);
        }
        if candidate
            .tool_calls
            .iter()
            .any(|call| !request.tools.iter().any(|tool| tool.name == call.name))
        {
            return Err(ModelError::Protocol);
        }
        Ok(candidate)
    }
}
fn check_status(status: reqwest::StatusCode) -> Result<(), ModelError> {
    if status == reqwest::StatusCode::TOO_MANY_REQUESTS {
        return Err(ModelError::RateLimited);
    }
    if status.is_success() {
        Ok(())
    } else {
        Err(ModelError::Unavailable)
    }
}
async fn bounded(mut response: Response) -> Result<Vec<u8>, ModelError> {
    check_status(response.status())?;
    const MAX: usize = 8 * 1024 * 1024;
    if response.content_length().is_some_and(|n| n > MAX as u64) {
        return Err(ModelError::Limit);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| ModelError::Unavailable)?
    {
        if chunk.len() > MAX - bytes.len() {
            return Err(ModelError::Limit);
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use orange_protocol::model::{Message, Role, ToolCall};
    #[tokio::test]
    async fn bundled_capabilities_reject_cross_modality_before_any_http_request() {
        let local = |model: &str, context| {
            LlamaClient::new("http://127.0.0.1:1/", "k".repeat(32), model.into(), context)
                .expect("local transport")
        };
        let (_, cancel) = watch::channel(false);
        let strings = vec!["query: sample".into()];
        for id in [
            "qwen-local-test-v1",
            "looks-like-an-embedding-model",
            "sdxl-base-1.0-euler-fp16-mps-v1",
        ] {
            assert!(matches!(
                local(id, 512).embed(&strings, cancel.clone()).await,
                Err(ModelError::Invalid)
            ));
        }
        for (id, ctx) in [
            (crate::embeddings::PROFILE, 512),
            ("whisper-small-ct2-int8-cpu-v1", 4096),
            ("qwen-local-test-v1", 8192),
        ] {
            let client = local(id, ctx);
            assert!(matches!(
                client.tokenize("sample").await,
                Err(ModelError::Invalid)
            ));
            let request = GenerateRequest {
                invocation_id: "one".into(),
                model_version: id.into(),
                max_output_tokens: 10,
                tools: vec![],
                messages: vec![Message::plain(Role::User, "sample".into())],
            };
            assert!(matches!(
                client.input_tokens(&request).await,
                Err(ModelError::Invalid)
            ));
        }
        let text = local("qwen-local-test-v1", 4096);
        let request = GenerateRequest {
            invocation_id: "privacy".into(),
            model_version: "qwen-local-test-v1".into(),
            max_output_tokens: 10,
            tools: vec![],
            messages: vec![Message::plain(Role::User, "sample".into())],
        };
        assert_eq!(
            text.request(&request, true)
                .expect("valid Chat Completions payload")["cache_prompt"],
            false
        );
        let body = text
            .with_protocol(LocalTextProtocol::Responses)
            .request(&request, true)
            .expect("valid Responses payload");
        assert_eq!(body["cache_prompt"], false);
        assert_eq!(body["store"], false);
        assert!(body.get("previous_response_id").is_none());
        assert!(
            local("private-reviewed-text-alias", 4096)
                .require_text()
                .is_ok()
        );
        assert!(matches!(
            LocalAdapterSpec::bundled(crate::embeddings::PROFILE),
            Ok(LocalAdapterSpec::Embedding {
                dimensions: 384,
                ..
            })
        ));
    }

    #[test]
    fn verbatim_retry_escapes_unicode_and_metacharacters_without_mutating_the_default_client() {
        let client = LlamaClient::new(
            "http://127.0.0.1:8000/",
            "k".repeat(32),
            "model".into(),
            2048,
        )
        .expect("local configuration");
        let restricted = client
            .for_verbatim_retry("a\"\n😀|")
            .expect("quoted literals")
            .expect("native grammar");
        assert_eq!(
            restricted.quotation_grammar.as_deref(),
            Some(r#"root ::= "\u0061\u0022\u000A\U0001F600\u007C""#)
        );
        assert!(client.quotation_grammar.is_none());
        assert!(client.for_verbatim_retry(&"x".repeat(65537)).is_err());
        let responses = client.with_protocol(LocalTextProtocol::Responses);
        let restricted = responses
            .for_verbatim_retry("x")
            .expect("literal grammar")
            .expect("pinned local backend");
        let request = GenerateRequest {
            invocation_id: "inv".into(),
            model_version: "model".into(),
            max_output_tokens: 16,
            tools: vec![],
            messages: vec![Message::plain(Role::User, "quote".into())],
        };
        let body = restricted
            .request(&request, true)
            .expect("Responses request");
        assert_eq!(body["extra_params"]["grammar"], r#"root ::= "\u0078""#);
        assert!(body.get("messages").is_none() && body.get("input").is_some());
        assert!(
            responses
                .request(&request, true)
                .expect("normal request")
                .get("extra_params")
                .is_none()
        );
        assert!(
            restricted
                .request(&request, false)
                .expect("count projection")
                .get("extra_params")
                .is_none()
        );
    }
    #[test]
    fn internal_tool_calls_map_to_native_function_history() {
        let client = LlamaClient::new(
            "http://127.0.0.1:44099/",
            "k".repeat(32),
            "local-model".into(),
            2048,
        )
        .expect("local client");
        let request = GenerateRequest {
            invocation_id: "inv".into(),
            model_version: "local-model".into(),
            max_output_tokens: 100,
            tools: vec![],
            messages: vec![
                Message::plain(Role::User, "read".into()),
                Message {
                    role: Role::Assistant,
                    content: "".into(),
                    tool_calls: vec![ToolCall {
                        id: "call-1".into(),
                        name: "read_file".into(),
                        arguments: json!({"path":"note.txt"}),
                    }],
                    tool_call_id: None,
                },
                Message {
                    role: Role::Tool,
                    content: "result".into(),
                    tool_calls: vec![],
                    tool_call_id: Some("call-1".into()),
                },
            ],
        };
        let body = client.request(&request, true).expect("body");
        assert_eq!(
            body["messages"][1]["tool_calls"][0],
            json!({"id":"call-1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"note.txt\"}"}})
        );
        assert_eq!(body["messages"][2]["tool_call_id"], "call-1");
        assert_eq!(body["messages"][2]["role"], "tool");
        assert!(
            body["messages"][1]["tool_calls"][0]
                .get("arguments")
                .is_none()
        );
    }
}
