use super::*;
use reqwest::{Client, RequestBuilder, Response, StatusCode, header};
use std::collections::BTreeSet;

pub(super) const VERSION: &str = "2025-11-25";
const SESSION: &str = "mcp-session-id";
const PROTOCOL: &str = "mcp-protocol-version";
const LIMIT: usize = 1536 * 1024;
fn protocol() -> BridgeError {
    failure("MCP_PROTOCOL")
}
fn offline() -> BridgeError {
    failure("MCP_OFFLINE")
}

fn response(value: Value, id: &str) -> Result<Option<Value>> {
    if value["jsonrpc"] != "2.0" {
        return Err(protocol());
    }
    if value.get("id").is_none()
        && value["method"]
            .as_str()
            .is_some_and(|s| s.starts_with("notifications/"))
    {
        if value["method"] == "notifications/tools/list_changed" {
            return Err(changed());
        }
        if value.get("result").is_some() || value.get("error").is_some() {
            return Err(protocol());
        }
        return Ok(None);
    }
    if value["id"] != id
        || value.get("method").is_some()
        || value.get("error").is_some()
        || !value["result"].is_object()
    {
        return Err(protocol());
    }
    Ok(Some(value["result"].clone()))
}

#[derive(Default)]
struct Events {
    line: Vec<u8>,
    skip_lf: bool,
    data: Vec<u8>,
}
impl Events {
    fn push(&mut self, bytes: &[u8], id: &str) -> Result<Option<Value>> {
        for &b in bytes {
            if std::mem::take(&mut self.skip_lf) && b == b'\n' {
                continue;
            }
            if !matches!(b, b'\r' | b'\n') {
                self.line.push(b);
                continue;
            }
            self.skip_lf = b == b'\r';
            if self.line.is_empty() {
                if self.data.is_empty() {
                    continue;
                }
                let packet = strict_json(&self.data)?;
                self.data.clear();
                if let Some(result) = response(packet, id)? {
                    return Ok(Some(result));
                }
            } else {
                if let Some(line) = self.line.strip_prefix(b"data:") {
                    let payload = line.strip_prefix(b" ").unwrap_or(line);
                    if !payload.is_empty() {
                        if !self.data.is_empty() {
                            self.data.push(b'\n');
                        }
                        self.data.extend_from_slice(payload);
                    }
                }
                self.line.clear();
            }
        }
        Ok(None)
    }
}
async fn receive(mut r: Response, id: &str) -> Result<Value> {
    if r.status() != StatusCode::OK {
        return Err(protocol());
    }
    let ct = r
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|s| s.to_str().ok())
        .and_then(|s| s.split(';').next())
        .ok_or_else(protocol)?
        .trim()
        .to_ascii_lowercase();
    let sse = match ct.as_str() {
        "text/event-stream" => true,
        "application/json" => false,
        _ => return Err(protocol()),
    };
    let mut body = vec![];
    let mut events = Events::default();
    let mut count = 0;
    while let Some(chunk) = r.chunk().await.map_err(|_| offline())? {
        count += chunk.len();
        if count > LIMIT {
            return Err(protocol());
        }
        if sse {
            if let Some(v) = events.push(&chunk, id)? {
                return Ok(v);
            }
        } else {
            body.extend_from_slice(&chunk);
        }
    }
    if sse {
        return Err(protocol());
    }
    response(strict_json(&body)?, id)?.ok_or_else(protocol)
}

pub(super) struct Session {
    client: Client,
    paired: bool,
    port: u16,
    endpoint: String,
    session: Option<String>,
    server: String,
    version: String,
}

impl Session {
    fn build(port: u16, grant: Option<&pairing::Access>) -> Result<Self> {
        if port < 1024 {
            return Err(invalid());
        }
        let (scheme, client) = if let Some(grant) = grant {
            if grant.port != port || !grant.valid() {
                return Err(failure("MCP_PAIRING"));
            }
            ("https", grant.client.clone())
        } else {
            (
                "http",
                Client::builder()
                    .no_proxy()
                    .redirect(reqwest::redirect::Policy::none())
                    .retry(reqwest::retry::never())
                    .connect_timeout(Duration::from_secs(3))
                    .timeout(Duration::from_secs(25))
                    .build()
                    .map_err(|_| offline())?,
            )
        };
        Ok(Self {
            paired: grant.is_some(),
            client,
            port,
            endpoint: format!("{scheme}://127.0.0.1:{port}/mcp"),
            session: None,
            server: String::new(),
            version: String::new(),
        })
    }
    fn bind(&self, mut req: RequestBuilder) -> RequestBuilder {
        req = req.header(PROTOCOL, VERSION);
        if let Some(key) = &self.session {
            req = req.header(SESSION, key);
        }
        req
    }
    fn post(&self, value: &Value) -> RequestBuilder {
        self.client
            .post(&self.endpoint)
            .header(header::ACCEPT, "application/json, text/event-stream")
            .json(value)
    }
    async fn rpc(&self, method: &str, params: Value) -> Result<Value> {
        let id = key();
        let req = json!({"jsonrpc":"2.0","id":id,"method":method,"params":params});
        let r = self
            .bind(self.post(&req))
            .send()
            .await
            .map_err(|_| offline())?;
        if let Some(k) = r.headers().get(SESSION)
            && Some(k.as_bytes()) != self.session.as_deref().map(str::as_bytes)
        {
            return Err(changed());
        }
        receive(r, &id).await
    }
    async fn init(&mut self) -> Result<()> {
        let id = key();
        let req = json!({"jsonrpc":"2.0","id":id,"method":"initialize","params":{
          "protocolVersion":VERSION,"capabilities":{},"clientInfo":{"name":"orange-personal","version":env!("CARGO_PKG_VERSION")}
        }});
        let r = self.post(&req).send().await.map_err(|_| offline())?;
        if !r.status().is_success() {
            return Err(offline());
        }
        if r.headers().get_all(SESSION).iter().count() > 1 {
            return Err(protocol());
        }
        if let Some(header) = r.headers().get(SESSION) {
            let v = header.to_str().map_err(|_| protocol())?;
            if v.is_empty() || v.len() > 512 || !v.bytes().all(|b| b.is_ascii_graphic()) {
                return Err(protocol());
            }
            self.session = Some(v.into());
        }
        let data = receive(r, &id).await?;
        if data["protocolVersion"] != VERSION || !data["capabilities"]["tools"].is_object() {
            return Err(failure("MCP_VERSION"));
        }
        self.server = label(&data["serverInfo"]["name"], 128)?;
        if (self.server == pairing::SERVER) != self.paired {
            return Err(failure("MCP_PAIRING"));
        }
        self.version = label(&data["serverInfo"]["version"], 96)?;
        let r = self
            .bind(self.post(&json!({"jsonrpc":"2.0","method":"notifications/initialized"})))
            .send()
            .await
            .map_err(|_| offline())?;
        if r.status() != StatusCode::ACCEPTED || r.content_length().is_some_and(|n| n > 0) {
            return Err(protocol());
        }
        Ok(())
    }
    async fn scan(&mut self) -> Result<Vec<Entry>> {
        self.init().await?;
        let mut items = vec![];
        let mut cursor = None;
        let mut seen = BTreeSet::new();
        let mut names = BTreeSet::new();
        let mut size = 0;
        for _ in 0..8 {
            let params = match cursor.take() {
                Some(s) => json!({"cursor":s}),
                None => json!({}),
            };
            let page = self.rpc("tools/list", params).await?;
            let rows = page["tools"].as_array().ok_or_else(protocol)?;
            for raw in rows {
                size += raw.to_string().len();
                if items.len() >= 64 || size > 512 * 1024 {
                    return Err(protocol());
                }
                let entry = Entry::parse(self.port, &self.server, &self.version, raw.clone())?;
                if !names.insert(entry.tool.name.clone()) {
                    return Err(protocol());
                }
                items.push(entry);
            }
            let Some(next) = page.get("nextCursor") else {
                return Ok(items);
            };
            if next.is_null() {
                return Ok(items);
            }
            let v = label(next, 2048)?;
            if !seen.insert(v.clone()) {
                return Err(protocol());
            }
            cursor = Some(v);
        }
        Err(protocol())
    }
    pub async fn open(port: u16, grant: Option<&pairing::Access>) -> Result<(Self, Vec<Entry>)> {
        let mut s = Self::build(port, grant)?;
        match tokio::time::timeout(Duration::from_secs(15), s.scan()).await {
            Ok(Ok(items)) => Ok((s, items)),
            Ok(Err(e)) => {
                s.close().await;
                Err(e)
            }
            Err(_) => {
                s.close().await;
                Err(offline())
            }
        }
    }
    pub async fn call(&self, name: &str, arguments: Value) -> Result<Value> {
        self.rpc("tools/call", json!({"name":name,"arguments":arguments}))
            .await
    }
    pub async fn close(&self) {
        if self.session.is_some() {
            // Best-effort session release. It is never evidence about the tool's effect.
            let _ = self
                .bind(self.client.delete(&self.endpoint))
                .timeout(Duration::from_secs(2))
                .send()
                .await;
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fragmented_stream_handles_comments_unicode_notifications_and_result_binding() {
        let bytes=": hello\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\ndata: {\"jsonrpc\":\"2.0\",\r\ndata: \"id\":\"id\",\"result\":{\"text\":\"橙\"}}\r\n\r\n".as_bytes();
        let mut events = Events::default();
        let mut results = vec![];
        for b in bytes {
            if let Some(v) = events.push(&[*b], "id").expect("stream") {
                results.push(v);
            }
        }
        assert_eq!(results, [json!({"text":"橙"})]);
        for v in [
            json!({"jsonrpc":"2.0","id":"other","result":{}}),
            json!({"jsonrpc":"2.0","method":"notifications/tools/list_changed"}),
            json!({"jsonrpc":"2.0","id":"id","method":"sampling/createMessage"}),
            json!({"jsonrpc":"2.0","id":"id","result":{},"error":{"code":-1}}),
        ] {
            assert!(response(v, "id").is_err());
        }
    }
}
