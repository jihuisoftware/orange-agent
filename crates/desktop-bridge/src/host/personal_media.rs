//! Only immutable upload IDs and operation digests go into the private journal.
//! The UI supplies bytes twice. Recheck them against the one-use approval.
use super::{Host, account, failure, personal_jobs, personal_result};
use crate::{
    actor,
    api::{host::BridgeError, personal_media::*},
};
use orange_model_runtime::personal_media::{self as inspect, Details};
use orange_protocol::{
    artifacts::{ArtifactView, RetentionBasis},
    personal_media::{Capabilities, DELETE_CONSENT, Format, MediaPage, PAGE, UPLOAD_CONSENT},
    valid_digest, valid_id,
};
use reqwest::{Client, Url, header};
use rusqlite::{Connection, params};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    path::Path,
    time::{Duration, Instant},
};
use uuid::Uuid;
type Result<T> = std::result::Result<T, BridgeError>;
const BASE: &str = "/api/v1/automation/media";
static TRANSFERS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);
fn invalid() -> BridgeError {
    failure("MEDIA_INVALID")
}
fn changed() -> BridgeError {
    failure("MEDIA_SESSION_CHANGED")
}
fn unconfirmed() -> BridgeError {
    failure("MEDIA_UNCONFIRMED")
}
fn storage<T>(_: T) -> BridgeError {
    failure("MEDIA_JOURNAL")
}
fn digest(b: &[u8]) -> String {
    hex::encode(Sha256::digest(b))
}
fn uuid(value: &str) -> bool {
    Uuid::parse_str(value).is_ok_and(|id| {
        id.to_string() == value
            && id.get_version_num() == 4
            && id.get_variant() == uuid::Variant::RFC4122
    })
}
fn endpoint(path: &str) -> Result<Url> {
    let mut url = account::profile()?.0;
    url.set_path(&format!("{BASE}{path}"));
    Ok(url)
}

#[derive(Default)]
pub(super) struct State {
    identity: Option<(String, String)>,
    items: Vec<AttachmentInfo>,
    pending: Option<Action>,
    page: Option<Uuid>,
    limits: Option<Capabilities>,
}
struct Action {
    token: String,
    created: Instant,
    id: String,
    version: Option<String>,
    sha: String,
    format: Format,
    bytes: u32,
}
impl State {
    fn item(&self, id: &str, version: &str) -> Result<&AttachmentInfo> {
        self.items
            .iter()
            .find(|item| item.upload_id == id && item.version_id == version)
            .ok_or_else(|| failure("MEDIA_NOT_FOUND"))
    }
    fn consume(&mut self, token: &str, confirmed: bool, deleting: bool) -> Result<Action> {
        let a = self.pending.take().ok_or_else(changed)?;
        if !confirmed
            || token != a.token
            || deleting != a.version.is_some()
            || a.created.elapsed() >= Duration::from_secs(120)
        {
            return Err(failure("MEDIA_REVIEW_EXPIRED"));
        }
        if let Some(version) = &a.version {
            let item = self.item(&a.id, version)?;
            if item.protected || item.sha256 != a.sha {
                return Err(failure("MEDIA_IN_USE"));
            }
        }
        Ok(a)
    }
}
struct Session {
    handle: String,
    reference: String,
    client: Client,
    auth: header::HeaderValue,
    service: String,
}
impl Session {
    async fn open(handle: String, reference: String) -> Result<Self> {
        actor::call(handle.clone(), move |registry, _| {
            let (client, auth, service) =
                personal_jobs::media_session(registry.current(&handle)?, &reference)?;
            Ok(Self {
                handle,
                reference,
                client,
                auth,
                service,
            })
        })
        .await
    }
    async fn local<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut Host) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let h = self.handle.clone();
        let r = self.reference.clone();
        actor::call(h.clone(), move |registry, _| {
            let host = registry.current(&h)?;
            personal_jobs::media_session(host, &r)?;
            f(host)
        })
        .await
    }
    fn request(&self, r: reqwest::RequestBuilder) -> reqwest::RequestBuilder {
        r.header(header::AUTHORIZATION, self.auth.clone())
            .timeout(Duration::from_secs(90))
    }
}
fn journal(root: &Path) -> Result<Connection> {
    let db = personal_jobs::open(root)?;
    db.execute_batch(
        "PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS media_pending(
        scope TEXT NOT NULL,upload TEXT NOT NULL,version TEXT,sha TEXT NOT NULL,
        PRIMARY KEY(scope,upload)) WITHOUT ROWID;",
    )
    .map_err(storage)?;
    Ok(db)
}
fn scope(service: &str, user: &str, owner: &str) -> String {
    digest(format!("personal-media/v1\n{service}\n{user}\n{owner}").as_bytes())
}
fn pending(db: &Connection, scope: &str) -> Result<Vec<PendingAttachment>> {
    let mut q=db.prepare("SELECT upload,version IS NOT NULL FROM media_pending WHERE scope=?1 ORDER BY upload LIMIT 16").map_err(storage)?;
    let mut items = Vec::new();
    let mut rows = q.query([scope]).map_err(storage)?;
    while let Some(r) = rows.next().map_err(storage)? {
        let id: String = r.get(0).map_err(storage)?;
        if !uuid(&id) {
            return Err(invalid());
        }
        items.push(PendingAttachment {
            upload_id: id,
            deleting: r.get(1).map_err(storage)?,
        });
    }
    Ok(items)
}
fn check(row: &ArtifactView, owner: &str) -> Result<u32> {
    let size = row.size_bytes.parse::<u32>().map_err(|_| invalid())?;
    if ![&row.upload_id, &row.version_id, &row.artifact_id]
        .into_iter()
        .all(|v| uuid(v))
        || !valid_digest(&row.sha256)
        || row.owner_id != owner
        || size == 0
        || row.size_bytes != size.to_string()
        || !matches!(row.state.as_str(), "available" | "deleted" | "staging")
        || Format::parse(&row.media_type).is_none_or(|f| size as usize > f.limit())
    {
        return Err(invalid());
    }
    Ok(size)
}
fn checked_page(page: MediaPage, after: Option<&str>) -> Result<(AttachmentPage, Capabilities)> {
    let caps = page.capabilities;
    let mut complete = caps.clone();
    complete.formats = Capabilities::storage().formats;
    if ![&page.user_id, &page.owner_id]
        .into_iter()
        .all(|id| valid_id(id) && !matches!(id.as_str(), "." | ".."))
        || complete != Capabilities::storage()
        || caps.formats.is_empty()
        || caps.formats.len() > 3
        || caps
            .formats
            .iter()
            .enumerate()
            .any(|(i, f)| caps.formats[..i].contains(f))
        || page.data.len() > PAGE
        || page.next_cursor.as_ref().is_some_and(|cursor| {
            page.data.len() != PAGE || page.data.last().is_none_or(|r| r.file.upload_id != *cursor)
        })
    {
        return Err(invalid());
    }
    let mut items = Vec::new();
    let mut seen = HashSet::new();
    for row in page.data {
        let f = row.file;
        let r = row.retention;
        let bytes = check(&f, &page.owner_id)?;
        if f.state == "deleted"
            || after == Some(&f.upload_id)
            || !seen.insert(f.upload_id.clone())
            || !caps
                .formats
                .contains(&Format::parse(&f.media_type).ok_or_else(invalid)?)
            || r.artifact_id != f.artifact_id
            || r.version_id != f.version_id
        {
            return Err(invalid());
        }
        match r.basis {
            RetentionBasis::ActiveReference
                if f.state == "available"
                    && r.protected_by_reference
                    && !row.expired
                    && r.anchor_unix.is_none()
                    && r.due_unix.is_none() => {}
            RetentionBasis::Published
            | RetentionBasis::LastReferenceReleased
            | RetentionBasis::Staging => {
                let number = |n: &Option<String>| {
                    n.as_ref().and_then(|s| {
                        s.parse::<i64>()
                            .ok()
                            .filter(|v| v.to_string() == *s && (1..=253402300799).contains(v))
                    })
                };
                let start = number(&r.anchor_unix).ok_or_else(invalid)?;
                let due = number(&r.due_unix).ok_or_else(invalid)?;
                let staging = r.basis == RetentionBasis::Staging;
                if (f.state == "staging") != staging
                    || due - start != if staging { 3600 } else { 86400 }
                    || r.protected_by_reference
                {
                    return Err(invalid());
                }
            }
            _ => return Err(invalid()),
        }
        items.push(AttachmentInfo {
            upload_id: f.upload_id,
            version_id: f.version_id,
            media_type: f.media_type,
            bytes,
            sha256: f.sha256,
            state: f.state,
            due_unix: r.due_unix,
            protected: r.protected_by_reference,
            expired: row.expired,
        });
    }
    let limits = MediaLimits {
        formats: caps
            .formats
            .iter()
            .map(|v| v.extension().to_owned())
            .collect(),
        png_bytes: caps.png_bytes,
        png_side: caps.png_side,
        png_pixels: caps.png_pixels,
        wav_bytes: caps.wav_bytes,
        wav_seconds: caps.wav_seconds,
        text_bytes: caps.text_bytes,
        staging_seconds: caps.staging_seconds,
        published_seconds: caps.published_seconds,
    };
    Ok((
        AttachmentPage {
            user_id: page.user_id,
            owner_id: page.owner_id,
            items,
            limits,
            next_cursor: page.next_cursor,
            pending: vec![],
        },
        caps,
    ))
}
fn response_ok(res: &reqwest::Response) -> Result<()> {
    match res.status().as_u16() {
        200 => Ok(()),
        401 | 403 => Err(failure("ACCOUNT_KEY_INACTIVE")),
        404 => Err(failure("MEDIA_NOT_FOUND")),
        409 => Err(failure("MEDIA_CONFLICT")),
        410 => Err(failure("MEDIA_EXPIRED")),
        413 => Err(failure("MEDIA_TOO_LARGE")),
        422 => Err(invalid()),
        507 => Err(failure("MEDIA_CAPACITY")),
        _ => Err(unconfirmed()),
    }
}
async fn json<T: serde::de::DeserializeOwned>(req: reqwest::RequestBuilder) -> Result<T> {
    let res = req.send().await.map_err(|_| unconfirmed())?;
    response_ok(&res)?;
    let bytes = personal_result::checked_body(res, 65536).await?;
    serde_json::from_slice(&bytes).map_err(|_| invalid())
}
pub(crate) async fn list(
    handle: String,
    reference: String,
    after: Option<String>,
) -> Result<AttachmentPage> {
    let s = Session::open(handle, reference).await?;
    let mut url = endpoint("")?;
    if let Some(v) = after.as_deref() {
        if !uuid(v) {
            return Err(invalid());
        }
        url.query_pairs_mut().append_pair("after", v);
    }
    let ticket = Uuid::new_v4();
    s.local(move |h| {
        h.media_state.page = Some(ticket);
        Ok(())
    })
    .await?;
    let wire: MediaPage = json(s.request(s.client.get(url))).await?;
    let (mut page, caps) = checked_page(wire, after.as_deref())?;
    let service = s.service.clone();
    s.local(move |host| {
        let state = &mut host.media_state;
        let identity = (page.user_id.clone(), page.owner_id.clone());
        if state.page != Some(ticket) || state.identity.as_ref().is_some_and(|v| v != &identity) {
            return Err(changed());
        }
        page.pending = pending(
            &journal(&host.root)?,
            &scope(&service, &page.user_id, &page.owner_id),
        )?;
        state.identity = Some(identity);
        state.items = page.items.clone();
        state.limits = Some(caps);
        Ok(page)
    })
    .await
}

/// Pure decoder: never creates an upload draft, credential, pairing or network client.
pub(crate) async fn inspect_local(ext: String, content: Vec<u8>) -> Result<AttachmentPreview> {
    let format = match ext.as_str() {
        "png" => Format::Png,
        "wav" => Format::Wav,
        "txt" => Format::Text,
        _ => return Err(failure("MEDIA_FORMAT")),
    };
    let _permit = TRANSFERS.try_acquire().map_err(|_| failure("MEDIA_BUSY"))?;
    tokio::task::spawn_blocking(move || preview(format, &content))
        .await
        .map_err(|_| invalid())?
}

fn preview(format: Format, content: &[u8]) -> Result<AttachmentPreview> {
    let details = inspect::inspect(format, content).map_err(|e| {
        failure(match e {
            inspect::Error::TooLarge => "MEDIA_TOO_LARGE",
            inspect::Error::Invalid => "MEDIA_INVALID",
            inspect::Error::Unsupported => "MEDIA_FORMAT",
        })
    })?;
    let mut p = AttachmentPreview {
        bytes: content.len() as u32,
        media_type: format.mime().into(),
        sha256: digest(content),
        width: 0,
        height: 0,
        rate: 0,
        channels: 0,
        duration_ms: 0,
        peaks: vec![],
        characters: 0,
    };
    match details {
        Details::Png { width, height } => {
            p.width = width;
            p.height = height;
        }
        Details::Wav {
            rate,
            channels,
            duration_ms,
            peaks,
        } => {
            p.rate = rate;
            p.channels = channels;
            p.duration_ms = duration_ms;
            p.peaks = peaks;
        }
        Details::Text { characters } => p.characters = characters as u32,
    }
    Ok(p)
}
pub(crate) async fn prepare(
    handle: String,
    reference: String,
    extension: String,
    content: Vec<u8>,
) -> Result<AttachmentDraft> {
    let s = Session::open(handle, reference).await?;
    let format = s
        .local(move |h| {
            let st = &mut h.media_state;
            st.pending = None;
            st.limits
                .as_ref()
                .ok_or_else(changed)?
                .formats
                .iter()
                .find(|f| f.extension() == extension)
                .copied()
                .ok_or_else(|| failure("MEDIA_FORMAT"))
        })
        .await?;
    let _permit = TRANSFERS.try_acquire().map_err(|_| failure("MEDIA_BUSY"))?;
    let info = tokio::task::spawn_blocking(move || preview(format, &content))
        .await
        .map_err(|_| invalid())??;
    s.local(move |host| {
        let id = Uuid::new_v4().to_string();
        let token = Uuid::new_v4().to_string();
        host.media_state.pending = Some(Action {
            token: token.clone(),
            created: Instant::now(),
            id: id.clone(),
            version: None,
            sha: info.sha256.clone(),
            format,
            bytes: info.bytes,
        });
        Ok(AttachmentDraft {
            upload_id: id,
            confirmation: token,
            preview: info,
        })
    })
    .await
}
pub(crate) async fn discard(handle: String, reference: String) -> Result<()> {
    let s = Session::open(handle, reference).await?;
    s.local(|h| {
        h.media_state.pending = None;
        Ok(())
    })
    .await
}
pub(crate) async fn prepare_delete(
    handle: String,
    reference: String,
    id: String,
    version: String,
) -> Result<String> {
    let s = Session::open(handle, reference).await?;
    s.local(move |h| {
        let state = &mut h.media_state;
        state.pending = None;
        let item = state.item(&id, &version)?;
        if item.protected {
            return Err(failure("MEDIA_IN_USE"));
        }
        let token = Uuid::new_v4().to_string();
        state.pending = Some(Action {
            token: token.clone(),
            created: Instant::now(),
            id,
            version: Some(version),
            sha: item.sha256.clone(),
            format: Format::parse(&item.media_type).ok_or_else(invalid)?,
            bytes: item.bytes,
        });
        Ok(token)
    })
    .await
}

pub(crate) async fn write(
    handle: String,
    reference: String,
    token: String,
    confirmed: bool,
    content: Option<Vec<u8>>,
) -> Result<String> {
    let s = Session::open(handle, reference).await?;
    let _permit = TRANSFERS.try_acquire().map_err(|_| failure("MEDIA_BUSY"))?;
    let deleting = content.is_none();
    let (a, (user, owner)) = s
        .local(move |h| {
            let state = &mut h.media_state;
            Ok((
                state.consume(&token, confirmed, deleting)?,
                state.identity.clone().ok_or_else(changed)?,
            ))
        })
        .await?;
    let req = if let Some(raw) = content {
        if raw.len() != a.bytes as usize || digest(&raw) != a.sha {
            return Err(invalid());
        }
        s.client
            .put(endpoint(&format!("/uploads/{}", a.id))?)
            .header(header::CONTENT_TYPE, a.format.mime())
            .header("x-orange-sha256", &a.sha)
            .header("x-orange-media-consent", UPLOAD_CONSENT)
            .body(raw)
    } else {
        s.client
            .delete(endpoint(&format!(
                "/uploads/{}/{}",
                a.id,
                a.version.as_ref().ok_or_else(invalid)?
            ))?)
            .header("x-orange-media-consent", DELETE_CONSENT)
    };
    let req = s
        .request(req)
        .header("x-orange-user", &user)
        .header("x-orange-owner", &owner)
        .header("idempotency-key", &a.id);
    let binding = scope(&s.service, &user, &owner);
    let id = a.id.clone();
    let v = a.version.clone();
    let hash = a.sha.clone();
    s.local(move |h| {
        journal(&h.root)?
            .execute(
                "INSERT INTO media_pending(scope,upload,version,sha) VALUES(?1,?2,?3,?4)",
                params![binding, id, v, hash],
            )
            .map_err(storage)?;
        Ok(())
    })
    .await?;
    let file: ArtifactView = json(req).await?;
    if check(&file, &owner)? != a.bytes
        || file.sha256 != a.sha
        || file.upload_id != a.id
        || file.media_type != a.format.mime()
        || file.state != if deleting { "deleted" } else { "available" }
        || a.version.as_ref().is_some_and(|v| v != &file.version_id)
    {
        return Err(invalid());
    }
    resolve(&s, file).await
}
async fn resolve(s: &Session, file: ArtifactView) -> Result<String> {
    let service = s.service.clone();
    s.local(move |h| {
        let (user, owner) = h.media_state.identity.as_ref().ok_or_else(changed)?;
        check(&file, owner)?;
        let db = journal(&h.root)?;
        let binding = scope(&service, user, owner);
        let (version, hash): (Option<String>, String) = db
            .query_row(
                "SELECT version,sha FROM media_pending WHERE scope=?1 AND upload=?2",
                params![binding, file.upload_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(storage)?;
        if version.is_some_and(|v| v != file.version_id) || file.sha256 != hash {
            return Err(invalid());
        }
        if file.state != "staging" {
            db.execute(
                "DELETE FROM media_pending WHERE scope=?1 AND upload=?2",
                params![binding, file.upload_id],
            )
            .map_err(storage)?;
        }
        Ok(file.state)
    })
    .await
}
pub(crate) async fn recover(handle: String, reference: String, id: String) -> Result<String> {
    if !uuid(&id) {
        return Err(invalid());
    }
    let s = Session::open(handle, reference).await?;
    let file: ArtifactView =
        json(s.request(s.client.get(endpoint(&format!("/uploads/{id}"))?))).await?;
    if file.upload_id != id {
        return Err(invalid());
    }
    resolve(&s, file).await
}
pub(crate) async fn download(
    handle: String,
    reference: String,
    id: String,
    version: String,
) -> Result<DownloadedAttachment> {
    let s = Session::open(handle, reference).await?;
    let _permit = TRANSFERS.try_acquire().map_err(|_| failure("MEDIA_BUSY"))?;
    let item = s
        .local(move |h| Ok(h.media_state.item(&id, &version)?.clone()))
        .await?;
    if item.expired || item.state != "available" {
        return Err(failure("MEDIA_EXPIRED"));
    }
    let url = endpoint(&format!("/uploads/{}/{}", item.upload_id, item.version_id))?;
    let mut res = s
        .request(s.client.get(url))
        .send()
        .await
        .map_err(|_| unconfirmed())?;
    response_ok(&res)?;
    let header_is =
        |name: &str, v: &str| res.headers().get(name).and_then(|h| h.to_str().ok()) == Some(v);
    if res.content_length() != Some(u64::from(item.bytes))
        || !header_is("content-type", "application/octet-stream")
        || !header_is("etag", &format!("\"{}\"", item.sha256))
        || !header_is("content-disposition", "attachment")
        || !header_is("cache-control", "no-store")
        || res.headers().contains_key(header::CONTENT_ENCODING)
    {
        return Err(invalid());
    }
    let mut bytes = Vec::with_capacity(item.bytes as usize);
    while let Some(chunk) = res.chunk().await.map_err(|_| unconfirmed())? {
        if chunk.len() > item.bytes as usize - bytes.len() {
            return Err(invalid());
        }
        bytes.extend_from_slice(&chunk);
    }
    if bytes.len() != item.bytes as usize || digest(&bytes) != item.sha256 {
        return Err(invalid());
    }
    let format = Format::parse(&item.media_type).ok_or_else(invalid)?;
    let data = tokio::task::spawn_blocking(move || {
        Ok(DownloadedAttachment {
            preview: preview(format, &bytes)?,
            content: bytes,
        })
    })
    .await
    .map_err(|_| invalid())??;
    let current: ArtifactView = json(
        s.request(
            s.client
                .get(endpoint(&format!("/uploads/{}", item.upload_id))?),
        ),
    )
    .await?;
    if check(&current, &current.owner_id)? != item.bytes
        || current.version_id != item.version_id
        || current.upload_id != item.upload_id
        || current.sha256 != item.sha256
        || current.state != "available"
        || current.media_type != item.media_type
    {
        return Err(invalid());
    }
    s.local(move |h| {
        if h.media_state
            .identity
            .as_ref()
            .is_none_or(|v| v.1 != current.owner_id)
            || h.media_state
                .item(&current.upload_id, &current.version_id)?
                .expired
        {
            return Err(changed());
        }
        Ok(data)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn page() -> MediaPage {
        let id = Uuid::new_v4().to_string();
        let a = Uuid::new_v4().to_string();
        let v = Uuid::new_v4().to_string();
        serde_json::from_value(json!({
            "user_id":"alice","owner_id":"owner","capabilities":Capabilities::storage(),
            "next_cursor":null,"data":[{"file":{"owner_id":"owner","artifact_id":a,"version_id":v,"upload_id":id,
            "sha256":digest(b"text"),"state":"available","media_type":"text/plain","size_bytes":"4"},
            "retention":{"artifact_id":a,"version_id":v,"basis":"published","anchor_unix":"1","due_unix":"86401","protected_by_reference":false},
            "expired":false}]})).expect("page")
    }
    fn decision() -> Action {
        Action {
            token: "review".into(),
            created: Instant::now(),
            id: Uuid::new_v4().to_string(),
            version: None,
            sha: digest(b"text"),
            format: Format::Text,
            bytes: 4,
        }
    }
    #[test]
    fn closed_media_status_rejects_cross_owner_unknown_format_and_retention_drift() {
        assert!(checked_page(page(), None).is_ok());
        let mut p = page();
        p.data[0].file.owner_id = "other".into();
        assert!(checked_page(p, None).is_err());
        let mut p = page();
        p.data[0].file.media_type = "text/html".into();
        assert!(checked_page(p, None).is_err());
        let mut p = page();
        p.data[0].retention.due_unix = Some("86402".into());
        assert!(checked_page(p, None).is_err());
        let mut p = page();
        p.data[0].retention.version_id = Uuid::new_v4().to_string();
        assert!(checked_page(p, None).is_err());
        let mut p = page();
        p.capabilities.formats = vec![Format::Png];
        assert!(checked_page(p, None).is_err());
        let mut p = page();
        p.capabilities.wav_seconds += 1;
        assert!(checked_page(p, None).is_err());
        let mut p = page();
        p.next_cursor = Some(p.data[0].file.upload_id.clone());
        assert!(checked_page(p, None).is_err());
    }
    #[test]
    fn stale_or_cross_purpose_confirmations_are_consumed() {
        let mut st = State::default();
        for (token, yes, delete) in [
            ("review", false, false),
            ("bad", true, false),
            ("review", true, true),
        ] {
            st.pending = Some(decision());
            assert!(st.consume(token, yes, delete).is_err());
            assert!(st.consume("review", true, false).is_err());
        }
        let mut expired = decision();
        expired.created -= Duration::from_secs(121);
        st.pending = Some(expired);
        assert!(st.consume("review", true, false).is_err());
        st.pending = Some(decision());
        assert!(st.consume("review", true, false).is_ok());
        assert!(st.consume("review", true, false).is_err());
    }
    #[test]
    fn protected_or_replaced_version_cannot_be_deleted() {
        let (view, _) = checked_page(page(), None).expect("ok");
        let mut st = State {
            items: view.items,
            ..Default::default()
        };
        let id = st.items[0].upload_id.clone();
        let version = st.items[0].version_id.clone();
        for (v, busy, allowed) in [
            (Uuid::new_v4().to_string(), false, false),
            (version.clone(), true, false),
            (version, false, true),
        ] {
            st.items[0].protected = busy;
            st.pending = Some(Action {
                id: id.clone(),
                version: Some(v),
                ..decision()
            });
            assert_eq!(st.consume("review", true, true).is_ok(), allowed);
        }
    }
    #[test]
    fn unknown_transfer_survives_restart_without_file_or_token() {
        let root = tempfile::tempdir().expect("dir");
        let root = root.path().canonicalize().expect("real");
        let original = scope("service", "user", "personal");
        let a = decision();
        let db = journal(&root).expect("open");
        db.execute(
            "INSERT INTO media_pending VALUES(?1,?2,NULL,?3)",
            params![original, a.id, a.sha],
        )
        .expect("write");
        drop(db);
        let db = journal(&root).expect("reopen");
        assert_eq!(pending(&db, &original).expect("pending").len(), 1);
        assert!(
            pending(&db, &scope("another", "user", "personal"))
                .expect("other service")
                .is_empty()
        );
        assert!(
            pending(&db, &scope("service", "another", "personal"))
                .expect("other user")
                .is_empty()
        );
        let sql: String = db
            .query_row(
                "SELECT sql FROM sqlite_schema WHERE name='media_pending'",
                [],
                |r| r.get(0),
            )
            .expect("definition");
        assert!(!sql.contains("content") && !sql.contains("filename") && !sql.contains("token"));
    }
}
