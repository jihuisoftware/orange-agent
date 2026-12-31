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
            origin: origin.to_string(),
            domain: domain.into(),
            protocol: protocol.into(),
            nonce,
            key_stamp,
        })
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
        let client = self.connection(key).await?;
        let current = self.catalog(&client).await?;
        if !current.contains(&v.route)
            || p.issued.elapsed() >= Duration::from_secs(TTL as u64)
            || v.expires_unix.parse::<i64>().map_err(|_| stale())? <= runs::now()?
        {
            return Err(stale());
        }
        let (path, body) = loopback::payload(v)?;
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
        let receipt = loopback::parse_reply(
            v,
            loopback::bounded_bytes(response, 8 * 1024 * 1024).await?,
            start,
        )?;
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
