//! Streaming for approved, saved HTTPS text only. A delta is untrusted until
//! the response identity, text-only shape, terminal event and usage agree.
use super::*;
use crate::host::studio::external_stream::Live;
use orange_model_runtime::stream::SseDecoder;

#[derive(Default)]
struct Assembly {
    id: Option<String>,
    text: String,
    usage: Value,
    finish: Option<String>,
    terminal: Option<Value>,
    done: bool,
    frames: usize,
    output_index: Option<u64>,
}
fn incomplete() -> BridgeError {
    failure("ROUTE_INCOMPLETE")
}

impl Assembly {
    fn identity(&mut self, v: &LoopbackReview, row: &Value) -> Result<()> {
        loopback::verify_model(v, row)?;
        let id = row["id"]
            .as_str()
            .filter(|s| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control))
            .ok_or_else(protocol_error)?;
        if self.id.as_deref().is_some_and(|old| old != id) {
            return Err(protocol_error());
        }
        self.id.get_or_insert_with(|| id.into());
        Ok(())
    }
    fn append(&mut self, text: &str) -> Result<()> {
        if self.text.len() + text.len() > limits::TEXT_BYTES || text.contains('\0') {
            return Err(protocol_error());
        }
        self.text.push_str(text);
        Ok(())
    }
    fn event(&mut self, v: &LoopbackReview, data: &str) -> Result<()> {
        self.frames += 1;
        if self.done || self.frames > 1_000_000 {
            return Err(protocol_error());
        }
        if data == "[DONE]" {
            if self.finish.is_none() && self.terminal.is_none() {
                return Err(incomplete());
            }
            self.done = true;
            return Ok(());
        }
        let row: Value = serde_json::from_str(data).map_err(|_| protocol_error())?;
        if !row["error"].is_null() || self.terminal.is_some() {
            return Err(protocol_error());
        }
        if v.route.protocol == RESPONSES {
            return self.responses(v, row);
        }
        self.identity(v, &row)?;
        if !row["usage"].is_null() {
            if !self.usage.is_null() && self.usage != row["usage"] {
                return Err(protocol_error());
            }
            self.usage = row["usage"].clone();
        }
        let choices = row["choices"].as_array().ok_or_else(protocol_error)?;
        if choices.is_empty() && self.finish.is_some() {
            return Ok(());
        }
        let [item] = choices.as_slice() else {
            return Err(protocol_error());
        };
        if self.finish.is_some() || item["index"].as_u64() != Some(0) {
            return Err(protocol_error());
        }
        let delta = item["delta"].as_object().ok_or_else(protocol_error)?;
        for (k, x) in delta {
            if x.is_null() {
                continue;
            }
            match k.as_str() {
                "role" if x == "assistant" => {}
                "content" => self.append(x.as_str().ok_or_else(protocol_error)?)?,
                // Never store or render a provider's private reasoning.
                "reasoning_content" | "reasoning" if x.is_string() => {}
                "tool_calls" if x.as_array().is_some_and(Vec::is_empty) => {}
                _ => return Err(protocol_error()),
            }
        }
        if !item["finish_reason"].is_null() {
            let reason = item["finish_reason"].as_str().ok_or_else(protocol_error)?;
            if !matches!(reason, "stop" | "length") {
                return Err(protocol_error());
            }
            self.finish = Some(reason.into())
        }
        Ok(())
    }
    fn responses(&mut self, v: &LoopbackReview, row: Value) -> Result<()> {
        match row["type"].as_str().ok_or_else(protocol_error)? {
            "response.created" | "response.in_progress" => self.identity(v, &row["response"]),
            "response.output_text.delta" => {
                let index = row["output_index"].as_u64().ok_or_else(protocol_error)?;
                if self.id.is_none()
                    || row["content_index"] != 0
                    || *self.output_index.get_or_insert(index) != index
                {
                    return Err(protocol_error());
                }
                self.append(row["delta"].as_str().ok_or_else(protocol_error)?)
            }
            "response.output_item.added" | "response.output_item.done"
                if matches!(row["item"]["type"].as_str(), Some("message" | "reasoning")) =>
            {
                Ok(())
            }
            "response.output_text.done" if row["text"].as_str() == Some(&self.text) => Ok(()),
            "response.content_part.added" | "response.content_part.done"
                if row["part"]["type"] == "output_text" =>
            {
                Ok(())
            }
            "response.reasoning_summary_text.delta"
            | "response.reasoning_summary_text.done"
            | "response.reasoning_summary_part.added"
            | "response.reasoning_summary_part.done" => Ok(()),
            "response.completed" | "response.incomplete" => {
                let mut final_row = row["response"].clone();
                self.identity(v, &final_row)?;
                let limited = final_row["incomplete_details"]["reason"] == "max_output_tokens"
                    && final_row["status"] == "incomplete";
                let items = final_row["output"]
                    .as_array_mut()
                    .ok_or_else(protocol_error)?;
                let index = items
                    .iter()
                    .position(|m| m["type"] == "message")
                    .ok_or_else(protocol_error)?;
                if self.output_index.is_some_and(|i| i != index as u64) {
                    return Err(protocol_error());
                }
                items.retain(|m| m["type"] != "reasoning");
                let [only] = items.as_slice() else {
                    return Err(protocol_error());
                };
                let text = only["content"][0]["text"]
                    .as_str()
                    .ok_or_else(protocol_error)?;
                if !self.text.is_empty() && text != self.text {
                    return Err(protocol_error());
                }
                if row["type"] == "response.incomplete" {
                    if !limited
                        || only["role"] != "assistant"
                        || only["content"][0]["type"] != "output_text"
                        || only["content"].as_array().is_none_or(|c| c.len() != 1)
                    {
                        return Err(protocol_error());
                    }
                    self.finish = Some("length".into());
                }
                if self.text.is_empty() {
                    self.append(text)?
                }
                self.terminal = Some(final_row);
                Ok(())
            }
            _ => Err(protocol_error()),
        }
    }
    fn complete(&self, v: &LoopbackReview, started: Instant) -> Result<TextReceipt> {
        if self.text.trim().is_empty() {
            return Err(incomplete());
        }
        if v.route.protocol == CHAT && (!self.done || self.finish.is_none()) {
            return Err(incomplete());
        }
        if self.finish.as_deref() == Some("length") {
            let n = if let Some(r) = &self.terminal {
                &r["usage"]["output_tokens"]
            } else {
                &self.usage["completion_tokens"]
            };
            if !n.is_null() && n.as_u64().is_none_or(|n| n > v.output_limit as u64) {
                return Err(failure("ROUTE_BUDGET"));
            }
            return Err(failure("ROUTE_OUTPUT_LIMIT"));
        }
        let reply = if v.route.protocol == RESPONSES {
            self.terminal.clone().ok_or_else(incomplete)?
        } else {
            json!({"model":v.route.model,"usage":self.usage,"choices":[{"finish_reason":self.finish,
                "message":{"role":"assistant","content":self.text}}]})
        };
        loopback::parse_reply(v, reply, started)
    }
}

pub(super) async fn receive(
    v: &LoopbackReview,
    mut response: reqwest::Response,
    live: &Live,
    started: Instant,
) -> Result<TextReceipt> {
    let sse = response
        .headers()
        .get("content-type")
        .and_then(|t| t.to_str().ok())
        .and_then(|v| v.split(';').next())
        .is_some_and(|s| s.trim().eq_ignore_ascii_case("text/event-stream"));
    if !sse || !response.status().is_success() {
        // A compatible endpoint may ignore stream=true. Consume that same
        // response; never issue a fallback request.
        return loopback::parse_reply(
            v,
            loopback::bounded_bytes(response, 8 * 1024 * 1024).await?,
            started,
        );
    }
    let mut assembly = Assembly::default();
    let mut decoder = SseDecoder::default();
    let mut total = 0usize;
    let mut last = None::<Instant>;
    let mut saved = None::<Instant>;
    let result = async {
        while let Some(chunk) = response.chunk().await.map_err(|_| incomplete())? {
            total += chunk.len();
            if total > 256 * 1024 * 1024 {
                return Err(protocol_error());
            }
            for line in chunk.split_inclusive(|b| *b == b'\n') {
                let events = decoder.push(line).map_err(|_| protocol_error())?;
                if events.is_empty() {
                    continue;
                }
                // Bound each complete event independently of the full stream.
                decoder = SseDecoder::default();
                for event in events {
                    assembly.event(v, &event)?;
                }
            }
            if assembly.text.is_empty() {
                continue;
            }
            if last.is_none_or(|t| t.elapsed() >= Duration::from_millis(80)) {
                live.publish(&assembly.text)?;
                last = Some(Instant::now());
            }
            if saved.is_none_or(|t| t.elapsed() >= Duration::from_secs(2)) {
                live.save(&assembly.text).await?;
                saved = Some(Instant::now());
            }
        }
        decoder.finish().map_err(|_| incomplete())?;
        assembly.complete(v, started)
    }
    .await;
    if let Err(error) = &result {
        if matches!(
            error.code.as_str(),
            "ROUTE_OUTPUT_LIMIT" | "ROUTE_INCOMPLETE"
        ) {
            live.save(&assembly.text).await?;
        } else {
            live.invalidate().await?
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    fn review(protocol: &str) -> LoopbackReview {
        let route = loopback::catalog_for(
            "https://api.example.org",
            "https",
            protocol,
            json!({"data":[{"id":"sample"}]}),
        )
        .unwrap()
        .remove(0);
        let mut r = Registry {
            available: vec![Loopback {
                route: route.clone(),
                port: 443,
            }],
            ..Default::default()
        };
        r.preview(route.id, "prompt".into(), 256).unwrap()
    }
    fn event(content: Value, finish: Value) -> String {
        json!({"id":"stable","model":"sample","choices":[{"index":0,"delta":content,"finish_reason":finish}]}).to_string()
    }
    #[test]
    fn stream_is_text_only_and_requires_terminal_frames() {
        let v = review(CHAT);
        let mut a = Assembly::default();
        a.event(
            &v,
            &event(
                json!({"role":"assistant","reasoning_content":"private"}),
                Value::Null,
            ),
        )
        .unwrap();
        assert!(a.text.is_empty());
        a.event(&v, &event(json!({"content":"橙🟠"}), Value::Null))
            .unwrap();
        assert_eq!(a.text, "橙🟠");
        assert!(a.complete(&v, Instant::now()).is_err());
        a.event(&v, &event(json!({}), json!("stop"))).unwrap();
        assert!(a.complete(&v, Instant::now()).is_err());
        a.event(&v,r#"{"id":"stable","model":"sample","choices":[],"usage":{"prompt_tokens":8,"completion_tokens":10}}"#).unwrap();
        a.event(&v, "[DONE]").unwrap();
        let r = a.complete(&v, Instant::now()).unwrap();
        assert_eq!(r.text, "橙🟠");
        assert_eq!(r.output_tokens, Some(10));
        assert!(a.event(&v, "[DONE]").is_err());
        for invalid in [
            json!({"tool_calls":[{}]}),
            json!({"role":"system"}),
            json!({"refusal":"denied"}),
            json!({"content":"bad\u{0}"}),
        ] {
            assert!(
                Assembly::default()
                    .event(&v, &event(invalid, Value::Null))
                    .is_err()
            );
        }
        let mut a = Assembly::default();
        a.event(&v, &event(json!({"content":"partial"}), json!("length")))
            .unwrap();
        a.event(&v, "[DONE]").unwrap();
        assert_eq!(
            a.complete(&v, Instant::now()).unwrap_err().code,
            "ROUTE_OUTPUT_LIMIT"
        );
    }
    #[test]
    fn responses_require_exact_text_and_stable_model() {
        let v = review(RESPONSES);
        let mut a = Assembly::default();
        a.event(
            &v,
            r#"{"type":"response.created","response":{"model":"sample","id":"r"}}"#,
        )
        .unwrap();
        a.event(&v,r#"{"type":"response.output_text.delta","output_index":0,"content_index":0,"delta":"yes"}"#).unwrap();
        let end = json!({"type":"response.completed","response":{"model":"sample","id":"r","status":"completed","output":[{"type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":"yes"}]}]}});
        assert!(a.event(&v, &end.to_string().replace("yes", "no")).is_err());
        assert!(
            a.event(&v, &end.to_string().replace("sample", "other"))
                .is_err()
        );
        a.event(&v, &end.to_string()).unwrap();
        assert_eq!(a.complete(&v, Instant::now()).unwrap().text, "yes");
    }
}
