use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use reqwest::{Client, header};
use serde_json::Value;
#[cfg(test)]
mod tests;

const ORIGIN: &str = "https://api.github.com";
const LIMIT: usize = 2 * 1024 * 1024;
const PAGE: usize = 10;

pub(super) fn visible(s: &str) -> bool {
    !s.chars().any(|c|c.is_control()||matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'|'\u{200b}'..='\u{200f}'|'\u{2028}'|'\u{2029}'))
}

fn schema() -> BridgeError {
    failure("GITHUB_SCHEMA")
}
fn large() -> BridgeError {
    failure("GITHUB_LIMIT")
}
fn network(e: reqwest::Error) -> BridgeError {
    failure(if e.is_timeout() && e.is_connect() {
        "GITHUB_CONNECT_TIMEOUT"
    } else if e.is_timeout() {
        "GITHUB_TIMEOUT"
    } else {
        "GITHUB_NETWORK"
    })
}

fn credential(authenticated: bool, value: Option<String>) -> Result<Option<header::HeaderValue>> {
    match value {
        None if !authenticated => Ok(None),
        Some(s)
            if authenticated
                && (32..=256).contains(&s.len())
                && s.starts_with("github_pat_")
                && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') =>
        {
            let mut h =
                header::HeaderValue::from_str(&format!("Bearer {s}")).map_err(|_| invalid())?;
            h.set_sensitive(true);
            Ok(Some(h))
        }
        _ => Err(failure("GITHUB_TOKEN")),
    }
}

fn check_status(code: u16, h: &header::HeaderMap) -> Result<()> {
    Err(failure(match code {
        200 => return Ok(()),
        429 => "GITHUB_RATE",
        403 if h.contains_key("retry-after")
            || h.get("x-ratelimit-remaining").is_some_and(|v| v == "0") =>
        {
            "GITHUB_RATE"
        }
        401 | 403 => "GITHUB_DENIED",
        404 => "GITHUB_MISSING",
        300..=399 => "GITHUB_REDIRECT",
        409 | 422 => "GITHUB_OBJECT",
        _ => "GITHUB_SERVICE",
    }))
}

struct Session {
    client: Client,
    authorization: Option<header::HeaderValue>,
    requests: u32,
    #[cfg(test)]
    fixture: Option<String>,
}

impl Session {
    fn new(p: &GithubReadReview, token: Option<String>) -> Result<Self> {
        let authorization = credential(p.authenticated, token)?;
        let client = Client::builder()
            .https_only(true)
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(12))
            .user_agent("Orange-Agent-Desktop/2.0")
            .build()
            .map_err(network)?;
        Ok(Self {
            client,
            authorization,
            requests: 0,
            #[cfg(test)]
            fixture: None,
        })
    }

    async fn get(
        &mut self,
        p: &GithubReadReview,
        repo: &str,
        route: &str,
    ) -> Result<(Value, bool)> {
        if !p.repositories.iter().any(|r| r == repo) || self.requests >= p.max_requests {
            return Err(invalid());
        }
        let origin = ORIGIN;
        #[cfg(test)]
        let origin = self.fixture.as_deref().unwrap_or(origin);
        let mut request = self
            .client
            .get(format!("{origin}/repos/{repo}{route}"))
            .header(header::ACCEPT, "application/vnd.github+json")
            .header("X-GitHub-Api-Version", "2026-03-10");
        if let Some(value) = &self.authorization {
            request = request.header(header::AUTHORIZATION, value.clone())
        }
        self.requests += 1;
        let mut r = request.send().await.map_err(network)?;
        check_status(r.status().as_u16(), r.headers())?;
        let mime = r
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(';').next())
            .ok_or_else(schema)?;
        if !matches!(mime, "application/json" | "application/vnd.github+json") {
            return Err(schema());
        }
        // Only expose pagination availability. Every next page needs a new
        // preview and its URL is rebuilt from the original repository scope.
        let more = r
            .headers()
            .get_all(header::LINK)
            .iter()
            .any(|v| v.to_str().is_ok_and(|s| s.contains("rel=\"next\"")));
        if r.content_length().is_some_and(|n| n > LIMIT as u64) {
            return Err(large());
        }
        let mut buf = vec![];
        while let Some(chunk) = r.chunk().await.map_err(network)? {
            if chunk.len() > LIMIT - buf.len() {
                return Err(large());
            }
            buf.extend_from_slice(&chunk);
        }
        let value = super::super::extensions::unique_json(&buf).ok_or_else(schema)?;
        Ok((value, more))
    }
}

fn string<'a>(v: &'a Value, name: &str) -> Result<&'a str> {
    v.get(name).and_then(Value::as_str).ok_or_else(schema)
}
fn label(v: &Value, name: &str) -> Result<String> {
    let s = string(v, name)?;
    if !visible(s) || s.trim().is_empty() || s.len() > 1024 {
        return Err(schema());
    }
    Ok(s.to_string())
}
fn prefix(s: &str, max: usize) -> &str {
    &s[..s.floor_char_boundary(max)]
}
fn text(v: &Value, key: &str) -> Result<(String, bool)> {
    let raw = match v.get(key) {
        Some(Value::Null) => "",
        Some(Value::String(s)) => s,
        _ => return Err(schema()),
    };
    let clean: String = raw
        .replace("\r\n", "\n")
        .chars()
        .map(|ch| match ch {
            '\n' | '\t' => ch,
            _ if ch.is_control()
                || matches!(ch,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}') =>
            {
                '\u{fffd}'
            }
            _ => ch,
        })
        .collect();
    Ok((prefix(&clean, 32768).to_owned(), clean.len() > 32768))
}
fn repo_row(repo: &str, v: &Value, authenticated: bool) -> Result<GithubRecord> {
    let name = label(v, "full_name")?;
    let private = v["private"].as_bool().ok_or_else(schema)?;
    if !name.eq_ignore_ascii_case(repo) || (!authenticated && private) {
        return Err(schema());
    }
    let (text, truncated) = text(v, "description")?;
    Ok(GithubRecord {
        repository: repo.into(),
        title: name,
        number: 0,
        state: if private { "private" } else { "public" }.into(),
        text,
        truncated,
    })
}
fn issue_row(
    repo: &str,
    v: &Value,
    pull: bool,
    expected: Option<u32>,
) -> Result<Option<GithubRecord>> {
    let number = u32::try_from(v["number"].as_u64().ok_or_else(schema)?).map_err(|_| schema())?;
    let group = if pull { "pulls" } else { "issues" };
    let url = format!("{ORIGIN}/repos/{repo}/{group}/{number}");
    if number == 0
        || expected.is_some_and(|n| n != number)
        || !string(v, "url")?.eq_ignore_ascii_case(&url)
    {
        return Err(schema());
    }
    if !pull && v.get("pull_request").is_some() {
        if expected.is_some() {
            return Err(failure("GITHUB_IS_PULL"));
        }
        return Ok(None);
    }
    let state = label(v, "state")?;
    if !matches!(state.as_str(), "open" | "closed") {
        return Err(schema());
    }
    let (text, truncated) = if expected.is_some() {
        text(v, "body")?
    } else {
        (String::new(), false)
    };
    Ok(Some(GithubRecord {
        repository: repo.into(),
        title: label(v, "title")?,
        number,
        state,
        text,
        truncated,
    }))
}

fn oid(s: &str) -> bool {
    s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit())
}
async fn file(session: &mut Session, p: &GithubReadReview, repo: &str) -> Result<GithubRecord> {
    let mut tree = p.revision.clone();
    let mut parts = p.target.split('/').peekable();
    let mut size = 0;
    while let Some(part) = parts.next() {
        let (data, _) = session.get(p, repo, &format!("/git/trees/{tree}")).await?;
        let id = string(&data, "sha")?;
        if !oid(id) || data["truncated"] != false {
            return Err(schema());
        }
        if tree != p.revision && id != tree {
            return Err(schema());
        }
        let mut matches = data["tree"]
            .as_array()
            .ok_or_else(schema)?
            .iter()
            .filter(|v| v["path"] == part);
        let entry = matches.next().ok_or_else(|| failure("GITHUB_MISSING"))?;
        if matches.next().is_some() {
            return Err(schema());
        }
        let sha = string(entry, "sha")?;
        if !oid(sha) {
            return Err(schema());
        }
        if parts.peek().is_some() {
            if entry["mode"] != "040000" || entry["type"] != "tree" {
                return Err(failure("GITHUB_FILE"));
            }
        } else {
            if !matches!(string(entry, "mode")?, "100644" | "100755") || entry["type"] != "blob" {
                return Err(failure("GITHUB_FILE"));
            }
            size = entry["size"].as_u64().ok_or_else(schema)?;
            if size > 32768 {
                return Err(large());
            }
        }
        tree = sha.into();
    }
    let (blob, _) = session.get(p, repo, &format!("/git/blobs/{tree}")).await?;
    if blob["sha"] != tree || blob["encoding"] != "base64" || blob["size"] != size {
        return Err(schema());
    }
    let bytes = STANDARD
        .decode(string(&blob, "content")?.replace(['\n', '\r'], ""))
        .map_err(|_| schema())?;
    if bytes.len() as u64 != size {
        return Err(schema());
    }
    // Check Git's object identifier in addition to relying on HTTPS.
    let mut hash = ring::digest::Context::new(&ring::digest::SHA1_FOR_LEGACY_USE_ONLY);
    hash.update(format!("blob {size}\0").as_bytes());
    hash.update(&bytes);
    if hex::encode(hash.finish().as_ref()) != tree {
        return Err(schema());
    }
    let text = String::from_utf8(bytes).map_err(|_| failure("GITHUB_FILE"))?;
    if !text.split(['\r', '\n', '\t']).all(visible) {
        return Err(failure("GITHUB_FILE"));
    }
    Ok(GithubRecord {
        repository: repo.into(),
        title: p.target.clone(),
        number: 0,
        state: tree,
        text,
        truncated: false,
    })
}

async fn execute(session: &mut Session, p: &GithubReadReview) -> Result<GithubReadResult> {
    if validate(p)? != p.max_requests {
        return Err(invalid());
    }
    let repo = &p.repositories[0];
    let mut records = vec![];
    let mut has_next = false;
    let pull = p.action.ends_with("pull_request") || p.action.ends_with("pull_requests");
    let name = if pull { "pulls" } else { "issues" };
    match p.action.as_str() {
        "list_repositories" => {
            for repo in &p.repositories {
                let (v, _) = session.get(p, repo, "").await?;
                records.push(repo_row(repo, &v, p.authenticated)?)
            }
        }
        "read_file" => records.push(file(session, p, repo).await?),
        "list_issues" | "list_pull_requests" => {
            let (v, next) = session
                .get(
                    p,
                    repo,
                    &format!("/{name}?state=open&per_page={PAGE}&page={}", p.page),
                )
                .await?;
            let rows = v
                .as_array()
                .filter(|v| v.len() <= PAGE)
                .ok_or_else(schema)?;
            for row in rows {
                if let Some(record) = issue_row(repo, row, pull, None)? {
                    records.push(record)
                }
            }
            has_next = next && p.page < 1000;
        }
        "read_issue" | "read_pull_request" => {
            let (v, _) = session
                .get(p, repo, &format!("/{name}/{}", p.target))
                .await?;
            records.push(
                issue_row(
                    repo,
                    &v,
                    pull,
                    Some(p.target.parse().map_err(|_| invalid())?),
                )?
                .ok_or_else(schema)?,
            );
        }
        _ => return Err(invalid()),
    }
    let mut excerpt = String::new();
    for record in &records {
        let content = format!("{}\n{}\n", record.title, record.text);
        excerpt.push_str(prefix(&content, 1600 - excerpt.len()));
        if excerpt.len() >= 1600 {
            break;
        }
    }
    if let Some(auth) = &session.authorization {
        let token = auth
            .to_str()
            .map_err(|_| invalid())?
            .strip_prefix("Bearer ")
            .ok_or_else(invalid)?;
        if records
            .iter()
            .any(|v| v.text.contains(token) || v.title.contains(token))
        {
            return Err(schema());
        }
    }
    Ok(GithubReadResult {
        id: p.id.clone(),
        records,
        requests: session.requests,
        has_next,
        excerpt,
    })
}

pub(super) async fn fetch(p: &GithubReadReview, token: Option<String>) -> Result<GithubReadResult> {
    execute(&mut Session::new(p, token)?, p).await
}
