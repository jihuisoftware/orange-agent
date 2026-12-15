use super::{BridgeError, failure, gateway, local_txt};
use crate::api::gateway::TextReceipt;
use orange_model_runtime::llama::LocalTextProtocol;
use orange_protocol::model::GatewayIssue;
use orange_protocol::model::{GenerateRequest, Message, Role};
use std::time::Duration;
use std::time::Instant;
use tokio::sync::watch;
use uuid::Uuid;

fn request(
    id: String,
    model: String,
    history: Vec<String>,
    question: String,
    context: u32,
    output_limit: u32,
) -> Result<GenerateRequest, BridgeError> {
    if history.len() > 16
        || !history.len().is_multiple_of(2)
        || history
            .iter()
            .chain([&question])
            .any(|s| s.trim().is_empty() || s.contains('\0'))
    {
        return Err(failure("CHAT_INVALID"));
    }
    let mut messages = vec![Message::plain(Role::System,
        "Answer the user directly. Use the previous conversation when relevant. You have no tools or file access.".into())];
    for (i, content) in history.into_iter().enumerate() {
        messages.push(Message::plain(
            if i % 2 == 0 {
                Role::User
            } else {
                Role::Assistant
            },
            content,
        ));
    }
    messages.push(Message::plain(Role::User, question));
    if messages.iter().map(|m| m.content.len() + 32).sum::<usize>() + 256 + output_limit as usize
        > context as usize
    {
        return Err(failure("CHAT_LIMIT"));
    }
    let request = GenerateRequest {
        invocation_id: id,
        model_version: model,
        messages,
        tools: vec![],
        max_output_tokens: output_limit,
    };
    request.validate().map_err(|_| failure("CHAT_INVALID"))?;
    Ok(request)
}

pub(crate) async fn prepare(handle: String) -> Result<String, BridgeError> {
    crate::actor::call(handle.clone(), move |r, _| {
        let _ = r.current(&handle)?;
        let id = Uuid::new_v4().to_string();
        let (tx, _) = watch::channel(false);
        r.signals.lock().map_err(|_| failure("HOST_INTERNAL"))?.chat = Some((id.clone(), tx));
        Ok(id)
    })
    .await
}

pub(crate) async fn answer(
    handle: String,
    id: String,
    model: String,
    history: Vec<String>,
    question: String,
) -> Result<String, BridgeError> {
    perform(handle, id, model, history, question, Delivery::Final).await
}

pub(super) enum Delivery {
    Final,
    Routed {
        protocol: String,
        limit: u32,
    },
    Saved {
        grant: Option<orange_agent_runtime::workspace::WorkspaceGrant>,
        protocol: String,
        limit: u32,
    },
    Attachment(orange_agent_runtime::workspace::WorkspaceGrant),
}

tokio::task_local! {
    static PREVIEW: (String, watch::Sender<String>);
}
pub(super) fn preview_sender(id: &str) -> Option<watch::Sender<String>> {
    PREVIEW
        .try_with(|(request, sender)| (request == id).then(|| sender.clone()))
        .ok()
        .flatten()
}

pub(super) async fn perform(
    handle: String,
    id: String,
    model: String,
    history: Vec<String>,
    question: String,
    delivery: Delivery,
) -> Result<String, BridgeError> {
    Ok(
        perform_report(handle, id, model, history, question, delivery)
            .await?
            .text,
    )
}

tokio::task_local! {
    static ROUTED_PROTOCOL: (String, LocalTextProtocol);
}
pub(super) fn selected_protocol(id: &str) -> Option<LocalTextProtocol> {
    ROUTED_PROTOCOL
        .try_with(|(request, mode)| (request == id).then_some(*mode))
        .ok()
        .flatten()
}
pub(crate) async fn routed(
    handle: String,
    id: String,
    model: String,
    protocol: String,
    limit: u32,
    history: Vec<String>,
    question: String,
) -> Result<TextReceipt, BridgeError> {
    perform_report(
        handle,
        id,
        model,
        history,
        question,
        Delivery::Routed { protocol, limit },
    )
    .await
}

pub(super) async fn perform_report(
    handle: String,
    id: String,
    model: String,
    history: Vec<String>,
    question: String,
    delivery: Delivery,
) -> Result<TextReceipt, BridgeError> {
    crate::actor::call(handle.clone(), move |r, rt| {
        let signals = r.signals.clone();
        let mut stop = {
            let state = signals.lock().map_err(|_| failure("HOST_INTERNAL"))?;
            let (_, sender) = state
                .chat
                .as_ref()
                .filter(|(expected, _)| expected == &id)
                .ok_or_else(|| failure("CHAT_STALE"))?;
            sender.subscribe()
        };
        let result = r.current(&handle).and_then(|host| {
            Invocation {
                id,
                model,
                history,
                question,
                delivery,
            }
            .run(host, rt, &signals, &mut stop)
        });
        let mut state = signals.lock().map_err(|_| failure("HOST_INTERNAL"))?;
        state.live_chat = None;
        state.chat = None;
        result
    })
    .await
}

struct Invocation {
    id: String,
    model: String,
    history: Vec<String>,
    question: String,
    delivery: Delivery,
}
impl Invocation {
    fn run(
        self,
        host: &super::Host,
        rt: &tokio::runtime::Runtime,
        signals: &std::sync::Mutex<crate::actor::Signals>,
        stop: &mut watch::Receiver<bool>,
    ) -> Result<TextReceipt, BridgeError> {
        let Self {
            id,
            model,
            history,
            question,
            delivery,
        } = self;
        let connection = local_txt::model(host)?;
        if connection.view.model_id != model {
            return Err(failure("CHAT_MODEL_CHANGED"));
        }
        let (protocol, limit) = match &delivery {
            Delivery::Routed { protocol, limit }
            | Delivery::Saved {
                protocol, limit, ..
            } => (protocol.as_str(), *limit),
            _ => (gateway::CHAT, 256),
        };
        gateway::budget(limit)?;
        let route = gateway::managed(connection, protocol)?;
        let mode = match protocol {
            gateway::CHAT => LocalTextProtocol::ChatCompletions,
            gateway::RESPONSES => LocalTextProtocol::Responses,
            _ => return Err(failure("ROUTE_INVALID")),
        };
        let input = request(
            id.clone(),
            model,
            history,
            question,
            connection.view.context_tokens,
            limit,
        )?;
        let grant = match &delivery {
            Delivery::Saved { grant: g, .. } => g.as_ref(),
            Delivery::Attachment(g) => Some(g),
            Delivery::Final | Delivery::Routed { .. } => None,
        };
        let revoked = || grant.is_some_and(|g| g.is_revoked());
        if *stop.borrow() || revoked() {
            return Err(failure("CHAT_CANCELLED"));
        }
        let live = if let Delivery::Saved { grant: g, .. } = &delivery {
            let (sender, receiver) = watch::channel(String::new());
            let preview = crate::actor::LiveChat {
                request: id.clone(),
                receiver,
                grant: g.clone(),
            };
            signals
                .lock()
                .map_err(|_| failure("HOST_INTERNAL"))?
                .live_chat = Some(preview);
            Some(sender)
        } else {
            None
        };
        let started = Instant::now();
        let response = rt.block_on(async {
            let cancel = stop.clone();
            let generate = async {
                let response = connection.gateway.generate_observed(&input, cancel);
                let routed = ROUTED_PROTOCOL.scope((id.clone(), mode), response);
                match live {
                    Some(sender) => PREVIEW.scope((id.clone(), sender), routed).await,
                    None => routed.await,
                }
            };
            let revoked_wait = async {
                while !revoked() {
                    tokio::time::sleep(Duration::from_millis(75)).await;
                }
            };
            let output = tokio::select! {
                biased;
                _ = stop.changed() => return Err(failure("CHAT_CANCELLED")),
                _ = revoked_wait, if grant.is_some() => return Err(failure("STUDIO_LOCKED")),
                result = tokio::time::timeout(Duration::from_secs(120), generate) => result,
            };
            output
                .map_err(|_| failure("CHAT_UNCONFIRMED"))?
                .map_err(|issue| {
                    failure(match issue {
                        GatewayIssue::Limit => "CHAT_LIMIT",
                        GatewayIssue::Cancelled => "CHAT_CANCELLED",
                        GatewayIssue::Protocol => "ROUTE_PROTOCOL",
                        GatewayIssue::RateLimited => "ROUTE_BUSY",
                        _ => "CHAT_UNCONFIRMED",
                    })
                })
        })?;
        if *stop.borrow() || revoked() {
            return Err(failure("CHAT_CANCELLED"));
        }
        if response.finish_reason != "stop"
            || !response.tool_calls.is_empty()
            || response.text.trim().is_empty()
            || response.text.len() > 16384
        {
            return Err(failure("CHAT_UNCONFIRMED"));
        }
        let usage = response.native_usage;
        if usage
            .as_ref()
            .is_some_and(|u| u.output_tokens > u64::from(limit))
        {
            return Err(failure("ROUTE_BUDGET"));
        }
        Ok(TextReceipt {
            route,
            request_id: id,
            text: response.text,
            output_limit: limit,
            elapsed_ms: started.elapsed().as_millis() as u32,
            input_tokens: usage
                .as_ref()
                .and_then(|u| u32::try_from(u.input_tokens).ok()),
            output_tokens: usage
                .as_ref()
                .and_then(|u| u32::try_from(u.output_tokens).ok()),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn make(h: Vec<String>, q: &str) -> Result<GenerateRequest, BridgeError> {
        request(
            Uuid::new_v4().to_string(),
            "orange-local-qwen-v1".into(),
            h,
            q.into(),
            4096,
            256,
        )
    }
    #[test]
    fn history_is_complete_pairs_and_never_tools() {
        let r = make(vec!["first".into(), "reply".into()], "follow-up").expect("valid");
        assert_eq!(r.messages.len(), 4);
        assert_eq!(r.messages[2].role, Role::Assistant);
        assert_eq!(r.messages[3].content, "follow-up");
        assert!(r.tools.is_empty());
        assert!(make(vec!["only".into()], "next").is_err());
        assert!(make(vec!["input".into(); 18], "next").is_err());
        assert!(make(vec![], "  ").is_err());
        assert!(make(vec![], &"橙".repeat(1300)).is_err());
    }
}
