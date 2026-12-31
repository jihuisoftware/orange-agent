//! HTTPS generation only. These are output ceilings, never context-window sizes.
//! See docs/external-models.md for the basis of the conservative fallbacks.
use super::*;

pub(in crate::host) const MAX_HTTPS: u32 = 384 * 1024;
pub(in crate::host) const TEXT_BYTES: usize = 2 * 1024 * 1024;
pub(in crate::host) const CHAT_INPUT: usize = 256 * 1024;
pub(in crate::host) fn input_allowance(route: &TextRoute, output: u32) -> usize {
    match route.context_tokens {
        Some(c) => c.saturating_sub(output).saturating_sub(128) as usize,
        None => preset(&route.model).max(16 * 1024) as usize,
    }
    .min(CHAT_INPUT)
}
pub(in crate::host) const GOAL_BYTES: usize = 32768;
pub(in crate::host) fn check(n: u32) -> Result<()> {
    if (64..=MAX_HTTPS).contains(&n) {
        Ok(())
    } else {
        Err(failure("ROUTE_BUDGET"))
    }
}

pub(crate) fn preset(model: &str) -> u32 {
    let lower = model.to_ascii_lowercase();
    let name = match lower.split_once('/') {
        Some((
            "deepseek-ai" | "deepseek" | "qwen" | "zai-org" | "z-ai" | "openai" | "moonshotai"
            | "minimaxai" | "meta-llama",
            rest,
        )) => rest,
        _ => lower.as_str(),
    };
    let kib = match name {
        "deepseek-flash"
        | "deepseek-v4-flash"
        | "deepseek-v4.1-flash"
        | "deepseek-v4.1-flash-1017"
        | "deepseek-v4.1-flash-1214"
        | "deepseek-v4-pro"
        | "deepseek-v4-pro-0813" => 384,
        "glm-5" | "glm-5.1" | "glm-4.7" | "glm-4.7-flash" | "gpt-oss-120b" | "gpt-oss-20b" => 128,
        "glm-4.5" | "glm-4.5-air" => 96,
        "qwen3.5-35b-a3b" | "qwen3.6-35b-a3b" | "qwen3.5-flash" | "qwen3.5-plus" => 64,
        "deepseek-r1"
        | "deepseek-r1-0528"
        | "deepseek-reasoner"
        | "minimax-m2.5"
        | "qwen3-32b"
        | "qwen3-235b-a22b"
        | "qwen3-30b-a3b"
        | "qwen3-coder-480b-a35b-instruct"
        | "qwen3.5-397b-a17b"
        | "qwen3.5-27b"
        | "qwen3.5-9b"
        | "qwen3.5-4b" => 32,
        "kimi-k2.5"
        | "kimi-k2-instruct"
        | "qwen3-14b"
        | "qwen3-8b"
        | "qwen3-4b"
        | "deepseek-r1-distill-qwen-32b"
        | "deepseek-r1-distill-qwen-14b" => 16,
        "deepseek-v3"
        | "deepseek-v3.1"
        | "deepseek-v3.2"
        | "deepseek-chat"
        | "llama-3.1-8b-instruct"
        | "llama-3.1-70b-instruct"
        | "llama-3.3-70b-instruct"
        | "qwen2.5-7b-instruct"
        | "qwen2.5-14b-instruct"
        | "qwen2.5-32b-instruct"
        | "qwen2.5-72b-instruct" => 8,
        _ => 4,
    };
    kib * 1024
}

pub(super) fn ceiling(item: &Value, name: &str, context: Option<u32>) -> Option<u32> {
    let mut stated = None;
    for field in ["max_output_tokens", "max_completion_tokens"] {
        if let Some(value) = item.get(field) {
            let n = value.as_u64()?.min(MAX_HTTPS as u64) as u32;
            stated = Some(n.min(stated.unwrap_or(MAX_HTTPS)));
        }
    }
    let n = stated
        .unwrap_or_else(|| preset(name))
        .min(context.unwrap_or(u32::MAX).saturating_sub(1));
    (n >= 64).then_some(n)
}

pub(super) fn route(r: &TextRoute, n: u32) -> Result<()> {
    if r.location == "https" && matches!(r.protocol.as_str(), CHAT | RESPONSES) {
        check(n)?
    } else {
        budget(n)?
    }
    if n > r.max_output || r.context_tokens.is_some_and(|c| c <= n) {
        return Err(failure("ROUTE_BUDGET"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn remote(name: &str, protocol: &str) -> TextRoute {
        loopback::catalog_for(
            "https://api.example.org",
            "https",
            protocol,
            json!({"data":[{"id":name}]}),
        )
        .unwrap()
        .remove(0)
    }
    #[test]
    fn provider_precedence_aliases_and_legacy_identity() {
        for (m, n) in [
            ("DeepSeek-V4.1-Flash-1017", 384),
            ("DeepSeek-V4.1-flash", 384),
            ("Qwen/Qwen3-32B", 32),
            ("glm-4.5", 96),
            ("z-ai/glm-5", 128),
            ("qwen3.5-35b-a3b", 64),
            ("moonshotai/Kimi-K2.5", 16),
            ("openai/gpt-oss-20b", 128),
            ("MiniMax-M2.5", 32),
            ("unknown", 4),
            ("unknown/DeepSeek-V4.1-flash", 4),
            ("deepseek-v4-pro-fake", 4),
        ] {
            let mut route = remote(m, CHAT);
            assert_eq!(route.max_output, n * 1024);
            let previous = std::mem::take(&mut route.id);
            route.max_output = 512;
            assert_eq!(pin(route).unwrap().id, previous)
        }
        assert_eq!(
            ceiling(
                &json!({"max_output_tokens":6000,"max_completion_tokens":4096}),
                "deepseek-flash",
                None
            ),
            Some(4096)
        );
        assert_eq!(
            ceiling(&json!({"max_output_tokens":65536}), "other", Some(8192)),
            Some(8191)
        );
        assert_eq!(
            ceiling(&json!({"max_completion_tokens":65536}), "other", None),
            Some(65536)
        );
        assert_eq!(
            ceiling(&json!({"max_completion_tokens":"8192"}), "other", None),
            None
        );
    }
    #[test]
    fn long_approved_payload_and_usage_are_checked_on_both_protocols() {
        for protocol in [CHAT, RESPONSES] {
            let r = remote("DeepSeek-V4.1-flash", protocol);
            let mut store = Registry {
                available: vec![Loopback {
                    route: r.clone(),
                    port: 443,
                }],
                ..Default::default()
            };
            assert!(
                store
                    .preview(r.id.clone(), "q".into(), MAX_HTTPS + 1)
                    .is_err()
            );
            let v = store.preview(r.id.clone(), "q".into(), 16384).unwrap();
            let (_, payload) = loopback::payload(&v).unwrap();
            assert_eq!(
                payload[if protocol == CHAT {
                    "max_tokens"
                } else {
                    "max_output_tokens"
                }],
                16384
            );
            let text = "橙".repeat(12000);
            let mut reply = if protocol == CHAT {
                json!({"model":r.model,"choices":[{"message":{"role":"assistant","content":text},"finish_reason":"stop"}],"usage":{"completion_tokens":13000}})
            } else {
                json!({"model":r.model,"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":text}]}],"usage":{"output_tokens":13000}})
            };
            assert_eq!(
                loopback::parse_reply(&v, reply.clone(), Instant::now())
                    .unwrap()
                    .text,
                text
            );
            reply["usage"] = json!({"output_tokens":16385,"completion_tokens":16385});
            assert!(loopback::parse_reply(&v, reply, Instant::now()).is_err());
        }
    }
}
