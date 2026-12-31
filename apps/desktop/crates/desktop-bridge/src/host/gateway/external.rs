//! Explicit personal HTTPS endpoint. Credentials stay out of the journal,
//! route metadata, errors and prompts. Never forward, retry or probe on open.
use super::*;
use reqwest::{
    Client,
    header::{AUTHORIZATION, HeaderValue},
};
use std::net::{IpAddr, SocketAddr};

#[derive(Clone)]
pub(super) struct Binding {
    origin: String,
    domain: String,
    protocol: String,
    nonce: String,
    key_stamp: String,
    saved_model: Option<String>,
}
fn domain(origin: &str) -> Result<&str> {
    let host = origin.strip_prefix("https://").ok_or_else(invalid)?;
    if host.len() > 253
        || !host.contains('.')
        || host.split('.').any(|s| {
            s.is_empty()
                || s.len() > 63
                || s.starts_with('-')
                || s.ends_with('-')
                || !s
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        })
        || matches!(
            host.rsplit('.').next(),
            Some("internal" | "local" | "localhost" | "lan" | "home" | "onion")
        )
    {
        return Err(invalid());
    }
    let parsed = reqwest::Url::parse(origin).map_err(|_| invalid())?;
    if parsed.domain() != Some(host) || parsed.port().is_some() {
        return Err(invalid());
    }
    Ok(host)
}
fn public(addr: IpAddr) -> bool {
    match addr {
        IpAddr::V4(ip) => {
            let [a, b, c, _] = ip.octets();
            !(ip.is_loopback()
                || ip.is_private()
                || ip.is_link_local()
                || ip.is_documentation()
                || a == 0
                || a >= 224
                || a == 100 && (64..128).contains(&b)
                || a == 198 && (18..20).contains(&b)
                || a == 192 && (b == 0 && c == 0 || b == 88 && c == 99))
        }
        IpAddr::V6(ip) => {
            let [a, b, ..] = ip.segments();
            (0x2000..0x4000).contains(&a)
                && a != 0x2002
                && a != 0x3fff
                && !(a == 0x2001 && (b < 0x200 || b == 0xdb8))
        }
    }
}
impl Binding {
    pub(super) fn new(origin: &str, protocol: &str, key: &str) -> Result<Self> {
        let domain = domain(origin)?;
        if !matches!(protocol, CHAT | RESPONSES)
            || key.len() > 2048
            || !key.bytes().all(|b| b.is_ascii_graphic())
        {
            return Err(invalid());
        }
        let nonce = Uuid::new_v4().to_string();
        let key_stamp = orange_agent_host::journal::fingerprint(&[&nonce, key]);
        Ok(Self {
            saved_model: None,
            origin: origin.to_string(),
            domain: domain.into(),
            protocol: protocol.into(),
            nonce,
            key_stamp,
        })
    }
    pub(super) fn saved(route: &TextRoute, provider: &str, key: &str) -> Result<Self> {
        let mut binding = Self::new(&route.endpoint, &route.protocol, key)?;
        let model = format!("https:{provider}:{}", route.id);
        if !external_model(&model)
            || route.location != "https"
            || !route.needs_approval
            || route.permits_references
            || route.backend != "OpenAI-compatible"
            || !loopback::text_model_name(&route.model)
            || !orange_protocol::valid_digest(&route.identity)
            || route
                .context_tokens
                .is_some_and(|c| !(128..=16_777_216).contains(&c))
        {
            return Err(invalid());
        }
        limits::check(route.max_output)?;
        // Reconstruct the original v1 catalog identity. Metadata that narrows
        // the effective limit is checked separately at dispatch.
        let mut original = route.clone();
        original.id.clear();
        original.max_output = original.max_output.min(MAX);
        // A smaller context or max_completion_tokens may further narrow
        // the original advertised limit after pinning (at most 512).
        if !(original.max_output..=MAX).any(|n| {
            original.max_output = n;
            pin(original.clone()).is_ok_and(|candidate| candidate.id == route.id)
        }) {
            return Err(stale());
        }
        binding.saved_model = Some(model);
        Ok(binding)
    }

    pub(super) fn origin(&self) -> &str {
        &self.origin
    }
    fn credentials(&self, key: &str) -> Result<Option<HeaderValue>> {
        if key.len() > 2048
            || orange_agent_host::journal::fingerprint(&[&self.nonce, key]) != self.key_stamp
        {
            return Err(stale());
        }
        if key.is_empty() {
            return Ok(None);
        }
        let mut auth = HeaderValue::from_str(&format!("Bearer {key}")).map_err(|_| invalid())?;
        auth.set_sensitive(true);
        Ok(Some(auth))
    }
    async fn connection(&self, key: &str) -> Result<Client> {
        let auth = self.credentials(key)?;
        let addresses: Vec<SocketAddr> = tokio::time::timeout(
            Duration::from_secs(6),
            tokio::net::lookup_host((self.domain.as_str(), 443)),
        )
        .await
        .map_err(|_| failure("ROUTE_OFFLINE"))?
        .map_err(|_| failure("ROUTE_OFFLINE"))?
        .collect();
        if addresses.is_empty() || addresses.iter().any(|a| !public(a.ip())) {
            return Err(failure("ROUTE_DENIED"));
        }
        let mut headers = reqwest::header::HeaderMap::new();
        if let Some(value) = auth {
            headers.insert(AUTHORIZATION, value);
        }
        Client::builder()
            .https_only(true)
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .resolve_to_addrs(&self.domain, &addresses)
            .retry(reqwest::retry::never())
            .default_headers(headers)
            .connect_timeout(Duration::from_secs(6))
            .timeout(Duration::from_secs(90))
            .build()
            .map_err(|_| failure("ROUTE_OFFLINE"))
    }
    async fn catalog(&self, c: &Client) -> Result<Vec<TextRoute>> {
        let response = c
            .get(format!("{}/v1/models", self.origin))
            .timeout(Duration::from_secs(10))
            .send()
            .await
            .map_err(|_| failure("ROUTE_OFFLINE"))?;
        loopback::catalog_for(
            &self.origin,
            "https",
            &self.protocol,
            loopback::bounded(response).await?,
        )
    }
    pub(super) async fn models(&self, key: &str) -> Result<Vec<TextRoute>> {
        self.catalog(&self.connection(key).await?).await
    }
    pub(super) async fn send(&self, p: &Pending, key: &str, handle: &str) -> Result<TextReceipt> {
        let v = &p.view;
        if v.route.location != "https"
            || v.route.endpoint != self.origin
            || v.route.protocol != self.protocol
            || !v.route.needs_approval
            || v.route.permits_references
        {
            return Err(stale());
        }
        if let Some(expected) = &self.saved_model
            && p.work
                .as_ref()
                .is_none_or(|w| w.goal || &w.model != expected)
        {
            return Err(stale());
        }
        let client = self.connection(key).await?;
        // A saved studio turn already has an authenticated local catalog
        // snapshot. Temporary endpoints and goal approvals still recheck live.
        if self.saved_model.is_none() && !self.catalog(&client).await?.contains(&v.route) {
            return Err(stale());
        }
        if p.issued.elapsed() >= Duration::from_secs(TTL as u64)
            || v.expires_unix.parse::<i64>().map_err(|_| stale())? <= runs::now()?
        {
            return Err(stale());
        }
        let (path, mut body) = loopback::payload(v)?;
        if let Some(w) = &p.work
            && !w.goal
            && !w.selection.ordinals.is_empty()
        {
            let messages = super::super::studio::long_context::messages(
                &v.question,
                w.selection.ordinals.len(),
            )?;
            body[if v.route.protocol == CHAT {
                "messages"
            } else {
                "input"
            }] = messages;
        }
        let reserved = if let Some(work) = &p.work {
            let rev = if work.goal {
                super::super::goals::reserve_external(handle.into(), work.clone(), v.clone())
                    .await?
            } else {
                super::super::studio::reserve_external(handle.into(), work.clone(), v.clone())
                    .await?
            };
            Some((work.clone(), rev))
        } else {
            None
        };
        if p.issued.elapsed() >= Duration::from_secs(TTL as u64) {
            return Err(stale());
        }
        let live = match &reserved {
            Some((work, revision)) if !work.goal => {
                body["stream"] = json!(true);
                if v.route.protocol == CHAT {
                    body["stream_options"] = json!({"include_usage":true});
                }
                Some(
                    super::super::studio::external_stream::Live::start(
                        handle,
                        work,
                        revision,
                        &v.request_id,
                    )
                    .await?,
                )
            }
            _ => None,
        };
        let start = Instant::now();
        let response = client
            .post(format!("{}/{path}", self.origin))
            .timeout(Duration::from_secs(
                (90 + u64::from(v.output_limit) / 8).min(7200),
            ))
            .json(&body)
            .send()
            .await
            .map_err(|_| failure("ROUTE_UNCONFIRMED"))?;
        let receipt = if let Some(live) = live {
            match super::stream::receive(v, response, &live, start).await {
                Err(e) if e.code == "ROUTE_OUTPUT_LIMIT" => {
                    if let Some((w, rev)) = &reserved {
                        super::super::studio::change_session(
                            handle.into(),
                            w.record.clone(),
                            rev.clone(),
                            "retain_fragment".into(),
                            String::new(),
                        )
                        .await?;
                    }
                    return Err(e);
                }
                other => other?,
            }
        } else {
            loopback::parse_reply(
                v,
                loopback::bounded_bytes(response, 8 * 1024 * 1024).await?,
                start,
            )?
        };
        if let Some((work, rev)) = reserved {
            if work.goal {
                super::super::goals::finish_external(handle.into(), work, rev, receipt.clone())
                    .await?
            } else {
                super::super::studio::finish_external(handle.into(), work, rev, receipt.clone())
                    .await?
            }
        }
        Ok(receipt)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cached_chat_reconstructs_pinned_catalog_identity() {
        let id = Uuid::new_v4().to_string();
        let mut routes=loopback::catalog_for("https://api.example.org","https",CHAT,
          json!({"data":[{"id":"alpha","max_output_tokens":256,"max_completion_tokens":128},{"id":"beta"}]})).unwrap();
        for route in &mut routes {
            let saved = Binding::saved(route, &id, "fixture").unwrap();
            assert!(saved.credentials("different").is_err());
            assert!(Binding::saved(route, "wrong", "fixture").is_err());
            assert!(
                Binding::saved(
                    &TextRoute {
                        model: "other".into(),
                        ..route.clone()
                    },
                    &id,
                    "fixture"
                )
                .is_err()
            );
            assert!(
                Binding::saved(
                    &TextRoute {
                        permits_references: true,
                        ..route.clone()
                    },
                    &id,
                    "fixture"
                )
                .is_err()
            );
            assert!(
                Binding::saved(
                    &TextRoute {
                        endpoint: "https://other.example.org".into(),
                        ..route.clone()
                    },
                    &id,
                    "fixture"
                )
                .is_err()
            );
        }
    }
    #[test]
    fn exact_origin_only_no_inline_secrets_or_non_public_targets() {
        for unsafe_url in [
            "http://example.com",
            "https://127.0.0.1",
            "https://0x7f.1",
            "https://example.com:444",
            "https://a@b.cc",
            "https://a.local",
            "https://example.org/v1",
            "https://example.org?query",
        ] {
            assert!(domain(unsafe_url).is_err());
        }
        for private in [
            "127.0.0.1",
            "10.0.0.1",
            "100.65.0.1",
            "172.16.0.1",
            "169.254.0.1",
            "::1",
            "::ffff:127.0.0.1",
            "2001:db8::a",
            "fd00::a",
        ] {
            assert!(!public(private.parse().unwrap()));
        }
        assert!(public("1.1.1.1".parse().unwrap()));
        assert!(Binding::new("https://example.org", OLLAMA, "").is_err());
        assert!(Binding::new("https://example.org", CHAT, "a\nb").is_err());
    }
    #[test]
    fn reviewed_origin_and_secret_are_bound_without_persisting_credentials() {
        let origin = "https://api.example.org";
        let binding = Binding::new(origin, RESPONSES, "fixture-token").unwrap();
        assert!(binding.credentials("different").is_err());
        assert!(
            binding
                .credentials("fixture-token")
                .unwrap()
                .unwrap()
                .is_sensitive()
        );
        let catalog = json!({"data":[{"id":"model-a"}]});
        let route = loopback::catalog_for(origin, "https", RESPONSES, catalog.clone())
            .unwrap()
            .remove(0);
        let changed =
            loopback::catalog_for("https://other.example.org", "https", RESPONSES, catalog)
                .unwrap()
                .remove(0);
        assert_ne!(route.id, changed.id);
        let mut registry = Registry {
            external: Some(binding),
            available: vec![Loopback {
                route: route.clone(),
                port: 443,
            }],
            ..Default::default()
        };
        let review = registry
            .preview(route.id, "one approved turn".into(), 128)
            .unwrap();
        let (_path, body) = loopback::payload(&review).unwrap();
        assert_eq!(body["store"], false);
        assert!(body.get("tools").is_none());
        assert!(!body.to_string().contains("fixture-token"));
        assert!(registry.take(&review.request_id, &review.digest).is_ok());
        assert!(registry.take(&review.request_id, &review.digest).is_err());
    }
}
