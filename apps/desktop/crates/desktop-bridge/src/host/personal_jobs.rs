use super::{account, failure};
use crate::{
    actor,
    api::{host::BridgeError, personal_jobs::PersonalJobStatus},
};
use orange_protocol::{
    JobView,
    personal_job::{JobBookmark, PersonalSession},
    valid_id,
};
use reqwest::{Client, Url, header};
use rusqlite::{Connection, OpenFlags, OptionalExtension, params};
use serde::{Deserialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use std::path::Path;
use uuid::Uuid;

const ENDPOINT: &str = "/api/v1/automation/job-recovery";
static READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(4);
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Identity {
    owner_id: String,
    user_id: String,
    scope: String,
}
struct Access {
    client: Client,
    origin: Url,
    header: header::HeaderValue,
    service: String,
    identity: Identity,
    ticket: Uuid,
}
type Result<T> = std::result::Result<T, BridgeError>;

fn valid(v: &str) -> bool {
    valid_id(v) && !matches!(v, "." | "..")
}
fn invalid() -> BridgeError {
    failure("JOB_RESPONSE_INVALID")
}
fn storage<T>(_: T) -> BridgeError {
    failure("JOB_BOOKMARK_UNAVAILABLE")
}
fn changed() -> BridgeError {
    failure("JOB_SESSION_CHANGED")
}

struct Entry {
    job: String,
    bookmark: JobBookmark,
}
fn check_db_files(root: &Path, filename: &str) -> Result<()> {
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let path = root.join(format!("{filename}{suffix}"));
        if let Ok(m) = path.symlink_metadata() {
            if !m.is_file() {
                return Err(storage(()));
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                if m.nlink() != 1 || m.mode() & 0o077 != 0 {
                    return Err(storage(()));
                }
            }
        }
    }
    Ok(())
}

pub(super) fn read_only(root: &Path) -> Result<Connection> {
    let name = "personal-jobs.sqlite";
    check_db_files(root, name)?;
    let conn = Connection::open_with_flags(
        root.join(name),
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )
    .map_err(storage)?;
    conn.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;")
        .map_err(storage)?;
    Ok(conn)
}

pub(super) fn private_db(root: &Path, filename: &str) -> Result<Connection> {
    check_db_files(root, filename)?;
    let file = root.join(filename);
    let mut options = std::fs::OpenOptions::new();
    options.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    match options.open(&file) {
        Ok(_) => (),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => (),
        Err(e) => return Err(storage(e)),
    }
    let conn = Connection::open_with_flags(
        file,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )
    .map_err(storage)?;
    Ok(conn)
}
pub(super) fn open(root: &Path) -> Result<Connection> {
    let conn = private_db(root, "personal-jobs.sqlite")?;
    conn.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA secure_delete=ON;
       CREATE TABLE IF NOT EXISTS personal_job_bookmarks(
       scope TEXT PRIMARY KEY, job TEXT NOT NULL, bookmark TEXT NOT NULL CHECK(length(bookmark)<=8192)
       ) WITHOUT ROWID;").map_err(storage)?;
    Ok(conn)
}
fn load(db: &Connection, key: &str) -> Result<Option<Entry>> {
    let row: Option<(String, String)> = db
        .query_row(
            "SELECT job,bookmark FROM personal_job_bookmarks WHERE scope=?1",
            [key],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(storage)?;
    row.map(|(job, bytes)| {
        if !valid(&job) || bytes.len() > 8192 {
            return Err(storage(()));
        }
        Ok(Entry {
            job,
            bookmark: serde_json::from_str(&bytes).map_err(storage)?,
        })
    })
    .transpose()
}
fn save(db: &Connection, key: &str, job: &str, bookmark: &JobBookmark) -> Result<()> {
    let bytes = serde_json::to_string(bookmark).map_err(storage)?;
    db.execute(
        "INSERT INTO personal_job_bookmarks(scope,job,bookmark) VALUES(?1,?2,?3)
        ON CONFLICT(scope) DO UPDATE SET job=excluded.job,bookmark=excluded.bookmark",
        params![key, job, bytes],
    )
    .map_err(storage)?;
    Ok(())
}
pub(super) async fn get<T: DeserializeOwned>(
    client: &Client,
    url: Url,
    auth: &header::HeaderValue,
    versioned: bool,
) -> Result<(T, String)> {
    let mut response = client
        .get(url)
        .header(header::AUTHORIZATION, auth.clone())
        .header(header::ACCEPT, "application/json")
        .send()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?;
    if response.status().as_u16() != 200 {
        return Err(failure(match response.status().as_u16() {
            401 => "ACCOUNT_KEY_INACTIVE",
            403 => "ACCOUNT_SCOPE_DENIED",
            404 => "JOB_NOT_FOUND",
            _ => "ACCOUNT_READ_UNCONFIRMED",
        }));
    }
    account::check_ledger(&response)?;
    if response.content_length().is_some_and(|n| n > 16384)
        || response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(';').next())
            != Some("application/json")
    {
        return Err(invalid());
    }
    let version = if versioned {
        let mut versions = response.headers().get_all("x-orange-job-version").iter();
        let value = versions
            .next()
            .and_then(|v| v.to_str().ok())
            .ok_or_else(invalid)?
            .to_owned();
        if versions.next().is_some() {
            return Err(invalid());
        }
        value
    } else {
        String::new()
    };
    let mut body = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?
    {
        if chunk.len() > 16384 - body.len() {
            return Err(invalid());
        }
        body.extend_from_slice(&chunk);
    }
    Ok((
        serde_json::from_slice(&body).map_err(|_| invalid())?,
        version,
    ))
}

impl Access {
    async fn authenticate(handle: &str, credential: String, pem: Option<String>) -> Result<Self> {
        let ticket = Uuid::new_v4();
        let id = handle.to_owned();
        let reference = credential.strip_prefix("paired:").map(str::to_owned);
        let pair = actor::call(id.clone(), move |registry, _| {
            let host = registry.current(&id)?;
            let pair = if let Some(reference) = reference {
                Some(
                    host.job_login
                        .as_ref()
                        .filter(|p| p.active && p.reference == reference)
                        .ok_or_else(changed)?
                        .clone(),
                )
            } else {
                None
            };
            host.job_read = Some(ticket);
            Ok(pair)
        })
        .await?;
        let (mut origin, endpoint) = account::profile()?;
        let (client, header, service) = if let Some(pair) = pair {
            if pem.is_some() {
                return Err(changed());
            }
            (pair.client, pair.header, pair.service)
        } else {
            let header = account::authorization(&credential, "oj1.")?;
            let client = account::transport(pem.as_deref(), &endpoint)?;
            (client, header, binding(&endpoint.origin, pem.as_deref()))
        };
        origin.set_path(ENDPOINT);
        let (identity, _) = get::<Identity>(&client, origin.clone(), &header, false).await?;
        if identity.scope != "jobs:read" || !valid(&identity.user_id) || !valid(&identity.owner_id)
        {
            return Err(invalid());
        }
        Ok(Self {
            client,
            origin,
            header,
            service,
            identity,
            ticket,
        })
    }
    fn key(&self) -> String {
        hex::encode(Sha256::digest(
            format!(
                "{}\n{}\n{}",
                self.service, self.identity.user_id, self.identity.owner_id
            )
            .as_bytes(),
        ))
    }
    fn session(&self) -> PersonalSession<'_> {
        PersonalSession {
            service_sha256: &self.service,
            user_id: &self.identity.user_id,
            personal_owner_id: &self.identity.owner_id,
            generation: (self.ticket.as_u128() as u64).max(1),
        }
    }
}
async fn with_db<T: Send + 'static>(
    handle: &str,
    ticket: Uuid,
    op: impl FnOnce(&Connection) -> Result<T> + Send + 'static,
) -> Result<T> {
    let id = handle.to_owned();
    actor::call(id.clone(), move |registry, _| {
        let host = registry.current(&id)?;
        if host.job_read != Some(ticket) {
            return Err(changed());
        }
        op(&open(&host.root)?)
    })
    .await
}

pub(crate) async fn clear(handle: String) -> Result<()> {
    actor::call(handle.clone(), move |registry, _| {
        registry.current(&handle)?.job_read = None;
        Ok(())
    })
    .await
}
pub(crate) async fn forget(
    handle: String,
    credential: String,
    pem: Option<String>,
    job: String,
) -> Result<()> {
    let _permit = READS
        .try_acquire()
        .map_err(|_| failure("ACCOUNT_READ_BUSY"))?;
    let access = Access::authenticate(&handle, credential, pem).await?;
    let key = access.key();
    with_db(&handle, access.ticket, move |db| {
        if db
            .execute(
                "DELETE FROM personal_job_bookmarks WHERE scope=?1 AND job=?2",
                params![key, job],
            )
            .map_err(storage)?
            != 1
        {
            return Err(changed());
        }
        Ok(())
    })
    .await
}
pub(crate) async fn read(
    handle: String,
    credential: String,
    pem: Option<String>,
    job: Option<String>,
) -> Result<PersonalJobStatus> {
    let _permit = READS
        .try_acquire()
        .map_err(|_| failure("ACCOUNT_READ_BUSY"))?;
    let access = Access::authenticate(&handle, credential, pem).await?;
    let key = access.key();
    let entry = with_db(&handle, access.ticket, move |db| load(db, &key)).await?;
    let job = job
        .or_else(|| entry.as_ref().map(|e| e.job.clone()))
        .ok_or_else(|| failure("JOB_BOOKMARK_MISSING"))?;
    if !valid(&job) {
        return Err(failure("JOB_ID_INVALID"));
    }
    let session = access.session();
    let path = format!("/api/v1/owners/{}/jobs/{}", session.personal_owner_id, job);
    let existing = entry.filter(|e| e.job == job).map(|e| e.bookmark);
    let read = existing
        .as_ref()
        .map(|b| b.read(session))
        .transpose()
        .map_err(|_| changed())?;
    if read.as_ref().is_some_and(|r| r.path() != path) {
        return Err(changed());
    }
    let mut url = access.origin.clone();
    url.set_path(&format!("{ENDPOINT}{}", &path["/api/v1".len()..]));
    let (status, version) = get::<JobView>(&access.client, url, &access.header, true).await?;
    if status.job_id != job {
        return Err(invalid());
    }
    let (mut bookmark, request) = match (existing, read) {
        (Some(b), Some(r)) => (b, r),
        (None, None) => {
            let b = JobBookmark::submitted(session, &status).map_err(|_| invalid())?;
            let r = b.read(session).map_err(|_| invalid())?;
            (b, r)
        }
        _ => return Err(invalid()),
    };
    let result = bookmark
        .accept(session, request, &version, status)
        .map_err(|_| invalid())?;
    let key = access.key();
    with_db(&handle, access.ticket, move |db| {
        save(db, &key, &job, &bookmark)
    })
    .await?;
    actor::inspect(&handle)?;
    Ok(PersonalJobStatus {
        user_id: access.identity.user_id,
        owner_id: access.identity.owner_id,
        job_id: result.job_id,
        execution_state: result.execution_state,
        settlement_state: result.settlement_state,
        reserved: result.reserved.into(),
        charge: result.charge.map(Into::into),
        version,
    })
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Purpose {
    Job,
    Status,
    Control,
    Interrupt,
    Settings,
    Statement,
    Review,
    Sharing,
    Order,
    TextCancel,
    Media,
    TextStream,
    TextResult,
    Checkout,
    Activity,
    Refund,
}
impl Purpose {
    pub(super) fn scope(self) -> &'static str {
        match self {
            Self::Job => "jobs:read",
            Self::Status => "supply:read",
            Self::Control => "supply:manage",
            Self::Interrupt => "supply:interrupt",
            Self::Settings => "supply:settings",
            Self::Statement => "supply:statement",
            Self::Review => "delivery:review",
            Self::Sharing => "supply:sharing",
            Self::Order => "text:order",
            Self::TextCancel => "text:cancel",
            Self::Media => "media:manage",
            Self::TextStream => "text:stream",
            Self::TextResult => "text:result",
            Self::Checkout => "checkout:test",
            Self::Activity => "wallet:activity",
            Self::Refund => "refund:test",
        }
    }
    fn prefix(self) -> &'static str {
        match self {
            Self::Job => "oj1.",
            Self::Status => "os1.",
            Self::Control => "oc1.",
            Self::Interrupt => "oi1.",
            Self::Settings => "ow1.",
            Self::Statement => "oh1.",
            Self::Review => "od1.",
            Self::Sharing => "ox1.",
            Self::Order => "ot1.",
            Self::TextCancel => "oz1.",
            Self::Media => "om1.",
            Self::TextStream => "of1.",
            Self::TextResult => "oy1.",
            Self::Checkout => "op1.",
            Self::Activity => "ov1.",
            Self::Refund => "or1.",
        }
    }
    fn route(self) -> &'static str {
        match self {
            Self::Job => "job",
            Self::Status => "supply",
            Self::Control => "supply-control",
            Self::Interrupt => "supply-interrupt",
            Self::Settings => "supply-settings",
            Self::Statement => "supply-statement",
            Self::Review => "delivery-review",
            Self::Sharing => "supply-sharing",
            Self::Order => "text-order",
            Self::TextCancel => "text-cancel",
            Self::Media => "media",
            Self::TextStream => "text-stream",
            Self::TextResult => "text-result",
            Self::Checkout => "test-checkout",
            Self::Activity => "wallet-activity",
            Self::Refund => "test-refund",
        }
    }
    fn slot(self, host: &mut super::Host) -> &mut Option<Pairing> {
        if self == Self::Job {
            &mut host.job_login
        } else if self == Self::Refund {
            &mut host.refund_login
        } else if self == Self::Activity {
            &mut host.activity_login
        } else if self == Self::Checkout {
            &mut host.checkout_login
        } else if self == Self::TextCancel {
            &mut host.cancel_login
        } else if self == Self::Media {
            &mut host.media_login
        } else if self == Self::TextStream {
            &mut host.stream_login
        } else if self == Self::TextResult {
            &mut host.result_login
        } else if self == Self::Order {
            &mut host.order_login
        } else {
            &mut host.supply_login
        }
    }
}
#[derive(Clone)]
pub(super) struct Pairing {
    purpose: Purpose,
    reference: String,
    grant: String,
    header: header::HeaderValue,
    client: Client,
    service: String,
    active: bool,
    confirming: bool,
    created: std::time::Instant,
}
fn binding(endpoint: &str, pem: Option<&str>) -> String {
    let version = account::ledger_header()
        .map(|v| format!("{v}\n"))
        .unwrap_or_default();
    hex::encode(Sha256::digest(
        format!("{version}{}\n{}", endpoint, pem.unwrap_or("").trim()).as_bytes(),
    ))
}
fn pairing_url(purpose: Purpose) -> Result<Url> {
    let (mut url, _) = account::profile()?;
    url.set_path(&format!("/api/v1/automation/{}-pairing", purpose.route()));
    Ok(url)
}
pub(crate) async fn begin(
    purpose: Purpose,
    handle: String,
    pem: Option<String>,
) -> Result<crate::api::personal_jobs::JobLogin> {
    let (mut url, endpoint) = account::profile()?;
    let client = account::transport(pem.as_deref(), &endpoint)?;
    let grant = Uuid::new_v4().to_string();
    let key = format!(
        "{}{grant}.{}{}",
        purpose.prefix(),
        Uuid::new_v4().simple(),
        Uuid::new_v4().simple()
    );
    let verifier = hex::encode(Sha256::digest(key.as_bytes()));
    url.set_path(&format!("/api/v1/auth/desktop-{}", purpose.route()));
    url.query_pairs_mut()
        .append_pair("grant", &grant)
        .append_pair("verifier", &verifier);
    let reference = Uuid::new_v4().to_string();
    let pairing = Pairing {
        purpose,
        reference: reference.clone(),
        grant: grant.clone(),
        header: account::authorization(&key, purpose.prefix())?,
        client,
        service: binding(&endpoint.origin, pem.as_deref()),
        active: false,
        confirming: false,
        created: std::time::Instant::now(),
    };
    actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        if purpose
            .slot(host)
            .as_ref()
            .is_some_and(|p| p.active || p.confirming)
        {
            return Err(failure("JOB_LOGIN_ACTIVE"));
        }
        if purpose == Purpose::Media {
            host.media_state = Default::default();
        } else if purpose == Purpose::TextStream {
            host.stream_state = Default::default();
        } else if purpose == Purpose::TextCancel {
            host.cancel_state = Default::default();
        } else if purpose == Purpose::Checkout {
            host.checkout_state = Default::default();
        } else if purpose == Purpose::Order {
            host.order_state = Default::default();
        } else if purpose == Purpose::Job {
            host.job_read = None;
        }
        *purpose.slot(host) = Some(pairing);
        Ok(())
    })
    .await?;
    Ok(crate::api::personal_jobs::JobLogin {
        pairing_id: grant,
        login_url: url.to_string(),
        pairing_handle: reference,
    })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Approved {
    grant_id: String,
    scope: String,
    expires_unix: String,
}

async fn exchange(pair: &Pairing, proof: String) -> Result<u32> {
    let mut response = pair
        .client
        .post(pairing_url(pair.purpose)?)
        .header(header::AUTHORIZATION, pair.header.clone())
        .header(header::CONTENT_TYPE, "application/json")
        .body(serde_json::json!({"proof":proof,"scope":pair.purpose.scope()}).to_string())
        .send()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?;
    if response.status() != reqwest::StatusCode::OK {
        return Err(failure(match response.status().as_u16() {
            401 | 409 | 422 => "JOB_LOGIN_REFUSED",
            404 | 405 => "JOB_LOGIN_UNSUPPORTED",
            _ => "ACCOUNT_READ_UNCONFIRMED",
        }));
    }
    account::check_ledger(&response)?;
    if response
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.split(';').next())
        != Some("application/json")
    {
        return Err(invalid());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?
    {
        if chunk.len() > 1024 - bytes.len() {
            return Err(invalid());
        }
        bytes.extend_from_slice(&chunk);
    }
    let accepted: Approved = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
    let expires = accepted
        .expires_unix
        .parse::<u64>()
        .map_err(|_| invalid())?;
    if accepted.grant_id != pair.grant
        || accepted.scope != pair.purpose.scope()
        || expires.to_string() != accepted.expires_unix
    {
        return Err(invalid());
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| invalid())?
        .as_secs();
    let remaining = expires.saturating_sub(now).min(600);
    if remaining == 0 {
        return Err(failure("JOB_LOGIN_EXPIRED"));
    }
    Ok(remaining as u32)
}

async fn revoke(pair: &Pairing) -> Result<()> {
    let response = pair
        .client
        .delete(pairing_url(pair.purpose)?)
        .header(header::AUTHORIZATION, pair.header.clone())
        .send()
        .await
        .map_err(|_| failure("JOB_LOGOUT_UNCONFIRMED"))?;
    if response.status() == reqwest::StatusCode::NO_CONTENT {
        Ok(())
    } else {
        Err(failure("JOB_LOGOUT_UNCONFIRMED"))
    }
}

pub(crate) async fn confirm(
    purpose: Purpose,
    handle: String,
    reference: String,
    proof: String,
) -> Result<u32> {
    if proof.len() != 32
        || !proof
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
    {
        return Err(failure("JOB_LOGIN_CODE_INVALID"));
    }
    let id = handle.clone();
    let saved = reference.clone();
    let pair = actor::call(handle.clone(), move |registry, _| {
        let pair = purpose
            .slot(registry.current(&id)?)
            .as_mut()
            .filter(|p| p.reference == saved && p.purpose == purpose)
            .ok_or_else(changed)?;
        if pair.active || pair.confirming || pair.created.elapsed().as_secs() >= 480 {
            return Err(failure("JOB_LOGIN_REFUSED"));
        }
        pair.confirming = true;
        Ok(pair.clone())
    })
    .await?;
    let result = exchange(&pair, proof).await;
    let success = result.is_ok();
    let activation = actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let pair = purpose
            .slot(host)
            .as_mut()
            .filter(|p| p.reference == reference && p.confirming)
            .ok_or_else(changed)?;
        pair.confirming = false;
        pair.active = success;
        if purpose == Purpose::Media {
            host.media_state = Default::default();
        } else if purpose == Purpose::TextStream {
            host.stream_state = Default::default();
        } else if purpose == Purpose::TextCancel {
            host.cancel_state = Default::default();
        } else if purpose == Purpose::Checkout {
            host.checkout_state = Default::default();
        } else if purpose == Purpose::Order {
            host.order_state = Default::default();
        } else if purpose == Purpose::Job {
            host.job_read = None;
        }
        Ok(())
    })
    .await;
    if activation.is_err() && success {
        revoke(&pair).await?;
    }
    activation?;
    result
}

pub(crate) async fn disconnect(purpose: Purpose, handle: String, reference: String) -> Result<()> {
    let pair = actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        if !purpose
            .slot(host)
            .as_ref()
            .is_some_and(|p| p.reference == reference && p.purpose == purpose)
        {
            return Err(changed());
        }
        if purpose == Purpose::Media {
            host.media_state = Default::default();
        } else if purpose == Purpose::TextStream {
            host.stream_state = Default::default();
        } else if purpose == Purpose::TextCancel {
            host.cancel_state = Default::default();
        } else if purpose == Purpose::Checkout {
            host.checkout_state = Default::default();
        } else if purpose == Purpose::Order {
            host.order_state = Default::default();
        } else if purpose == Purpose::Job {
            host.job_read = None;
        }
        purpose.slot(host).take().ok_or_else(changed)
    })
    .await?;
    revoke(&pair).await
}

pub(super) async fn supply_access(
    handle: &str,
    reference: &str,
    required: Option<Purpose>,
) -> Result<(Client, header::HeaderValue, Purpose)> {
    let id = handle.to_owned();
    let reference = reference.to_owned();
    actor::call(id.clone(), move |registry, _| {
        let p = registry
            .current(&id)?
            .supply_login
            .as_ref()
            .filter(|p| p.active && p.reference == reference && p.purpose != Purpose::Job)
            .ok_or_else(changed)?;
        if required.map_or(
            matches!(
                p.purpose,
                Purpose::Statement | Purpose::Review | Purpose::Sharing
            ),
            |expected| expected != p.purpose,
        ) {
            return Err(failure("ACCOUNT_SCOPE_DENIED"));
        }
        Ok((p.client.clone(), p.header.clone(), p.purpose))
    })
    .await
}

// The local pairing reference is freshly generated for every login, even
// when the user signs back in to the same account and endpoint.
pub(super) fn active_order_reference(host: &super::Host) -> Option<&str> {
    host.order_login
        .as_ref()
        .filter(|pair| pair.purpose == Purpose::Order && pair.active)
        .map(|pair| pair.reference.as_str())
}

pub(super) fn order_session(
    host: &super::Host,
    reference: &str,
) -> Result<(Client, header::HeaderValue, String)> {
    let pair = host
        .order_login
        .as_ref()
        .filter(|p| p.purpose == Purpose::Order && p.active && p.reference == reference)
        .ok_or_else(|| failure("ORDER_SESSION_CHANGED"))?;
    Ok((
        pair.client.clone(),
        pair.header.clone(),
        pair.service.clone(),
    ))
}

pub(super) fn checkout_session(
    host: &super::Host,
    reference: &str,
) -> Result<(Client, header::HeaderValue)> {
    let p = host
        .checkout_login
        .as_ref()
        .filter(|p| p.active && p.purpose == Purpose::Checkout && p.reference == reference)
        .ok_or_else(|| failure("CHECKOUT_SESSION_CHANGED"))?;
    Ok((p.client.clone(), p.header.clone()))
}

pub(super) async fn activity_access(
    handle: &str,
    reference: &str,
) -> Result<(Client, header::HeaderValue)> {
    let handle = handle.to_owned();
    let reference = reference.to_owned();
    actor::call(handle.clone(), move |registry, _| {
        let p = registry
            .current(&handle)?
            .activity_login
            .as_ref()
            .filter(|p| p.active && p.purpose == Purpose::Activity && p.reference == reference)
            .ok_or_else(|| failure("WALLET_SESSION_CHANGED"))?;
        Ok((p.client.clone(), p.header.clone()))
    })
    .await
}

pub(super) fn result_session(
    host: &super::Host,
    reference: &str,
) -> Result<(Client, header::HeaderValue, String)> {
    let pair = host
        .result_login
        .as_ref()
        .filter(|p| p.active && p.purpose == Purpose::TextResult && p.reference == reference)
        .ok_or_else(|| failure("RESULT_SESSION_CHANGED"))?;
    Ok((
        pair.client.clone(),
        pair.header.clone(),
        pair.service.clone(),
    ))
}

pub(super) fn cancel_session(
    host: &super::Host,
    reference: &str,
) -> Result<(Client, header::HeaderValue, String)> {
    let pair = host
        .cancel_login
        .as_ref()
        .filter(|p| p.active && p.purpose == Purpose::TextCancel && p.reference == reference)
        .ok_or_else(|| failure("CANCEL_SESSION_CHANGED"))?;
    Ok((
        pair.client.clone(),
        pair.header.clone(),
        pair.service.clone(),
    ))
}

pub(super) fn stream_session(
    host: &super::Host,
    reference: &str,
) -> Result<(Client, header::HeaderValue, String)> {
    let pair = host
        .stream_login
        .as_ref()
        .filter(|p| p.active && p.purpose == Purpose::TextStream && p.reference == reference)
        .ok_or_else(|| failure("STREAM_SESSION_CHANGED"))?;
    Ok((
        pair.client.clone(),
        pair.header.clone(),
        pair.service.clone(),
    ))
}

pub(super) fn media_session(
    host: &super::Host,
    reference: &str,
) -> Result<(Client, header::HeaderValue, String)> {
    let pair = host
        .media_login
        .as_ref()
        .filter(|p| p.active && p.purpose == Purpose::Media && p.reference == reference)
        .ok_or_else(|| failure("MEDIA_SESSION_CHANGED"))?;
    Ok((
        pair.client.clone(),
        pair.header.clone(),
        pair.service.clone(),
    ))
}
pub(super) async fn refund_access(
    handle: &str,
    reference: &str,
) -> Result<(Client, header::HeaderValue)> {
    let handle = handle.to_owned();
    let reference = reference.to_owned();
    actor::call(handle.clone(), move |registry, _| {
        let p = registry
            .current(&handle)?
            .refund_login
            .as_ref()
            .filter(|p| p.active && p.purpose == Purpose::Refund && p.reference == reference)
            .ok_or_else(|| failure("CHECKOUT_SESSION_CHANGED"))?;
        Ok((p.client.clone(), p.header.clone()))
    })
    .await
}
