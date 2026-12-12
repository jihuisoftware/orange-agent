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
fn open(root: &Path) -> Result<Connection> {
    let file = root.join("personal-jobs.sqlite");
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let path = root.join(format!("personal-jobs.sqlite{suffix}"));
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
async fn get<T: DeserializeOwned>(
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
        actor::call(id.clone(), move |registry, _| {
            registry.current(&id)?.job_read = Some(ticket);
            Ok(())
        })
        .await?;
        let (mut origin, endpoint) = account::profile()?;
        let header = account::authorization(&credential, "oj1.")?;
        let client = account::transport(pem.as_deref(), &endpoint)?;
        let service = hex::encode(Sha256::digest(
            format!(
                "{}\n{}",
                endpoint.origin,
                pem.as_deref().unwrap_or("").trim()
            )
            .as_bytes(),
        ));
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
