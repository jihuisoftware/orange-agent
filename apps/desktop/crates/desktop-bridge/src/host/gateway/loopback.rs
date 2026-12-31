use super::*;
use reqwest::{Client, Response};

pub(super) fn validate(port: u16, protocol: &str) -> Result<()> {
    if port < 1024 || !matches!(protocol, CHAT | RESPONSES | OLLAMA) {
        return Err(invalid());
    }
    Ok(())
}
fn transport() -> Result<Client> {
    Client::builder()
        .no_proxy()
        .retry(reqwest::retry::never())
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(3))
        .timeout(Duration::from_secs(90))
        .build()
        .map_err(|_| failure("ROUTE_OFFLINE"))
}
pub(super) async fn bounded(response: Response) -> Result<Value> {
    bounded_bytes(response, 256 * 1024).await
}
pub(super) async fn bounded_bytes(mut response: Response, cap: usize) -> Result<Value> {
    if !response.status().is_success() {
        let https = response.url().scheme() == "https";
        return Err(failure(match response.status().as_u16() {
            400 | 422 if https => "ROUTE_PARAMETERS",
            404 if https => "ROUTE_NOT_FOUND",
            500..=599 if https => "ROUTE_SERVER",
            401 | 403 => "ROUTE_DENIED",
            429 => "ROUTE_BUSY",
            _ => "ROUTE_PROTOCOL",
        }));
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| failure("ROUTE_UNCONFIRMED"))?
    {
        if bytes.len() + chunk.len() > cap {
            return Err(protocol_error());
        }
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).map_err(|_| protocol_error())
}
fn parse_list(port: u16, protocol: &str, body: Value) -> Result<Vec<TextRoute>> {
    validate(port, protocol)?;
    catalog_for(
        &format!("http://127.0.0.1:{port}"),
        "loopback",
        protocol,
        body,
    )
}
pub(super) fn text_model_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 160
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-:/".contains(&b))
        && !name.to_ascii_lowercase().contains("cloud")
}
pub(super) fn catalog_for(
    endpoint: &str,
    location: &str,
    protocol: &str,
    body: Value,
) -> Result<Vec<TextRoute>> {
    let ollama = protocol == OLLAMA;
    let rows = body[if ollama { "models" } else { "data" }]
        .as_array()
        .ok_or_else(protocol_error)?;
    let mut out = Vec::new();
    for item in rows {
        let Some(name) = item[if ollama { "name" } else { "id" }].as_str() else {
            continue;
        };
        if !text_model_name(name)
            || !item["remote_host"].is_null()
            || !item["remote_model"].is_null()
        {
            continue;
        }
        if ollama
            && !item["digest"]
                .as_str()
                .is_some_and(orange_protocol::valid_digest)
        {
            continue;
        }
        // Never infer capability from a model name. A provider can narrow
        // the accepted text surface, but cannot grant tools or a larger budget.
        if ["input_modalities", "output_modalities"]
            .into_iter()
            .any(|field| {
                item.get(field).is_some_and(|v| {
                    !v.as_array()
                        .is_some_and(|modes| modes.iter().any(|m| m == "text"))
                })
            })
        {
            continue;
        }
        if item.get("supported_protocols").is_some_and(|v| {
            !v.as_array()
                .is_some_and(|ps| ps.iter().any(|p| p == protocol))
        }) {
            continue;
        }
        let context = match item.get("context_length") {
            None => None,
            Some(v) => match v.as_u64().filter(|v| (128..=16_777_216).contains(v)) {
                Some(n) => Some(n as u32),
                None => continue,
            },
        };
        let max_output = match item.get("max_output_tokens") {
            None => MAX,
            Some(v) => match v.as_u64().filter(|v| *v >= 64) {
                Some(n) => n.min(u64::from(MAX)) as u32,
                None => continue,
            },
        };
        let identity = orange_protocol::request_digest(
            "loopback-catalog-v1",
            &json!([
                name,
                item["owned_by"],
                item["digest"],
                item["size"],
                item["details"]
            ]),
        )
        .map_err(|_| invalid())?;
        if out.iter().any(|r: &TextRoute| r.model == name) {
            return Err(protocol_error());
        }
        // Retain v1's identity projection so existing Keychain entries and
        // conversation history survive a client-side budget upgrade. The actual
        // ceiling remains bound in the review digest.
        let mut route = pin(TextRoute {
            id: String::new(),
            location: location.into(),
            protocol: protocol.into(),
            model: name.into(),
            identity,
            backend: if ollama {
                "Ollama"
            } else {
                "OpenAI-compatible"
            }
            .into(),
            endpoint: endpoint.into(),
            context_tokens: context,
            max_output,
            needs_approval: true,
            permits_references: false,
        })?;
        if location == "https" {
            let Some(cap) = limits::ceiling(item, name, context) else {
                continue;
            };
            route.max_output = cap;
        }
        out.push(route);
        // Remote providers often aggregate multiple vendors. Keep the byte
        // bound and a separate count cap so discovery remains finite.
        if out.len() > if location == "https" { 1024 } else { 128 } {
            return Err(protocol_error());
        }
    }
    if out.is_empty() {
        return Err(failure("ROUTE_EMPTY"));
    }
    Ok(out)
}
pub(super) async fn models(port: u16, protocol: &str) -> Result<Vec<TextRoute>> {
    validate(port, protocol)?;
    let path = if protocol == OLLAMA {
        "api/tags"
    } else {
        "v1/models"
    };
    let response = transport()?
        .get(format!("http://127.0.0.1:{port}/{path}"))
        .timeout(Duration::from_secs(6))
        .send()
        .await
        .map_err(|_| failure("ROUTE_OFFLINE"))?;
    parse_list(port, protocol, bounded(response).await?)
}
pub(super) fn payload(v: &LoopbackReview) -> Result<(&'static str, Value)> {
    limits::route(&v.route, v.output_limit)?;
    let msg = json!([{"role":"user","content":v.question}]);
    match v.route.protocol.as_str() {
        CHAT => Ok((
            "v1/chat/completions",
            json!({"model":v.route.model,"messages":msg,"max_tokens":v.output_limit,"temperature":0,"stream":false,"n":1}),
        )),
        RESPONSES => Ok((
            "v1/responses",
            json!({"model":v.route.model,"input":v.question,"max_output_tokens":v.output_limit,"temperature":0,"stream":false,"store":false}),
        )),
        OLLAMA => Ok((
            "api/chat",
            json!({"model":v.route.model,"messages":msg,"options":{"num_predict":v.output_limit,"temperature":0},"stream":false}),
        )),
        _ => Err(invalid()),
    }
}
fn count(v: &Value) -> Result<Option<u32>> {
    if v.is_null() {
        return Ok(None);
    }
    Ok(Some(
        u32::try_from(v.as_u64().ok_or_else(protocol_error)?).map_err(|_| protocol_error())?,
    ))
}
fn single(v: &Value) -> Result<&Value> {
    let [one] = v.as_array().ok_or_else(protocol_error)?.as_slice() else {
        return Err(protocol_error());
    };
    Ok(one)
}
pub(super) fn parse_reply(
    v: &LoopbackReview,
    json: Value,
    started: Instant,
) -> Result<TextReceipt> {
    if !json["error"].is_null() {
        return Err(protocol_error());
    }
    verify_model(v, &json)?;
    parse_text_reply(v, json, started)
}
pub(super) fn verify_model(v: &LoopbackReview, json: &Value) -> Result<()> {
    let moyu_flash = v.route.location == "https"
        && v.route.endpoint == "https://www.moyu.cn"
        && v.route.protocol == CHAT
        && matches!(
            v.route.model.as_str(),
            "DeepSeek-V4.1-Flash-1017" | "DeepSeek-V4.1-flash"
        )
        && json["model"] == "deepseek-v4-1-flash-261017";
    if !moyu_flash && json["model"] != v.route.model {
        return Err(if v.route.location == "https" {
            failure("ROUTE_MODEL_MISMATCH")
        } else {
            protocol_error()
        });
    }
    Ok(())
}
fn parse_text_reply(v: &LoopbackReview, json: Value, started: Instant) -> Result<TextReceipt> {
    let (message, text, input, output) = match v.route.protocol.as_str() {
        CHAT => {
            let choice = single(&json["choices"])?;
            if choice["finish_reason"] != "stop" {
                return Err(failure("ROUTE_INCOMPLETE"));
            }
            let msg = &choice["message"];
            (
                msg,
                &msg["content"],
                &json["usage"]["prompt_tokens"],
                &json["usage"]["completion_tokens"],
            )
        }
        RESPONSES => {
            let item = single(&json["output"])?;
            let part = single(&item["content"])?;
            if json["status"] != "completed"
                || item["type"] != "message"
                || item["status"] != "completed"
                || part["type"] != "output_text"
                || !json["incomplete_details"].is_null()
            {
                return Err(failure("ROUTE_INCOMPLETE"));
            }
            (
                item,
                &part["text"],
                &json["usage"]["input_tokens"],
                &json["usage"]["output_tokens"],
            )
        }
        OLLAMA => {
            if json["done"] != true || json["done_reason"] != "stop" {
                return Err(failure("ROUTE_INCOMPLETE"));
            }
            let msg = &json["message"];
            (
                msg,
                &msg["content"],
                &json["prompt_eval_count"],
                &json["eval_count"],
            )
        }
        _ => return Err(invalid()),
    };
    if message["role"] != "assistant"
        || !message["function_call"].is_null()
        || (!message["tool_calls"].is_null()
            && !message["tool_calls"].as_array().is_some_and(Vec::is_empty))
        || !message["refusal"].is_null()
    {
        return Err(protocol_error());
    }
    let max_bytes = if v.route.location == "https" {
        limits::TEXT_BYTES
    } else {
        16384
    };
    let text = text
        .as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= max_bytes && !s.contains('\0'))
        .ok_or_else(protocol_error)?;
    let used = count(output)?;
    if used.is_some_and(|n| n > v.output_limit) {
        return Err(failure("ROUTE_BUDGET"));
    }
    Ok(TextReceipt {
        route: v.route.clone(),
        request_id: v.request_id.clone(),
        text: text.into(),
        output_limit: v.output_limit,
        elapsed_ms: started.elapsed().as_millis() as u32,
        input_tokens: count(input)?,
        output_tokens: used,
    })
}

pub(super) async fn send(p: &Pending) -> Result<TextReceipt> {
    let v = &p.view;
    if p.external.is_some() || v.route.location != "loopback" {
        return Err(stale());
    }
    let started = Instant::now();
    let routes = models(p.port, &v.route.protocol).await?;
    if !routes.contains(&v.route)
        || p.issued.elapsed() >= Duration::from_secs(TTL as u64)
        || v.expires_unix.parse::<i64>().map_err(|_| stale())? <= runs::now()?
    {
        return Err(stale());
    }
    let (path, body) = payload(v)?;
    let response = transport()?
        .post(format!("http://127.0.0.1:{}/{path}", p.port))
        .json(&body)
        .send()
        .await
        .map_err(|_| failure("ROUTE_UNCONFIRMED"))?;
    parse_reply(v, bounded(response).await?, started)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn catalog(protocol: &str) -> Vec<TextRoute> {
        parse_list(
            1234,
            protocol,
            if protocol == OLLAMA {
                json!({"models":[{"name":"qwen:0.5b","digest":"a".repeat(64)}]})
            } else {
                json!({"data":[{"id":"qwen:0.5b"}]})
            },
        )
        .expect("catalog")
    }
    fn registry(protocol: &str) -> (Registry, String) {
        let route = catalog(protocol).remove(0);
        let id = route.id.clone();
        (
            Registry {
                available: vec![Loopback { route, port: 1234 }],
                ..Registry::default()
            },
            id,
        )
    }
    #[test]
    fn outbound_guard_rejects_before_review_and_retires_previous_approval() {
        for protocol in [CHAT, RESPONSES, OLLAMA] {
            let (mut r, id) = registry(protocol);
            let first = r
                .preview(id.clone(), "ordinary question".into(), 64)
                .expect("approved route");
            for input in [
                "prefix [local-only] draft",
                "用户：[仅本机] fixture",
                "API_KEY = demo",
                "密码：示例",
                "Authorization: Bearer sample",
                "-----BEGIN PRIVATE KEY-----",
            ] {
                assert_eq!(
                    r.preview(id.clone(), input.into(), 64).unwrap_err().code,
                    "TEXT_LOCAL_ONLY"
                );
                assert!(r.pending.is_none());
            }
            assert!(r.take(&first.request_id, &first.digest).is_err());
        }
    }
    #[test]
    fn catalog_rejects_nontext_routes_and_limits_declared_capacity() {
        let body = json!({"data":[
            {"id":"photo","output_modalities":["image"]},
            {"id":"wrong-protocol","supported_protocols":["responses"]},
            {"id":"text","max_output_tokens":128,"context_length":2048},
            {"id":"malformed","context_length":-1}
        ]});
        let routes = catalog_for("https://api.example.org", "https", CHAT, body).unwrap();
        assert_eq!(routes.len(), 1);
        let route = routes.into_iter().next().unwrap();
        assert_eq!(route.max_output, 128);
        assert_eq!(route.context_tokens, Some(2048));
        let id = route.id.clone();
        let mut store = Registry {
            available: vec![Loopback { route, port: 443 }],
            ..Default::default()
        };
        assert_eq!(
            store.preview(id, "test".into(), 256).unwrap_err().code,
            "ROUTE_BUDGET"
        );
    }
    #[test]
    fn scope_and_budget_are_not_silently_changed() {
        assert!(validate(80, CHAT).is_err());
        assert!(validate(12000, "other").is_err());
        assert!(
            parse_list(
                1234,
                OLLAMA,
                json!({"models":[{"name":"qwen-cloud","digest":"1".repeat(64)}]})
            )
            .is_err()
        );
        assert!(parse_list(1234, CHAT, json!({"data":[{"id":"m"},{"id":"m"}]})).is_err());
        assert_ne!(catalog(CHAT)[0].id, catalog(RESPONSES)[0].id);
        let (mut store, id) = registry(CHAT);
        for limit in [0, 1, 63, 513, 2048] {
            assert!(store.preview(id.clone(), "hello".into(), limit).is_err());
        }
        assert!(store.preview(id.clone(), "橙".repeat(1001), 128).is_err());
        let first = store.preview(id.clone(), "one".into(), 64).expect("review");
        let second = store
            .preview(id.clone(), "two".into(), 128)
            .expect("new review");
        assert!(store.take(&first.request_id, &first.digest).is_err());
        assert!(store.take(&second.request_id, &first.digest).is_err());
        assert!(store.take(&second.request_id, &second.digest).is_err());
        let fresh = store.preview(id, "question".into(), 256).expect("fresh");
        let pending = store.take(&fresh.request_id, &fresh.digest).expect("first");
        assert_eq!(pending.view.output_limit, 256);
        assert!(store.take(&fresh.request_id, &fresh.digest).is_err());
    }
    #[test]
    fn moyu_version_alias_is_scoped_and_checked_on_long_numeric_reply() {
        // Sanitized fields from one explicitly approved provider diagnostic.
        let receipt = json!({"model":"deepseek-v4-1-flash-261017","choices":[{"finish_reason":"stop",
            "message":{"role":"assistant","content":(101..=400).map(|n|n.to_string()).collect::<Vec<_>>().join("\n")}}],
            "usage":{"completion_tokens":729,"prompt_tokens":69}});
        let mut r = catalog_for(
            "https://www.moyu.cn",
            "https",
            CHAT,
            json!({"data":[{"id":"DeepSeek-V4.1-Flash-1017"}]}),
        )
        .unwrap()
        .remove(0);
        let mut reg = Registry {
            available: vec![Loopback {
                route: r.clone(),
                port: 443,
            }],
            ..Default::default()
        };
        let mut v = reg.preview(r.id.clone(), "numbers".into(), 1536).unwrap();
        let reply = parse_reply(&v, receipt.clone(), Instant::now()).unwrap();
        assert_eq!(reply.output_tokens, Some(729));
        assert_eq!(reply.text.lines().count(), 300);
        v.route.model = "DeepSeek-V4.1-flash".into();
        assert!(parse_reply(&v, receipt.clone(), Instant::now()).is_ok());
        v.route.model = "DeepSeek-V4-Pro".into();
        assert!(parse_reply(&v, receipt.clone(), Instant::now()).is_err());
        r.endpoint = "https://other.example.org".into();
        v.route = r;
        assert_eq!(
            parse_reply(&v, receipt, Instant::now()).unwrap_err().code,
            "ROUTE_MODEL_MISMATCH"
        );
    }
    #[test]
    fn wire_limits_identity_and_terminal_states() {
        for p in [CHAT, RESPONSES, OLLAMA] {
            let (mut store, id) = registry(p);
            let v = store.preview(id, "hello".into(), 64).expect("review");
            let (_, data) = payload(&v).expect("payload");
            assert_eq!(data["stream"], false);
            assert!(data.get("tools").is_none());
            let count = match p {
                CHAT => &data["max_tokens"],
                RESPONSES => &data["max_output_tokens"],
                _ => &data["options"]["num_predict"],
            };
            assert_eq!(count, 64);
            let mut reply = match p {
                CHAT => {
                    json!({"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"hi"}}],"usage":{"prompt_tokens":5,"completion_tokens":3}})
                }
                RESPONSES => {
                    json!({"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"hi"}]}],"usage":{"input_tokens":5,"output_tokens":3}})
                }
                _ => {
                    json!({"done":true,"done_reason":"stop","message":{"role":"assistant","content":"hi"},"prompt_eval_count":5,"eval_count":3})
                }
            };
            assert!(parse_reply(&v, reply.clone(), Instant::now()).is_err());
            reply["model"] = json!(v.route.model);
            let ok = parse_reply(&v, reply.clone(), Instant::now()).expect("accepted");
            assert_eq!((ok.input_tokens, ok.output_tokens), (Some(5), Some(3)));
            let mut over = reply.clone();
            match p {
                CHAT => over["usage"]["completion_tokens"] = json!(65),
                RESPONSES => over["usage"]["output_tokens"] = json!(65),
                _ => over["eval_count"] = json!(65),
            }
            assert_eq!(
                parse_reply(&v, over, Instant::now())
                    .expect_err("overspent")
                    .code,
                "ROUTE_BUDGET"
            );
            match p {
                CHAT => reply["choices"][0]["message"]["tool_calls"] = json!([{}]),
                RESPONSES => reply["output"][0]["type"] = json!("function_call"),
                _ => reply["done_reason"] = json!("length"),
            }
            assert!(parse_reply(&v, reply, Instant::now()).is_err());
        }
    }
}
