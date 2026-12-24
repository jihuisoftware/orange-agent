//! One-turn MCP service. Only the caller's approved UTF-8 snapshots exist
//! here. Neither the tool arguments nor the results carry a filesystem path.
use crate::{AdapterError as Error, Result, codex::Session};
use axum::{
    Json, Router,
    extract::DefaultBodyLimit,
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::post,
};
use serde_json::{Value, json};
use std::{
    pin::Pin,
    sync::{Arc, Weak},
};
use tokio::{net::TcpListener, sync::Mutex};
use uuid::Uuid;

const SEARCH: &str = "search_selected";
const READ: &str = "read_selected";
const NAME: &str = "orange_project";
type Check = Box<dyn Fn() -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

/// A single literal search followed by one read per matching excerpt.
/// The grant and original file digests must still be valid on every call.
pub struct ProjectRead {
    term: String,
    excerpts: Vec<String>,
    check: Check,
}

impl ProjectRead {
    pub fn new<F, Fut>(term: String, excerpts: Vec<String>, check: F) -> Result<Self>
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = bool> + Send + 'static,
    {
        if term.is_empty()
            || term.trim() != term
            || term.len() > 128
            || term.chars().any(char::is_control)
            || !(1..=6).contains(&excerpts.len())
            || excerpts
                .iter()
                .any(|text| text.trim().is_empty() || text.contains('\0') || text.len() > 3000)
            || excerpts.iter().map(String::len).sum::<usize>() > 3000
        {
            return Err(Error::Invalid);
        }
        Ok(Self {
            term,
            excerpts,
            check: Box::new(move || Box::pin(check())),
        })
    }
    fn hits(&self) -> Vec<usize> {
        self.excerpts
            .iter()
            .enumerate()
            .filter_map(|(i, text)| text.contains(&self.term).then_some(i + 1))
            .collect()
    }
}

#[derive(Default)]
struct Progress {
    thread: Option<String>,
    next: usize,
}
struct Access {
    snapshot: ProjectRead,
    progress: Mutex<Progress>,
    bearer: String,
}

impl Access {
    async fn invoke(&self, params: &Value) -> Result<Value> {
        let mut cursor = self.progress.lock().await;
        let thread = cursor.thread.as_ref().ok_or(Error::Protocol)?;
        if params["_meta"]["threadId"] != *thread {
            return Err(Error::Protocol);
        }
        let hits = self.snapshot.hits();
        let result = if cursor.next == 0 {
            if params["name"] != SEARCH || params["arguments"] != json!({"term":self.snapshot.term})
            {
                return Err(Error::Protocol);
            }
            json!({"hits":hits})
        } else {
            let index = *hits.get(cursor.next - 1).ok_or(Error::Protocol)?;
            if params["name"] != READ || params["arguments"] != json!({"index":index}) {
                return Err(Error::Protocol);
            }
            json!({"index":index,"text":self.snapshot.excerpts[index-1]})
        };
        if !(self.snapshot.check)().await {
            return Err(Error::Cancelled);
        }
        cursor.next += 1;
        Ok(json!({"content":[{"type":"text","text":result.to_string()}],"isError":false}))
    }
}

fn tools() -> Value {
    let make = |name: &str, desc: &str, key: &str, arg: Value| {
        json!({
            "name":name,"description":desc,"annotations":{"readOnlyHint":true,"openWorldHint":false},
            "inputSchema":{"type":"object","properties":{(key):arg},"required":[key],"additionalProperties":false}
        })
    };
    json!({"tools":[
        make(SEARCH,"Find the approved literal in selected excerpts.","term",json!({"type":"string","maxLength":128})),
        make(READ,"Read one matching excerpt by its one-based index.","index",json!({"type":"integer","minimum":1,"maximum":6}))
    ]})
}

async fn rpc(access: Weak<Access>, headers: HeaderMap, body: Value) -> Response {
    let Some(access) = access.upgrade() else {
        return StatusCode::GONE.into_response();
    };
    if headers
        .get("authorization")
        .and_then(|h| h.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer "))
        != Some(access.bearer.as_str())
        || headers.contains_key("origin")
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    if body["jsonrpc"] != "2.0" {
        return StatusCode::BAD_REQUEST.into_response();
    }
    if body["method"] == "notifications/initialized" && body.get("id").is_none() {
        return StatusCode::ACCEPTED.into_response();
    }
    let id = &body["id"];
    if !id.is_string() && !id.is_number() {
        return StatusCode::BAD_REQUEST.into_response();
    }
    let result = match body["method"].as_str() {
        Some("initialize") => Some(
            json!({"protocolVersion":"2025-06-18","capabilities":{"tools":{}},
            "serverInfo":{"name":NAME,"version":env!("CARGO_PKG_VERSION")}}),
        ),
        Some("tools/list") => Some(tools()),
        Some("tools/call") => access.invoke(&body["params"]).await.ok(),
        Some("ping") => Some(json!({})),
        _ => None,
    };
    let frame = match result {
        Some(v) => json!({"jsonrpc":"2.0","id":id,"result":v}),
        None => {
            json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,"message":"Tool or scope unavailable"}})
        }
    };
    ([("cache-control", "no-store")], Json(frame)).into_response()
}

pub(crate) struct Server {
    pub url: String,
    access: Arc<Access>,
    listener: TcpListener,
    router: Router,
}
impl Server {
    pub async fn bind(snapshot: ProjectRead) -> Result<Self> {
        if !(snapshot.check)().await {
            return Err(Error::Cancelled);
        }
        let access = Arc::new(Access {
            snapshot,
            progress: Mutex::default(),
            bearer: Uuid::new_v4().simple().to_string(),
        });
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|_| Error::Unavailable)?;
        let addr = listener.local_addr().map_err(|_| Error::Unavailable)?;
        let path = format!("/{}/mcp", Uuid::new_v4().simple());
        let weak = Arc::downgrade(&access);
        let router = Router::new()
            .route(
                &path,
                post(move |headers: HeaderMap, Json(body): Json<Value>| {
                    rpc(weak.clone(), headers, body)
                }),
            )
            .layer(DefaultBodyLimit::max(16384));
        Ok(Self {
            url: format!("http://{addr}{path}"),
            access,
            listener,
            router,
        })
    }
    pub fn bearer(&self) -> &str {
        &self.access.bearer
    }
    pub async fn read(self, session: &mut Session) -> Result<Vec<String>> {
        let serve = axum::serve(self.listener, self.router).into_future();
        let access = self.access;
        let read = async {
            session.start_thread().await?;
            access.progress.lock().await.thread = session.thread.clone();
            let hits = access.snapshot.hits();
            let found = session
                .tool(10, SEARCH, json!({"term":access.snapshot.term}))
                .await?;
            if found != json!({"hits":hits}) {
                return Err(Error::Protocol);
            }
            if hits.is_empty() {
                return Err(Error::NoMatches);
            }
            let mut excerpts = Vec::new();
            for index in hits {
                let row = session
                    .tool(10 + index as u32, READ, json!({"index":index}))
                    .await?;
                if row != json!({"index":index,"text":access.snapshot.excerpts[index-1]}) {
                    return Err(Error::Protocol);
                }
                excerpts.push(row["text"].as_str().ok_or(Error::Protocol)?.to_owned());
            }
            if access.progress.lock().await.next != excerpts.len() + 1
                || !(access.snapshot.check)().await
            {
                return Err(Error::Cancelled);
            }
            Ok(excerpts)
        };
        tokio::select! {_ = serve=>Err(Error::Disconnected),result=read=>result}
    }
}

impl Session {
    async fn tool(&mut self, id: u32, tool: &str, args: Value) -> Result<Value> {
        let result = self
            .call(
                id,
                "mcpServer/tool/call",
                json!({
                    "threadId":self.thread,"server":NAME,"tool":tool,"arguments":args
                }),
            )
            .await?;
        let [item] = result["content"]
            .as_array()
            .ok_or(Error::Protocol)?
            .as_slice()
        else {
            return Err(Error::Protocol);
        };
        if result["isError"] != false || item["type"] != "text" {
            return Err(Error::Protocol);
        }
        serde_json::from_str(item["text"].as_str().ok_or(Error::Protocol)?)
            .map_err(|_| Error::Protocol)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    fn call(thread: &str, tool: &str, arguments: Value) -> Value {
        json!({"_meta":{"threadId":thread},"name":tool,"arguments":arguments})
    }
    fn scope(revoked: Arc<AtomicBool>) -> Access {
        Access {
            snapshot: ProjectRead::new(
                "alpha".into(),
                vec!["alpha".into(), "hidden".into(), "alpha2".into()],
                move || {
                    let ok = !revoked.load(Ordering::Acquire);
                    async move { ok }
                },
            )
            .expect("bounded"),
            progress: Mutex::new(Progress {
                thread: Some("bound".into()),
                next: 0,
            }),
            bearer: "turn".into(),
        }
    }
    #[tokio::test]
    async fn only_matching_slots_once_in_order() {
        let s = scope(Arc::new(AtomicBool::new(false)));
        let read = |i| call("bound", READ, json!({"index":i}));
        let search = call("bound", SEARCH, json!({"term":"alpha"}));
        assert!(s.invoke(&read(1)).await.is_err());
        for attempt in [
            call("wrong", SEARCH, json!({"term":"alpha"})),
            call("bound", SEARCH, json!({"term":"hidden"})),
            call("bound", SEARCH, json!({"term":"alpha","path":"../other"})),
            call("bound", "write", json!({"term":"alpha"})),
        ] {
            assert!(s.invoke(&attempt).await.is_err());
        }
        let list = s.invoke(&search).await.expect("matches only");
        assert_eq!(list["content"][0]["text"], r#"{"hits":[1,3]}"#);
        assert!(s.invoke(&search).await.is_err());
        assert!(s.invoke(&read(3)).await.is_err());
        assert!(s.invoke(&read(1)).await.is_ok());
        assert!(s.invoke(&read(1)).await.is_err());
        assert!(s.invoke(&read(2)).await.is_err());
        assert!(s.invoke(&read(3)).await.is_ok());
        assert!(s.invoke(&read(3)).await.is_err());
    }

    #[tokio::test]
    async fn revoke_between_search_and_read() {
        let revoked = Arc::new(AtomicBool::new(false));
        let s = scope(revoked.clone());
        s.invoke(&call("bound", SEARCH, json!({"term":"alpha"})))
            .await
            .expect("authorized search");
        revoked.store(true, Ordering::Release);
        assert!(matches!(
            s.invoke(&call("bound", READ, json!({"index":1}))).await,
            Err(Error::Cancelled)
        ));
    }

    #[tokio::test]
    async fn other_clients_and_expired_turns_get_no_content() {
        let access = Arc::new(scope(Arc::new(AtomicBool::new(false))));
        let turn = Arc::downgrade(&access);
        let body = json!({"id":1,"jsonrpc":"2.0","method":"tools/list"});
        let mut headers = HeaderMap::new();
        assert_eq!(
            rpc(turn.clone(), headers.clone(), body.clone())
                .await
                .status(),
            StatusCode::FORBIDDEN
        );
        headers.insert("authorization", "Bearer turn".parse().expect("test header"));
        headers.insert(
            "origin",
            "https://example.invalid".parse().expect("test origin"),
        );
        assert_eq!(
            rpc(turn.clone(), headers.clone(), body.clone())
                .await
                .status(),
            StatusCode::FORBIDDEN
        );
        headers.remove("origin");
        assert_eq!(
            rpc(turn.clone(), headers.clone(), body.clone())
                .await
                .status(),
            StatusCode::OK
        );
        drop(access);
        assert_eq!(rpc(turn, headers, body).await.status(), StatusCode::GONE);
    }

    #[test]
    fn constrain_limits() {
        for (term, texts) in [
            ("", vec!["ab".into()]),
            ("key", vec!["x".into(); 7]),
            ("key", vec!["a".repeat(3001)]),
            ("a\nb", vec!["a".into()]),
        ] {
            assert!(ProjectRead::new(term.into(), texts, || async { true }).is_err());
        }
    }
}
