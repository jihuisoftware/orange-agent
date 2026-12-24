//! One authenticated, loopback-only Responses request per isolated turn.
//! Never forward Codex's tool catalogue, environment, instructions or
//! credentials. Orange has already bound the exact text and model.
use crate::{AdapterError, Candidate, Result};
use axum::{
    Json, Router, extract::DefaultBodyLimit, http::StatusCode, response::IntoResponse,
    routing::post,
};
use orange_protocol::model::ResponseCandidate;
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};
use tokio::{net::TcpListener, sync::oneshot};
use uuid::Uuid;

pub(crate) const MODEL: &str = "orange-local";
struct Request {
    question: String,
    reply: oneshot::Sender<String>,
}

pub(crate) struct Gateway {
    pub url: String,
    listener: TcpListener,
    app: Router,
    request: oneshot::Receiver<Request>,
}

fn matches(v: &Value, question: &str) -> bool {
    let Some(last) = v["input"].as_array().and_then(|items| items.last()) else {
        return false;
    };
    let Some(content) = last["content"].as_array() else {
        return false;
    };
    v["model"] == MODEL
        && v["stream"] == true
        && last["role"] == "user"
        && last["type"] == "message"
        && content.len() == 1
        && content[0]["type"] == "input_text"
        && content[0]["text"] == question
}

fn stream(text: &str) -> String {
    // Only a completed, tool-free local answer can become an SSE stream.
    let mut item = json!({"type":"message","id":"msg_orange","role":"assistant","content":[]});
    let start = item.clone();
    item["content"] = json!([{"type":"output_text","text":text,"annotations":[]}]);
    let events = [
        json!({"type":"response.created","response":{"id":"resp_orange","status":"in_progress"}}),
        json!({"type":"response.output_item.added","output_index":0,"item":start}),
        json!({"type":"response.output_text.delta","item_id":"msg_orange","output_index":0,"content_index":0,"delta":text}),
        json!({"type":"response.output_item.done","output_index":0,"item":item}),
        json!({"type":"response.completed","response":{"id":"resp_orange","status":"completed","output":[item]}}),
    ];
    events
        .into_iter()
        .map(|v| format!("event: {}\ndata: {v}\n\n", v["type"].as_str().unwrap_or("")))
        .collect()
}

impl Gateway {
    pub async fn bind(question: &str) -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|_| AdapterError::Unavailable)?;
        let addr = listener
            .local_addr()
            .map_err(|_| AdapterError::Unavailable)?;
        let path = format!("/{}/v1", Uuid::new_v4().simple());
        let (tx, request) = oneshot::channel::<Request>();
        let send = Arc::new(Mutex::new(Some(tx)));
        let text = Arc::<str>::from(question);
        let app = Router::new()
            .route(
                &format!("{path}/responses"),
                post(move |Json(body): Json<Value>| {
                    let send = send.clone();
                    let text = text.clone();
                    async move {
                        if !matches(&body, &text) {
                            return Err(StatusCode::BAD_REQUEST);
                        }
                        let (tx, rx) = oneshot::channel();
                        let slot = send
                            .lock()
                            .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
                            .take()
                            .ok_or(StatusCode::CONFLICT)?;
                        let question = body["input"]
                            .as_array()
                            .and_then(|a| a.last())
                            .and_then(|v| v["content"][0]["text"].as_str())
                            .ok_or(StatusCode::BAD_REQUEST)?
                            .to_owned();
                        slot.send(Request {
                            question,
                            reply: tx,
                        })
                        .map_err(|_| StatusCode::GONE)?;
                        let answer = rx.await.map_err(|_| StatusCode::BAD_GATEWAY)?;
                        Ok::<_, StatusCode>(
                            (
                                [
                                    ("content-type", "text/event-stream"),
                                    ("cache-control", "no-store"),
                                ],
                                stream(&answer),
                            )
                                .into_response(),
                        )
                    }
                }),
            )
            .layer(DefaultBodyLimit::max(512 * 1024));
        Ok(Self {
            url: format!("http://{addr}{path}"),
            listener,
            app,
            request,
        })
    }

    // Deferred providers issue an approval/quote, not a synchronous model
    // reply. Detach the verified prompt only. The app-server stream is closed
    // without a synthetic message and no remote side effect has happened yet.
    pub async fn handoff(self, protocol: impl Future<Output = Result<String>>) -> Result<String> {
        tokio::select! {
            biased;
            _=axum::serve(self.listener,self.app).into_future()=>Err(AdapterError::Disconnected),
            _=protocol=>Err(AdapterError::Protocol),
            event=self.request => Ok(event.map_err(|_|AdapterError::Disconnected)?.question),
        }
    }

    pub async fn exchange(
        self,
        model: impl Future<Output = Candidate>,
        protocol: impl Future<Output = Result<String>>,
    ) -> Result<ResponseCandidate> {
        let serve = axum::serve(self.listener, self.app).into_future();
        let generate = async {
            let reply = self
                .request
                .await
                .map_err(|_| AdapterError::Disconnected)?
                .reply;
            let result = model.await.map_err(AdapterError::Model)?;
            if result.finish_reason != "stop"
                || result.text.trim().is_empty()
                || result.text.len() > 16384
                || !result.tool_calls.is_empty()
                || result.text.contains('\0')
            {
                return Err(AdapterError::Protocol);
            }
            reply
                .send(result.text.clone())
                .map_err(|_| AdapterError::Disconnected)?;
            Ok(result)
        };
        // The listener belongs to this future; cancellation drops it, the
        // sole in-flight generation and the transport together.
        let mut candidate = None;
        tokio::pin!(serve, generate, protocol);
        loop {
            tokio::select! {
                _=&mut serve=>return Err(AdapterError::Disconnected),
                r=&mut generate, if candidate.is_none()=>candidate=Some(r?),
                end=&mut protocol=>{
                    let text=end?;
                    return candidate.filter(|c| c.text==text).ok_or(AdapterError::Protocol);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validate_exact_question_and_escape_frames() {
        let mut input = json!({"stream":true,"model":MODEL,"input":[{"role":"user","type":"message","content":[{"type":"input_text","text":"exact"}]}]});
        assert!(matches(&input, "exact"));
        assert!(!matches(&input, "other"));
        input["input"][0]["content"][0]["type"] = json!("input_image");
        assert!(!matches(&input, "exact"));
        assert_eq!(
            stream("a\n\nevent: other\n")
                .lines()
                .filter(|s| s.starts_with("event: "))
                .count(),
            5
        );
    }
}
