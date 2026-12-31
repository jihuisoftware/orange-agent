//! Temporary text routing. Sessions, secrets and tool authority are never
//! transferred across backends. Discovery is explicit and process-local.
use super::{BridgeError, failure, local_txt, owned_node, runs};
use crate::api::gateway::{LoopbackReview, TextReceipt, TextRoute};
use serde_json::{Value, json};
use std::time::{Duration, Instant};
use tokio::sync::watch;
use uuid::Uuid;
mod external;
pub(crate) mod limits;
mod loopback;
mod stream;
type Result<T> = std::result::Result<T, BridgeError>;
pub(super) const CHAT: &str = "chat_completions";
pub(super) const RESPONSES: &str = "responses";
const OLLAMA: &str = "ollama_chat";
const MAX: u32 = 512;
const TTL: i64 = 120;
// Shared by every non-embedded text route. Check both raw inputs and the
// final composed prompt. This guard grants no permission to send a request.
use std::sync::LazyLock;
static PRIVATE: LazyLock<regex::Regex> = LazyLock::new(|| {
    // Keep the same policy as ModelNeed. The fixtures cover both a raw
    // selection and the serialized text embedded in another request.
    regex::Regex::new(concat!(
        "(?i)",
        r#"[\[【［]\s*(?:仅本机|local[- ]only)\s*[\]】］]|"#,
        r#"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----|"#,
        r#"(?:api[ _-]?key|password|passphrase|(?:access|refresh|id|x-auth)[ _-]?token|client[ _-]?secret|secret[ _-]?access[ _-]?key|private[ _-]?key|密码|密钥|口令|私钥)(?:\\?["'])?\s*[:=：]\s*\S|"#,
        r#"authorization(?:\\?["'])?\s*[:=：]\s*(?:\\?["'])?(?:bearer|basic|token)\s+\S|"#,
        r#"(?:https?|postgres(?:ql)?|mysql|redis|mongodb(?:\+srv)?)://[^/\s<>:@]+:[^/\s<>@]+@"#,
    )).expect("credential and local-only pattern")
});

pub(super) fn requires_local(text: &str) -> bool {
    PRIVATE.is_match(text)
}
pub(super) fn allow_outbound(text: &str) -> Result<()> {
    if requires_local(text) {
        return Err(failure("TEXT_LOCAL_ONLY"));
    }
    Ok(())
}

fn invalid() -> BridgeError {
    failure("ROUTE_INVALID")
}
fn stale() -> BridgeError {
    failure("ROUTE_CHANGED")
}
fn protocol_error() -> BridgeError {
    failure("ROUTE_PROTOCOL")
}
/// Interactive conversation only. Automation, tools and orders keep their own caps.
pub(super) fn chat_budget(limit: u32) -> Result<()> {
    if matches!(limit, 1024 | 2048 | 4096 | 8192) {
        Ok(())
    } else {
        budget(limit)
    }
}
pub(super) fn budget(limit: u32) -> Result<()> {
    if matches!(limit, 64 | 128 | 256 | 512) {
        Ok(())
    } else {
        Err(failure("ROUTE_BUDGET"))
    }
}
fn pin(mut route: TextRoute) -> Result<TextRoute> {
    route.id =
        orange_protocol::request_digest("orange-text-route-v1", &route).map_err(|_| invalid())?;
    Ok(route)
}
pub(super) fn managed(m: &runs::ModelConnection, protocol: &str) -> Result<TextRoute> {
    local_route(m, protocol, false)
}

// Only an explicitly selected saved conversation may use the local Coder
// weight. Never advertise it to temporary chat, attachments or agent tasks.
pub(super) fn studio(m: &runs::ModelConnection, protocol: &str) -> Result<TextRoute> {
    local_route(m, protocol, true)
}

fn text_capability(alias: &str, sha: &str, context: u32, saved: bool) -> Result<bool> {
    let coder = alias == "orange-local-qwen-coder-v1";
    if coder != (sha == crate::service::CODER_SHA) || (coder && context != 4096) {
        return Err(stale());
    }
    if coder && !saved {
        return Err(failure("MODEL_CAPABILITY_UNAVAILABLE"));
    }
    Ok(!coder)
}

fn local_route(m: &runs::ModelConnection, protocol: &str, saved: bool) -> Result<TextRoute> {
    if !matches!(protocol, CHAT | RESPONSES) {
        return Err(invalid());
    }
    let identity = m.identity.as_ref().ok_or_else(stale)?;
    if identity.connection_id().ok().as_ref() != Some(&m.view.model_id)
        || identity.alias != m.view.display_name
        || identity.context_tokens != m.view.context_tokens
    {
        return Err(stale());
    }
    let permits_references = text_capability(
        &identity.alias,
        &identity.model_sha256,
        identity.context_tokens,
        saved,
    )?;
    pin(TextRoute {
        id: String::new(),
        location: "managed".into(),
        protocol: protocol.into(),
        model: identity.alias.clone(),
        backend: "llama.cpp".into(),
        endpoint: "private-ipc".into(),
        identity: m.view.model_id.clone(),
        context_tokens: Some(identity.context_tokens),
        max_output: MAX,
        needs_approval: false,
        permits_references,
    })
}

#[test]
fn studio_coder_is_text_only_and_bound_to_the_approved_weight() {
    let coder = "orange-local-qwen-coder-v1";
    let general = "orange-local-qwen-v1";
    let sha = crate::service::CODER_SHA;
    assert!(!text_capability(coder, sha, 4096, true).expect("studio"));
    assert!(text_capability(general, &"a".repeat(64), 4096, true).expect("general"));
    assert!(text_capability(coder, sha, 4096, false).is_err());
    assert!(text_capability(general, sha, 4096, true).is_err());
    assert!(text_capability(coder, &"a".repeat(64), 4096, true).is_err());
    assert!(text_capability(coder, sha, 8192, true).is_err());
}

pub(crate) async fn routes(handle: String) -> Result<Vec<TextRoute>> {
    let local = handle.clone();
    let mut result = crate::actor::call(handle.clone(), move |r, _| {
        let h = r.current(&local)?;
        let mut out = vec![];
        if let Ok(model) = local_txt::model(h)
            && model.view.display_name != "orange-local-qwen-coder-v1"
        {
            for protocol in [CHAT, RESPONSES] {
                out.push(managed(model, protocol)?);
            }
        }
        Ok(out)
    })
    .await?;
    for peer in owned_node::devices(handle)
        .await?
        .into_iter()
        .filter(|d| d.state == "ready")
    {
        result.push(pin(TextRoute {
            id: String::new(),
            location: "paired".into(),
            protocol: "orange-owned-text-v1".into(),
            model: peer.model_sha256,
            backend: peer.backend,
            endpoint: peer.endpoint,
            identity: peer.device,
            context_tokens: Some(4096),
            max_output: MAX,
            needs_approval: true,
            permits_references: false,
        })?);
    }
    Ok(result)
}

#[derive(Default)]
pub(super) struct Registry {
    nonce: Option<String>,
    available: Vec<Loopback>,
    external: Option<external::Binding>,
    pending: Option<Pending>,
}
#[derive(Clone)]
struct Loopback {
    route: TextRoute,
    port: u16,
}
#[derive(Clone)]
pub(super) struct ExternalWork {
    pub input_bytes: usize,
    pub record: String,
    pub revision: String,
    pub goal: bool,
    pub model: String,
    pub selection: crate::api::studio::StudioContext,
}
pub(super) fn external_model(s: &str) -> bool {
    s.strip_prefix("https:")
        .and_then(|x| x.split_once(':'))
        .is_some_and(|(p, r)| Uuid::parse_str(p).is_ok() && orange_protocol::valid_digest(r))
}
struct Pending {
    work: Option<ExternalWork>,
    external: Option<external::Binding>,
    view: LoopbackReview,
    issued: Instant,
    port: u16,
}

pub(crate) async fn discover(
    handle: String,
    port: u16,
    protocol: String,
) -> Result<Vec<TextRoute>> {
    loopback::validate(port, &protocol)?;
    let token = Uuid::new_v4().to_string();
    let (key, id) = (handle.clone(), token.clone());
    crate::actor::call(handle.clone(), move |r, _| {
        r.current(&key)?.routes = Registry {
            nonce: Some(id),
            ..Registry::default()
        };
        Ok(())
    })
    .await?;
    let routes = loopback::models(port, &protocol).await?;
    crate::actor::call(handle.clone(), move |r, _| {
        let registry = &mut r.current(&handle)?.routes;
        if registry.nonce.as_ref() != Some(&token) {
            return Err(stale());
        }
        registry.available = routes
            .iter()
            .map(|v| Loopback {
                route: v.clone(),
                port,
            })
            .collect();
        Ok(routes)
    })
    .await
}

impl Registry {
    fn preview(&mut self, id: String, question: String, limit: u32) -> Result<LoopbackReview> {
        self.pending = None;
        self.preview_limited(id, question, limit, 3000)
    }
    fn preview_limited(
        &mut self,
        id: String,
        question: String,
        limit: u32,
        max_bytes: usize,
    ) -> Result<LoopbackReview> {
        self.pending = None;
        if question.trim().is_empty() || question.len() > max_bytes || question.contains('\0') {
            return Err(invalid());
        }
        allow_outbound(&question)?;
        let item = self
            .available
            .iter()
            .find(|r| r.route.id == id)
            .ok_or_else(stale)?;
        limits::route(&item.route, limit)?;
        let mut view = LoopbackReview {
            route: item.route.clone(),
            request_id: Uuid::new_v4().to_string(),
            question,
            output_limit: limit,
            expires_unix: (runs::now()? + TTL).to_string(),
            digest: String::new(),
        };
        view.digest = orange_protocol::request_digest(
            if self.external.is_some() {
                "orange-https-text-v1"
            } else {
                "orange-loopback-text-v1"
            },
            &(
                &view.route,
                &view.request_id,
                &view.question,
                limit,
                &view.expires_unix,
            ),
        )
        .map_err(|_| invalid())?;
        self.pending = Some(Pending {
            work: None,
            external: self.external.clone(),
            view: view.clone(),
            port: item.port,
            issued: Instant::now(),
        });
        Ok(view)
    }
    fn take(&mut self, id: &str, proof: &str) -> Result<Pending> {
        if self
            .pending
            .as_ref()
            .is_none_or(|p| p.view.request_id != id)
        {
            return Err(stale());
        }
        let p = self.pending.take().ok_or_else(stale)?;
        if p.view.digest != proof
            || p.issued.elapsed() >= Duration::from_secs(TTL as u64)
            || p.view.expires_unix.parse::<i64>().map_err(|_| invalid())? <= runs::now()?
        {
            return Err(stale());
        }
        Ok(p)
    }
}
pub(crate) async fn review(
    handle: String,
    id: String,
    text: String,
    limit: u32,
) -> Result<LoopbackReview> {
    crate::actor::call(handle.clone(), move |r, _| {
        r.current(&handle)?.routes.preview(id, text, limit)
    })
    .await
}

pub(crate) async fn discard(handle: String, id: String) -> Result<()> {
    crate::actor::call(handle.clone(), move |r, _| {
        let pending = &mut r.current(&handle)?.routes.pending;
        if pending.as_ref().is_some_and(|p| p.view.request_id == id) {
            *pending = None;
        }
        let state = r.signals.lock().map_err(|_| failure("HOST_INTERNAL"))?;
        if let Some((key, stop)) = &state.loopback
            && key == &id
        {
            stop.send_replace(true);
        }
        Ok(())
    })
    .await
}

pub(crate) async fn confirm(handle: String, id: String, proof: String) -> Result<TextReceipt> {
    send_reviewed(handle, id, proof, None).await
}

pub(crate) async fn bind_saved_model(
    handle: String,
    provider: String,
    route: TextRoute,
    key: String,
) -> Result<()> {
    let binding = external::Binding::saved(&route, &provider, &key)?;
    crate::actor::call(handle.clone(), move |r, _| {
        r.current(&handle)?.routes = Registry {
            external: Some(binding),
            available: vec![Loopback { route, port: 443 }],
            ..Registry::default()
        };
        Ok(())
    })
    .await
}

pub(crate) async fn discover_external(
    handle: String,
    origin: String,
    protocol: String,
    key: String,
) -> Result<Vec<TextRoute>> {
    let binding = external::Binding::new(&origin, &protocol, &key)?;
    let nonce = Uuid::new_v4().to_string();
    let (owner, ticket) = (handle.clone(), nonce.clone());
    crate::actor::call(handle.clone(), move |registry, _| {
        registry.current(&owner)?.routes = Registry {
            nonce: Some(ticket),
            ..Registry::default()
        };
        Ok(())
    })
    .await?;
    let routes = binding.models(&key).await?;
    crate::actor::call(handle.clone(), move |registry, _| {
        let state = &mut registry.current(&handle)?.routes;
        if state.nonce.as_deref() != Some(&nonce) {
            return Err(stale());
        }
        state.available = routes
            .iter()
            .map(|v| Loopback {
                route: v.clone(),
                port: 443,
            })
            .collect();
        state.external = Some(binding);
        Ok(routes)
    })
    .await
}
pub(crate) async fn send_reviewed(
    handle: String,
    id: String,
    proof: String,
    credential: Option<(String, String)>,
) -> Result<TextReceipt> {
    submit_review(handle, id, proof, credential, false).await
}

pub(crate) async fn review_work(
    handle: String,
    route_id: String,
    provider: String,
    record: String,
    revision: String,
    goal: bool,
    selection: crate::api::studio::StudioContext,
) -> Result<LoopbackReview> {
    let model = format!("https:{provider}:{route_id}");
    if !external_model(&model)
        || goal && (!selection.ordinals.is_empty() || selection.output_limit > 8192)
    {
        return Err(invalid());
    }
    let route_snapshot = if goal {
        None
    } else {
        let selected = route_id.clone();
        let h = handle.clone();
        Some(
            crate::actor::call(handle.clone(), move |r, _| {
                r.current(&h)?
                    .routes
                    .available
                    .iter()
                    .find(|e| e.route.id == selected && e.route.location == "https")
                    .map(|e| e.route.clone())
                    .ok_or_else(stale)
            })
            .await?,
        )
    };
    let work = ExternalWork {
        input_bytes: route_snapshot
            .as_ref()
            .map_or(3000, |r| limits::input_allowance(r, selection.output_limit)),
        record,
        revision,
        goal,
        model,
        selection,
    };
    let text = if goal {
        super::goals::external_prompt(handle.clone(), work.clone()).await?
    } else {
        super::studio::external_prompt(handle.clone(), work.clone()).await?
    };
    crate::actor::call(handle.clone(), move |r, _| {
        let reg = &mut r.current(&handle)?.routes;
        if reg.external.is_none() {
            return Err(stale());
        }
        let mut view = if let Some(expected) = route_snapshot {
            if !reg.available.iter().any(|e| e.route == expected) {
                return Err(stale());
            }
            // JSON escaping may expand a UTF-8 byte to six wire bytes.
            reg.preview_limited(
                route_id,
                text,
                work.selection.output_limit,
                limits::CHAT_INPUT * 6 + 8192,
            )?
        } else {
            reg.preview(route_id, text, work.selection.output_limit)?
        };
        let p = reg.pending.as_mut().ok_or_else(stale)?;
        if view.route.protocol != work.selection.protocol || view.route.location != "https" {
            reg.pending = None;
            return Err(stale());
        }
        view.digest = orange_protocol::request_digest(
            "external-work-v1",
            &(
                &view.digest,
                &work.model,
                &work.record,
                &work.revision,
                goal,
                &work.selection,
            ),
        )
        .map_err(|_| invalid())?;
        p.view.digest = view.digest.clone();
        p.work = Some(work);
        Ok(view)
    })
    .await
}

pub(crate) async fn submit_review(
    handle: String,
    id: String,
    proof: String,
    credential: Option<(String, String)>,
    saved: bool,
) -> Result<TextReceipt> {
    let (host, request) = (handle.clone(), id.clone());
    let (pending, mut cancellation) = crate::actor::call(handle.clone(), move |r, _| {
        let pending = r.current(&host)?.routes.take(&request, &proof)?;
        if pending.work.is_some() != saved {
            return Err(stale());
        }
        let mut state = r.signals.lock().map_err(|_| failure("HOST_INTERNAL"))?;
        if state
            .loopback
            .as_ref()
            .is_some_and(|(_, tx)| tx.receiver_count() > 0)
        {
            return Err(failure("ROUTE_BUSY"));
        }
        let (tx, rx) = watch::channel(false);
        state.loopback = Some((request, tx));
        Ok((pending, rx))
    })
    .await?;
    let submit = async {
        allow_outbound(&pending.view.question)?;
        match (&pending.external, credential) {
            (None, None) => loopback::send(&pending).await,
            (Some(link), Some((origin, key))) if link.origin() == origin => {
                link.send(&pending, &key, &handle).await
            }
            _ => Err(stale()),
        }
    };
    let answer = tokio::select! {
        biased;
        _=cancellation.changed()=>Err(failure("CHAT_CANCELLED")),
        value=submit=>value
    };
    crate::actor::call(handle.clone(), move |r, _| {
        let _ = r.current(&handle)?;
        let mut state = r.signals.lock().map_err(|_| failure("HOST_INTERNAL"))?;
        if let Some((key, tx)) = &state.loopback
            && key == &id
        {
            let cancelled = *tx.borrow();
            state.loopback = None;
            state.live_external = None;
            if !cancelled {
                return answer;
            }
        }
        Err(failure("CHAT_CANCELLED"))
    })
    .await
}

// No bearer credentials, peer details, approval tokens, project paths or
// order controls are visible to Codex. Native authorization stays downstream.
pub(super) async fn deferred(handle: &str, text: &str, limit: usize) -> Result<String> {
    deferred_with_scope(handle, text, limit, None).await
}

pub(super) async fn deferred_with_scope(
    handle: &str,
    text: &str,
    limit: usize,
    project: Option<orange_agent_adapter::ProjectRead>,
) -> Result<String> {
    use orange_agent_adapter::{AdapterError, Engine};
    if text.trim().is_empty() || text.len() > limit || text.contains('\0') {
        return Err(failure("CHAT_LIMIT"));
    }
    allow_outbound(text)?;
    let h = handle.to_owned();
    crate::actor::call(h.clone(), move |registry, _| {
        registry.current(&h)?;
        Ok(())
    })
    .await?;
    static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(1);
    let _lease = SLOTS.try_acquire().map_err(|_| failure("ROUTE_BUSY"))?;
    let issued = match project {
        Some(scope) => orange_agent_adapter::project_handoff(text, scope).await,
        None => Engine::Codex.deferred_text(text).await,
    }
    .map_err(|error| match error {
        AdapterError::Unavailable => failure("CODEX_UNAVAILABLE"),
        _ => failure("CODEX_UNCONFIRMED"),
    })?;
    if issued != text {
        return Err(protocol_error());
    }
    Ok(issued)
}

pub(crate) async fn codex_device(
    handle: String,
    peer: String,
    text: String,
    limit: u32,
) -> Result<crate::api::owned_node::OwnedReview> {
    budget(limit)?;
    let request = deferred(&handle, &text, 3000).await?;
    owned_node::review_limited(handle, peer, request, limit).await
}

use crate::api::personal_order::{OrderDraft, OrderOffer};
fn check_deferred_order(draft: &OrderDraft) -> Result<()> {
    if draft.consent_to_upload
        || draft.selection_id.is_some()
        || draft.extension_transfer.is_some()
        || !matches!(draft.network_scope.as_deref(), Some("public" | "friends"))
        || !(1..=4096).contains(&draft.output_limit)
    {
        return Err(invalid());
    }
    Ok(())
}
pub(crate) async fn codex_shared(
    handle: String,
    reference: String,
    mut draft: OrderDraft,
) -> Result<Vec<OrderOffer>> {
    check_deferred_order(&draft)?;
    draft.prompt = deferred(&handle, &draft.prompt, 8192).await?;
    super::personal_order::discover(handle, reference, draft).await
}

#[cfg(test)]
mod deferred_tests {
    use super::*;
    #[test]
    fn offers_cannot_be_turned_into_upload_or_extension_consent() {
        let mut draft = OrderDraft {
            additional_regions: None,
            preference: None,
            network_scope: Some("public".into()),
            extension_transfer: None,
            selection_id: None,
            user_id: "u".into(),
            owner_id: "o".into(),
            budget_id: "b".into(),
            model_version: "model".into(),
            model_sha256: "a".repeat(64),
            region: "local".into(),
            prompt: "question".into(),
            output_limit: 256,
            ceiling: "10".into(),
            consent_to_upload: false,
        };
        assert!(check_deferred_order(&draft).is_ok());
        draft.network_scope = None;
        assert!(check_deferred_order(&draft).is_err());
        draft.network_scope = Some("friends".into());
        assert!(check_deferred_order(&draft).is_ok());
        draft.consent_to_upload = true;
        assert!(check_deferred_order(&draft).is_err());
        draft.consent_to_upload = false;
        draft.extension_transfer = Some("tool".into());
        assert!(check_deferred_order(&draft).is_err());
        draft.extension_transfer = None;
        draft.selection_id = Some("prior".into());
        assert!(check_deferred_order(&draft).is_err());
    }
}

#[cfg(test)]
#[test]
fn shared_outbound_policy_recognizes_selected_text_and_wrapped_data() {
    let examples: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../config/personal-text-privacy.json"
    ))
    .unwrap();
    for (category, blocked) in [("local", true), ("ordinary", false)] {
        for example in examples[category].as_array().unwrap() {
            let value = example.as_str().unwrap();
            for text in [value.to_owned(), serde_json::to_string(&[value]).unwrap()] {
                assert_eq!(requires_local(&text), blocked, "{text}");
                if blocked {
                    assert_eq!(allow_outbound(&text).unwrap_err().code, "TEXT_LOCAL_ONLY");
                }
            }
        }
    }
}

#[cfg(test)]
mod saved_provider_tests {
    use super::*;
    use crate::{
        api::studio::{StudioContext, StudioPreferences},
        host::{goals, studio},
    };
    fn sample(work: &ExternalWork, text: String) -> (LoopbackReview, TextReceipt) {
        let mut catalog = loopback::catalog_for(
            "https://api.example.org",
            "https",
            CHAT,
            json!({"data":[{"id":"test"}]}),
        )
        .unwrap();
        let route = catalog.pop().unwrap();
        assert!(work.model.ends_with(&route.id));
        let id = Uuid::new_v4().to_string();
        (
            LoopbackReview {
                route: route.clone(),
                request_id: id.clone(),
                question: text,
                output_limit: 256,
                expires_unix: "4102444800".into(),
                digest: "test".into(),
            },
            TextReceipt {
                route,
                request_id: id,
                text: "approved output".into(),
                output_limit: 256,
                input_tokens: None,
                output_tokens: None,
                elapsed_ms: 3,
            },
        )
    }

    #[test]
    fn aggregated_external_catalog_keeps_local_bound_and_rejects_excess() {
        let body =
            |n| json!({"data":(0..n).map(|i|json!({"id":format!("m-{i}")})).collect::<Vec<_>>()});
        assert_eq!(
            loopback::catalog_for("https://example.org", "https", CHAT, body(145))
                .unwrap()
                .len(),
            145
        );
        assert!(
            loopback::catalog_for("http://127.0.0.1:9000", "loopback", CHAT, body(145)).is_err()
        );
        assert!(loopback::catalog_for("https://example.org", "https", CHAT, body(1025)).is_err());
    }
    #[tokio::test]
    async fn saved_route_binds_history_revision_and_goal_without_network() {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        let h = crate::api::host::initialize_host(dir.path().to_str().unwrap().into())
            .unwrap()
            .handle;
        let scope = studio::provider_scope(h.clone()).await.unwrap();
        assert_eq!(scope, studio::provider_scope(h.clone()).await.unwrap());
        let route = loopback::catalog_for(
            "https://api.example.org",
            "https",
            CHAT,
            json!({"data":[{"id":"test"}]}),
        )
        .unwrap()
        .pop()
        .unwrap();
        let provider = Uuid::new_v4().to_string();
        let model = format!("https:{provider}:{}", route.id);
        let prefs = StudioPreferences {
            device: None,
            local_profile: model.clone(),
            protocol: CHAT.into(),
            output_limit: 256,
            recent_device: true,
        };
        let room = studio::editor::checkpoint(
            h.clone(),
            "personal".into(),
            None,
            None,
            "first".into(),
            prefs.clone(),
        )
        .await
        .unwrap();
        let mut work = ExternalWork {
            input_bytes: 16384,
            record: room.head.id,
            revision: room.head.revision,
            goal: false,
            model,
            selection: StudioContext {
                ordinals: vec![],
                protocol: CHAT.into(),
                output_limit: 256,
            },
        };
        let text = studio::external_prompt(h.clone(), work.clone())
            .await
            .unwrap();
        assert_eq!(text, "first");
        let (preview, receipt) = sample(&work, text);
        let mut wrong = preview.clone();
        wrong.question = "different".into();
        assert!(
            studio::reserve_external(h.clone(), work.clone(), wrong)
                .await
                .is_err()
        );
        let rev = studio::reserve_external(h.clone(), work.clone(), preview.clone())
            .await
            .unwrap();
        assert!(
            studio::reserve_external(h.clone(), work.clone(), preview)
                .await
                .is_err()
        );
        studio::finish_external(h.clone(), work.clone(), rev.clone(), receipt.clone())
            .await
            .unwrap();
        assert!(
            studio::finish_external(h.clone(), work.clone(), rev, receipt)
                .await
                .is_err()
        );
        let first = studio::open(h.clone(), work.record.clone()).await.unwrap();
        assert_eq!(first.turns.len(), 1);
        let second = studio::editor::checkpoint(
            h.clone(),
            "personal".into(),
            Some(work.record.clone()),
            Some(first.head.revision),
            "second".into(),
            prefs.clone(),
        )
        .await
        .unwrap();
        work.selection.ordinals = vec![1];
        work.revision = second.head.revision;
        assert!(
            studio::external_prompt(h.clone(), work.clone())
                .await
                .unwrap()
                .contains("approved output")
        );
        let mut other = prefs.clone();
        other.local_profile = format!("https:{}:{}", Uuid::new_v4(), route.id);
        let third = studio::editor::checkpoint(
            h.clone(),
            "personal".into(),
            Some(work.record.clone()),
            Some(work.revision),
            "third".into(),
            other.clone(),
        )
        .await
        .unwrap();
        work.revision = third.head.revision;
        let original = work.model.clone();
        work.model = other.local_profile;
        assert!(
            studio::external_prompt(h.clone(), work.clone())
                .await
                .is_err()
        );

        let g = goals::create(h.clone(), "write report".into(), String::new())
            .await
            .unwrap();
        let g = goals::edit(
            h.clone(),
            g.id,
            g.revision,
            "draft".into(),
            Some(vec!["draft".into()]),
        )
        .await
        .unwrap();
        work.goal = true;
        work.record = g.id;
        work.revision = g.revision;
        work.model = original;
        work.selection.ordinals.clear();
        let payload = goals::external_prompt(h.clone(), work.clone())
            .await
            .unwrap();
        let (preview, receipt) = sample(&work, payload);
        let rev = goals::reserve_external(h.clone(), work.clone(), preview.clone())
            .await
            .unwrap();
        assert!(
            goals::reserve_external(h.clone(), work.clone(), preview)
                .await
                .is_err()
        );
        goals::finish_external(h.clone(), work.clone(), rev, receipt)
            .await
            .unwrap();
        assert_eq!(
            goals::load(h.clone(), work.record).await.unwrap().outputs,
            ["approved output"]
        );
        crate::api::host::close_host(h).unwrap();
    }
}
