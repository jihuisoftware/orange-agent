use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use orange_agent_runtime::catalog::{OutputChannel, ToolCatalog};
use orange_protocol::tool_spec::{ToolLimits, ToolSpec};
use serde::{Deserialize, Deserializer, de};
use std::fmt;

// Untrusted arguments and RPC envelopes must have an unambiguous interpretation.
struct Unique(Value);
struct Reader;
impl<'de> Deserialize<'de> for Unique {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        d.deserialize_any(Reader)
    }
}
impl<'de> de::Visitor<'de> for Reader {
    type Value = Unique;
    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("unique JSON")
    }
    fn visit_unit<E>(self) -> std::result::Result<Unique, E> {
        Ok(Unique(Value::Null))
    }
    fn visit_bool<E>(self, v: bool) -> std::result::Result<Unique, E> {
        Ok(Unique(v.into()))
    }
    fn visit_str<E>(self, v: &str) -> std::result::Result<Unique, E> {
        Ok(Unique(v.into()))
    }
    fn visit_i64<E>(self, v: i64) -> std::result::Result<Unique, E> {
        Ok(Unique(v.into()))
    }
    fn visit_u64<E>(self, v: u64) -> std::result::Result<Unique, E> {
        Ok(Unique(v.into()))
    }
    fn visit_f64<E: de::Error>(self, v: f64) -> std::result::Result<Unique, E> {
        serde_json::Number::from_f64(v)
            .map(|n| Unique(n.into()))
            .ok_or_else(|| E::custom("number"))
    }
    fn visit_seq<A: de::SeqAccess<'de>>(self, mut a: A) -> std::result::Result<Unique, A::Error> {
        let mut items = vec![];
        while let Some(Unique(v)) = a.next_element()? {
            if items.len() >= 4096 {
                return Err(de::Error::custom("array"));
            }
            items.push(v);
        }
        Ok(Unique(Value::Array(items)))
    }
    fn visit_map<M: de::MapAccess<'de>>(self, mut m: M) -> std::result::Result<Unique, M::Error> {
        let mut fields = serde_json::Map::new();
        while let Some(k) = m.next_key::<String>()? {
            if fields.len() >= 1024 || fields.contains_key(&k) {
                return Err(de::Error::custom("ambiguous object"));
            }
            fields.insert(k, m.next_value::<Unique>()?.0);
        }
        Ok(Unique(Value::Object(fields)))
    }
}
pub(super) fn strict_json(raw: &[u8]) -> Result<Value> {
    serde_json::from_slice::<Unique>(raw)
        .map(|v| v.0)
        .map_err(|_| invalid())
}
fn visible(s: &str) -> bool {
    !s.chars()
        .any(|c| matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'|'\0'))
}
pub(super) fn label(value: &Value, max: usize) -> Result<String> {
    let s = value
        .as_str()
        .filter(|s| {
            s.len() <= max && !s.trim().is_empty() && visible(s) && !s.chars().any(char::is_control)
        })
        .ok_or_else(invalid)?;
    Ok(s.into())
}
const MEDIA: usize = 640 * 1024;
fn media_ext(mime: &str) -> Result<&'static str> {
    match mime {
        "image/png" => Ok("png"),
        "audio/wav" => Ok("wav"),
        _ => Err(failure("MCP_MEDIA")),
    }
}
#[derive(Clone)]
pub(super) struct Entry {
    pub tool: ExtensionTool,
    pub raw: Value,
}
impl Entry {
    pub fn parse(port: u16, server: &str, version: &str, raw: Value) -> Result<Self> {
        let name = label(&raw["name"], 64)?;
        if port < 1024
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
            || raw["inputSchema"]["type"] != "object"
            || raw
                .get("outputSchema")
                .is_some_and(|v| v["type"] != "object")
            || raw["execution"]["taskSupport"] == "required"
            || raw.to_string().len() > 65536
        {
            return Err(invalid());
        }
        let description = raw
            .get("description")
            .map_or(Some(""), Value::as_str)
            .filter(|s| visible(s) && s.len() <= 4096)
            .ok_or_else(invalid)?;
        let file = &raw["inputSchema"]["properties"]["media_base64"];
        let asset_type = if !file.is_null() {
            if file["type"] != "string" || file["contentEncoding"] != "base64" {
                return Err(invalid());
            }
            let mime = label(&file["contentMediaType"], 40)?;
            media_ext(&mime)?;
            Some(mime)
        } else {
            None
        };
        let pin = hash(&(
            "orange-mcp-tool-v1",
            transport::VERSION,
            port,
            server,
            version,
            &raw,
        ))?;
        let tool = ExtensionTool {
            pin,
            port,
            server: server.into(),
            version: version.into(),
            protocol: transport::VERSION.into(),
            name,
            description: description.into(),
            input_schema: raw["inputSchema"].to_string(),
            output_schema: raw.get("outputSchema").map(Value::to_string),
            read_only_hint: raw["annotations"]["readOnlyHint"] == true,
            asset_type,
        };
        let e = Self { tool, raw };
        e.catalog()?;
        Ok(e)
    }
    fn catalog(&self) -> Result<ToolCatalog> {
        let spec = ToolSpec {
            name: self.tool.name.clone(),
            tool_version: self.tool.pin.clone(),
            spec_version: 1,
            description: if self.tool.description.trim().is_empty() {
                self.tool.name.clone()
            } else {
                self.tool.description.clone()
            },
            input_schema: self.raw["inputSchema"].clone(),
            output_schema: self
                .raw
                .get("outputSchema")
                .cloned()
                .unwrap_or_else(|| json!({"type":"object"})),
            concurrency: "exclusive".into(),
            approval_required: true,
            execution_environment: "mcp_loopback".into(),
            effect_class: "unknown".into(),
            limits: ToolLimits {
                execution_timeout_ms: Some(25000),
                max_argument_bytes: 1024 * 1024,
                max_result_bytes: 32768,
                max_model_result_bytes: 2048,
            },
        };
        ToolCatalog::new(vec![spec]).map_err(|_| failure("MCP_SCHEMA"))
    }
    pub async fn input(
        &self,
        arguments: String,
        bytes: Vec<u8>,
    ) -> Result<(String, Value, Option<AttachmentPreview>)> {
        if arguments.len() > 32768 || bytes.len() > MEDIA {
            return Err(invalid());
        }
        let mut data = strict_json(arguments.as_bytes())?;
        if !data.is_object() || data.get("media_base64").is_some() {
            return Err(invalid());
        }
        let shown = serde_json::to_string_pretty(&data).map_err(storage)?;
        if !visible(&shown) || shown.len() > 49152 {
            return Err(invalid());
        }
        let media = if let Some(mime) = &self.tool.asset_type {
            if bytes.is_empty() {
                return Err(failure("MCP_MEDIA"));
            }
            data["media_base64"] = json!(STANDARD.encode(&bytes));
            Some(personal_media::inspect_local(media_ext(mime)?.into(), bytes).await?)
        } else {
            if !bytes.is_empty() {
                return Err(invalid());
            }
            None
        };
        let c = self.catalog()?;
        c.validate_input(&c.pin(&self.tool.name).map_err(storage)?, &data)
            .map_err(|_| failure("MCP_ARGUMENTS"))?;
        Ok((shown, data, media))
    }
    pub async fn output(
        &self,
        raw: Value,
        id: String,
        revision: String,
    ) -> Result<ExtensionAnswer> {
        if raw.get("isError").is_some_and(|v| v != false) {
            return Err(failure("MCP_TOOL_ERROR"));
        }
        let structured = if let Some(v) = raw.get("structuredContent") {
            let c = self.catalog()?;
            c.validate_output(
                &c.pin(&self.tool.name).map_err(storage)?,
                v,
                OutputChannel::Durable,
            )
            .map_err(|_| invalid())?;
            let s = v.to_string();
            if !visible(&s) {
                return Err(invalid());
            }
            Some(s)
        } else if self.tool.output_schema.is_some() {
            return Err(invalid());
        } else {
            None
        };
        let content = raw["content"]
            .as_array()
            .filter(|v| v.len() <= 16)
            .ok_or_else(invalid)?;
        let mut text = String::new();
        let mut media = None;
        let mut bytes = Vec::new();
        for part in content {
            match part["type"].as_str() {
                Some("text") => {
                    let s = part["text"]
                        .as_str()
                        .filter(|s| visible(s))
                        .ok_or_else(invalid)?;
                    if !text.is_empty() {
                        text.push('\n');
                    }
                    if text.len() + s.len() > 32768 {
                        return Err(invalid());
                    }
                    text.push_str(s);
                }
                Some(kind @ ("image" | "audio")) if media.is_none() => {
                    let mime = label(&part["mimeType"], 40)?;
                    if !mime.starts_with(&format!("{kind}/")) {
                        return Err(invalid());
                    }
                    let data = part["data"].as_str().ok_or_else(invalid)?;
                    bytes = STANDARD.decode(data).map_err(|_| invalid())?;
                    if bytes.is_empty() || bytes.len() > MEDIA {
                        return Err(invalid());
                    }
                    media = Some(
                        personal_media::inspect_local(media_ext(&mime)?.into(), bytes.clone())
                            .await?,
                    );
                }
                _ => return Err(invalid()),
            }
        }
        if text.trim().is_empty() && media.is_none() && structured.is_none() {
            return Err(invalid());
        }
        Ok(ExtensionAnswer {
            id,
            pin: self.tool.pin.clone(),
            revision,
            text,
            structured,
            media,
            bytes,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn descriptor() -> Value {
        json!({"name":"text_metrics","description":"Metrics","inputSchema":{
            "type":"object","required":["text"],"properties":{"text":{"type":"string","maxLength":16}},"additionalProperties":false},
            "outputSchema":{"type":"object","properties":{"count":{"type":"integer"}},"required":["count"],"additionalProperties":false},
            "annotations":{"readOnlyHint":true}})
    }
    #[test]
    fn no_duplicate_argument_keys_or_external_references() {
        assert!(strict_json(br#"{"arg":{"x":1,"x":2}}"#).is_err());
        assert!(strict_json(br#"{"x":false,"\u0078":true}"#).is_err());
        let mut raw = descriptor();
        raw["inputSchema"]["properties"]["text"] = json!({"$ref":"https://example.invalid/schema"});
        assert!(Entry::parse(12000, "unit", "1", raw).is_err());
    }
    #[test]
    fn authorization_covers_description_permissions_schema_and_version() {
        let raw = descriptor();
        let pin = Entry::parse(1234, "metrics", "1", raw.clone())
            .expect("tool")
            .tool
            .pin;
        for (port, name, version) in [
            (1235, "metrics", "1"),
            (1234, "other", "1"),
            (1234, "metrics", "2"),
        ] {
            assert_ne!(
                pin,
                Entry::parse(port, name, version, raw.clone())
                    .expect("changed")
                    .tool
                    .pin
            );
        }
        for (field, value) in [
            ("description", json!("new")),
            ("annotations", json!({"readOnlyHint":false})),
            ("inputSchema", json!({"type":"object"})),
        ] {
            let mut changed = raw.clone();
            changed[field] = value;
            assert_ne!(
                pin,
                Entry::parse(1234, "metrics", "1", changed)
                    .expect("changed")
                    .tool
                    .pin
            );
        }
        assert!(Entry::parse(443, "metrics", "1", raw).is_err());
    }
    #[tokio::test]
    async fn offline_validator_refuses_extra_keys_wrong_output_and_unsupported_content() {
        let entry = Entry::parse(1234, "metrics", "1", descriptor()).expect("entry");
        entry
            .input(r#"{"text":"orange"}"#.into(), vec![])
            .await
            .expect("input");
        for args in [
            r#"{"text":"ok","surprise":true}"#,
            r#"{"text":12}"#,
            "{}",
            "[]",
            r#"{"media_base64":"YQ=="}"#,
        ] {
            assert!(entry.input(args.into(), vec![]).await.is_err());
        }
        let mut raw =
            json!({"content":[{"type":"text","text":"report"}],"structuredContent":{"count":4}});
        let out = entry
            .output(raw.clone(), key(), key())
            .await
            .expect("result");
        assert_eq!(out.text, "report");
        raw["structuredContent"]["count"] = json!("4");
        assert!(entry.output(raw.clone(), key(), key()).await.is_err());
        raw["structuredContent"]["count"] = json!(4);
        for content in [
            json!({"type":"resource_link","uri":"file:///tmp/example"}),
            json!({"type":"image","mimeType":"image/png","data":"YQ=="}),
            json!({"type":"audio","mimeType":"image/png","data":"YQ=="}),
        ] {
            raw["content"] = json!([content]);
            assert!(entry.output(raw.clone(), key(), key()).await.is_err());
        }
    }
}
