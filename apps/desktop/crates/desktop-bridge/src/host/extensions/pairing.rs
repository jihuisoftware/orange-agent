//! Local Orange Tools pairing. Neither the terminal code nor the session token
//! is a plugin descriptor, a tool argument, a model input or persistent state.
use super::*;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use reqwest::{Client, StatusCode, header};
use sha2::{Digest, Sha256};

pub(super) const SERVER: &str = "orange-tools-paired";
fn denied() -> BridgeError {
    failure("MCP_PAIRING")
}
fn parse_port(raw: &str) -> Result<u16> {
    raw.parse::<u16>()
        .ok()
        .filter(|p| *p >= 1024 && p.to_string() == raw)
        .ok_or_else(denied)
}
fn canonical(value: &str, size: usize) -> bool {
    B64.decode(value)
        .is_ok_and(|v| v.len() == size && B64.encode(v) == value)
}
fn parse(code: &str) -> Result<(u16, u16, &str, &str)> {
    if code.len() > 128 {
        return Err(denied());
    }
    let mut parts = code.trim().split('.');
    let mut next = || parts.next().ok_or_else(denied);
    if next()? != "ot2" {
        return Err(denied());
    }
    let (port, bootstrap, digest, secret) =
        (parse_port(next()?)?, parse_port(next()?)?, next()?, next()?);
    if port == bootstrap
        || !canonical(digest, 32)
        || !canonical(secret, 24)
        || parts.next().is_some()
    {
        return Err(denied());
    }
    Ok((port, bootstrap, digest, secret))
}
fn builder() -> reqwest::ClientBuilder {
    Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .connect_timeout(Duration::from_secs(3))
        .timeout(Duration::from_secs(6))
}
async fn bounded(mut r: reqwest::Response, limit: usize) -> Result<Vec<u8>> {
    if r.status() != StatusCode::OK
        || r.content_length()
            .is_none_or(|n| n == 0 || n > limit as u64)
    {
        return Err(denied());
    }
    let mut data = Vec::new();
    while let Some(chunk) = r.chunk().await.map_err(|_| denied())? {
        if data.len() + chunk.len() > limit {
            return Err(denied());
        }
        data.extend_from_slice(&chunk);
    }
    Ok(data)
}

#[derive(Clone)]
pub(super) struct Access {
    pub(super) id: String,
    pub(super) port: u16,
    pub(super) client: Client,
    started: Instant,
}
impl Access {
    pub(super) fn valid(&self) -> bool {
        self.started.elapsed() < Duration::from_secs(900)
    }
    async fn connect(id: String, code: String) -> Result<Self> {
        let (port, bootstrap, digest, secret) = parse(&code)?;
        let public = builder().build().map_err(|_| denied())?;
        let cert = bounded(
            public
                .get(format!("http://127.0.0.1:{bootstrap}/certificate"))
                .send()
                .await
                .map_err(|_| denied())?,
            4096,
        )
        .await?;
        if B64.encode(Sha256::digest(&cert)) != digest {
            return Err(denied());
        }
        let leaf = reqwest::Certificate::from_der(&cert).map_err(|_| denied())?;
        let tls = || {
            builder()
                .https_only(true)
                .tls_built_in_root_certs(false)
                .add_root_certificate(leaf.clone())
        };
        let started = Instant::now();
        let response = tls()
            .build()
            .map_err(|_| denied())?
            .post(format!("https://127.0.0.1:{port}/pair"))
            .bearer_auth(secret)
            .header(header::CONTENT_LENGTH, 0)
            .send()
            .await
            .map_err(|_| denied())?;
        let result = strict_json(&bounded(response, 128).await?).map_err(|_| denied())?;
        let token = result["token"]
            .as_str()
            .filter(|s| canonical(s, 32))
            .ok_or_else(denied)?;
        let mut auth =
            header::HeaderValue::from_str(&format!("Bearer {token}")).map_err(|_| denied())?;
        auth.set_sensitive(true);
        let mut headers = header::HeaderMap::new();
        headers.insert(header::AUTHORIZATION, auth);
        let client = tls()
            .default_headers(headers)
            .timeout(Duration::from_secs(25))
            .build()
            .map_err(|_| denied())?;
        Ok(Self {
            id,
            port,
            client,
            started,
        })
    }
    async fn control(&self, path: &str) -> bool {
        self.client
            .post(format!("https://127.0.0.1:{}/{path}", self.port))
            .timeout(Duration::from_secs(4))
            .header(header::CONTENT_LENGTH, 0)
            .send()
            .await
            .is_ok_and(|r| r.status() == StatusCode::NO_CONTENT)
    }
}

impl Registry {
    fn clear_sessions(&mut self) {
        self.scan = None;
        self.discovered = None;
        self.catalog.clear();
        self.pending = None;
        self.batch.clear();
        self.output = None;
        if let Some(f) = &self.flight {
            f.stop.send_replace(true);
        }
    }
    pub(super) fn access_for(&self, port: u16) -> Result<Option<Access>> {
        match self.access.as_ref().filter(|v| v.port == port) {
            Some(v) if v.valid() => Ok(Some(v.clone())),
            Some(_) => Err(denied()),
            None => Ok(None),
        }
    }
    pub(super) fn binding(&self, tool: &ExtensionTool) -> Result<Option<Access>> {
        let grant = self.access_for(tool.port)?;
        if (tool.server == SERVER) != grant.is_some() {
            return Err(denied());
        }
        Ok(grant)
    }
}

pub(crate) async fn begin(handle: String) -> Result<String> {
    local(&handle, |h| {
        let s = &mut h.extensions;
        if s.access.as_ref().is_some_and(Access::valid) {
            return Err(failure("MCP_BUSY"));
        }
        s.access = None;
        s.clear_sessions();
        let id = key();
        s.pairing = Some(id.clone());
        Ok(id)
    })
    .await
}
pub(crate) async fn connect(handle: String, id: String, code: String) -> Result<u16> {
    let check = id.clone();
    local(&handle, move |h| {
        let s = &h.extensions;
        if s.pairing.as_ref() != Some(&check) || s.access.is_some() {
            return Err(denied());
        }
        Ok(())
    })
    .await?;
    let grant = Access::connect(id.clone(), code).await?;
    let copy = grant.clone();
    let saved = local(&handle, move |h| {
        let s = &mut h.extensions;
        if s.pairing.as_ref() != Some(&id) || s.access.is_some() {
            return Err(changed());
        }
        s.clear_sessions();
        s.pairing = None;
        let port = copy.port;
        s.access = Some(copy);
        Ok(port)
    })
    .await;
    if saved.is_err() {
        grant.control("revoke").await;
    }
    saved
}
pub(crate) async fn disconnect(handle: String, id: String) -> Result<bool> {
    let access = local(&handle, move |h| {
        let s = &mut h.extensions;
        if s.pairing.as_ref() == Some(&id) {
            s.pairing = None;
            return Ok(None);
        }
        if s.access.as_ref().is_none_or(|a| a.id != id) {
            return Err(changed());
        }
        s.clear_sessions();
        Ok(s.access.take())
    })
    .await?;
    Ok(match access {
        Some(a) => a.control("revoke").await,
        None => false,
    })
}
pub(crate) async fn check(handle: String, id: String) -> Result<()> {
    let check = id.clone();
    let grant = local(&handle, move |h| {
        h.extensions
            .access
            .as_ref()
            .filter(|a| a.id == check)
            .cloned()
            .ok_or_else(denied)
    })
    .await?;
    if !grant.valid() || !grant.control("check").await {
        let _ = disconnect(handle, id).await;
        return Err(denied());
    }
    local(&handle, move |h| {
        h.extensions
            .access
            .as_ref()
            .filter(|a| a.id == id && a.valid())
            .map(|_| ())
            .ok_or_else(denied)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_canonical_distinct_unprivileged_loopback_ports_and_exact_keys() {
        let good = format!(
            "ot2.43148.32001.{}.{}",
            B64.encode([1; 32]),
            B64.encode([2; 24])
        );
        assert_eq!(parse(&good).expect("parse test data").0, 43148);
        for broken in [
            good.replace("ot2", "ot1"),
            good.replace("43148", "443"),
            good.replace("32001", "43148"),
            good.replace("43148", "043148"),
            good.replace("32001", "service"),
            format!("{good}="),
            format!("{good}."),
            good[..good.len() - 1].to_string(),
            good.replace("43148", "65536"),
        ] {
            assert!(parse(&broken).is_err());
        }
    }
}
