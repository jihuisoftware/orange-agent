//! Bounded personal uploads. All byte transfers keep the existing object
//! ownership, current-grant, digest, retention, and active-use checks.
use super::*;
use crate::auth::routes::media_actor;
use axum::{extract::RawQuery, http::Method, routing::put};
use orange_protocol::{
    artifacts::{ArtifactRetentionView, RetentionBasis},
    personal_media::{
        Capabilities, DELETE_CONSENT, Format, MediaPage, MediaRow, PAGE, UPLOAD_CONSENT,
    },
    valid_digest,
};

pub(super) fn routes() -> Router<Api> {
    Router::new()
        .route("/api/v1/automation/media", get(list))
        .route(
            "/api/v1/automation/media/uploads/{upload}",
            put(publish).get(lookup),
        )
        .route(
            "/api/v1/automation/media/uploads/{upload}/{version}",
            get(content).delete(remove),
        )
}
fn id_ok(raw: &str) -> bool {
    uuid::Uuid::parse_str(raw).is_ok_and(|id| {
        id.get_version_num() == 4
            && id.get_variant() == uuid::Variant::RFC4122
            && id.to_string() == raw
    })
}
fn one<'a>(h: &'a HeaderMap, name: &str) -> Result<&'a str, Error> {
    let mut values = h.get_all(name).iter();
    let val = values
        .next()
        .and_then(|s| s.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    if values.next().is_some() {
        return Err(ArtifactError::Invalid.into());
    }
    Ok(val)
}
fn check_id(upload: &str, query: Option<String>) -> Result<(), Error> {
    if !id_ok(upload) || query.is_some() {
        return Err(ArtifactError::Invalid.into());
    }
    Ok(())
}
fn consent(
    h: &HeaderMap,
    actor: &ArtifactActor,
    owner: &str,
    upload: &str,
    action: &str,
) -> Result<(), Error> {
    if one(h, "idempotency-key")? != upload || one(h, "x-orange-media-consent")? != action {
        return Err(ArtifactError::Invalid.into());
    }
    if one(h, "x-orange-user")? != actor.user || one(h, "x-orange-owner")? != owner {
        return Err(ArtifactError::Forbidden.into());
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Page {
    after: Option<String>,
}

async fn list(
    State(api): State<Api>,
    headers: HeaderMap,
    method: Method,
    page: Result<Query<Page>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = media_actor(&api.identity, &headers, false).await?;
    let Query(page) = page.map_err(|_| ArtifactError::Invalid)?;
    if method != Method::GET || page.after.as_deref().is_some_and(|v| !id_ok(v)) {
        return Err(ArtifactError::Invalid.into());
    }
    let mut tx = api
        .store
        .inner
        .pool
        .begin()
        .await
        .map_err(ArtifactError::Database)?;
    authority::scope(&mut tx, &actor, &owner, false).await?;
    let before = if let Some(cursor) = page.after {
        sqlx::query_scalar::<_,i64>("SELECT m.ordinal FROM personal_media_uploads m
            JOIN artifact_uploads u USING(artifact_id,owner_id) JOIN artifacts a USING(artifact_id,owner_id)
            WHERE m.owner_id=$1 AND m.user_id=$2 AND u.upload_id=$3 AND a.root_id=$4")
            .bind(&owner).bind(&actor.user).bind(cursor).bind(&api.store.inner.objects.root_id)
            .fetch_optional(&mut *tx).await.map_err(ArtifactError::Database)?.ok_or(ArtifactError::NotFound)?
    } else {
        i64::MAX
    };
    let mut rows=sqlx::query("SELECT a.*,u.upload_id,r.basis,r.protected_by_reference,
        floor(extract(epoch FROM r.anchor_at))::bigint AS anchor,
        floor(extract(epoch FROM r.due_at))::bigint AS due,
        coalesce(r.due_at<=clock_timestamp(),false) AS expired
        FROM personal_media_uploads m JOIN artifact_uploads u USING(artifact_id,owner_id)
        JOIN artifacts a USING(artifact_id,owner_id)
        CROSS JOIN LATERAL orange_artifact_retention(a.artifact_id) r
        WHERE m.owner_id=$1 AND m.user_id=$2 AND a.root_id=$3 AND a.creator_id=$2 AND a.resource_id IS NULL
        AND m.ordinal<$4 AND a.state<>'deleted' ORDER BY m.ordinal DESC LIMIT $5")
        .bind(&owner).bind(&actor.user).bind(&api.store.inner.objects.root_id).bind(before).bind(PAGE as i64+1)
        .fetch_all(&mut *tx).await.map_err(ArtifactError::Database)?;
    let more = rows.len() > PAGE;
    rows.truncate(PAGE);
    let mut data = Vec::new();
    for row in rows {
        let file = view(&row)?;
        let basis = match row
            .try_get::<&str, _>("basis")
            .map_err(ArtifactError::Database)?
        {
            "staging" => RetentionBasis::Staging,
            "published" => RetentionBasis::Published,
            "active_reference" => RetentionBasis::ActiveReference,
            "last_reference_released" => RetentionBasis::LastReferenceReleased,
            _ => return Err(ArtifactError::Integrity.into()),
        };
        let retention = ArtifactRetentionView {
            artifact_id: file.artifact_id.clone(),
            version_id: file.version_id.clone(),
            basis,
            anchor_unix: row
                .try_get::<Option<i64>, _>("anchor")
                .map_err(ArtifactError::Database)?
                .map(|v| v.to_string()),
            due_unix: row
                .try_get::<Option<i64>, _>("due")
                .map_err(ArtifactError::Database)?
                .map(|v| v.to_string()),
            protected_by_reference: row
                .try_get("protected_by_reference")
                .map_err(ArtifactError::Database)?,
        };
        data.push(MediaRow {
            file,
            retention,
            expired: row.try_get("expired").map_err(ArtifactError::Database)?,
        });
    }
    let next_cursor = data
        .last()
        .filter(|_| more)
        .map(|r| r.file.upload_id.clone());
    authority::finish(tx, &actor).await?;
    Ok(private(
        Json(MediaPage {
            capabilities: Capabilities::storage(),
            user_id: actor.user,
            owner_id: owner,
            data,
            next_cursor,
        })
        .into_response(),
    ))
}
async fn lookup(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(upload): Path<String>,
    RawQuery(query): RawQuery,
    method: Method,
) -> Result<Response, Error> {
    check_id(&upload, query)?;
    if method != Method::GET {
        return Err(ArtifactError::Invalid.into());
    }
    let (actor, owner) = media_actor(&api.identity, &headers, false).await?;
    Ok(private(
        Json(api.store.status(&actor, &owner, &upload).await?).into_response(),
    ))
}
async fn publish(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(upload): Path<String>,
    RawQuery(query): RawQuery,
    body: Body,
) -> Result<Response, Error> {
    check_id(&upload, query)?;
    let (actor, owner) = media_actor(&api.identity, &headers, true).await?;
    consent(&headers, &actor, &owner, &upload, UPLOAD_CONSENT)?;
    let format = Format::parse(one(&headers, "content-type")?).ok_or(ArtifactError::Invalid)?;
    let digest = one(&headers, "x-orange-sha256")?.to_owned();
    let raw = one(&headers, "content-length")?;
    let len = raw.parse::<usize>().map_err(|_| ArtifactError::Invalid)?;
    if len > format.limit() {
        return Err(Error(StatusCode::PAYLOAD_TOO_LARGE, "MEDIA_LIMIT"));
    }
    if len == 0
        || raw != len.to_string()
        || !valid_digest(&digest)
        || headers.contains_key("content-encoding")
    {
        return Err(ArtifactError::Invalid.into());
    }
    let permit = api
        .media_inputs
        .clone()
        .try_acquire_owned()
        .map_err(|_| ArtifactError::Busy)?;
    let mut tx = api
        .store
        .inner
        .pool
        .begin()
        .await
        .map_err(ArtifactError::Database)?;
    authority::scope(&mut tx, &actor, &owner, true).await?;
    authority::finish(tx, &actor).await?;
    let bytes = tokio::time::timeout(Duration::from_secs(90), axum::body::to_bytes(body, len))
        .await
        .map_err(|_| ArtifactError::Expired)?
        .map_err(|_| ArtifactError::Input)?;
    if bytes.len() != len {
        return Err(ArtifactError::Input.into());
    }
    let expected = digest.clone();
    let (bytes, _permit) = tokio::task::spawn_blocking(move || {
        if hex::encode(Sha256::digest(&bytes)) != expected {
            return Err(ArtifactError::Integrity);
        }
        orange_model_runtime::personal_media::inspect(format, &bytes)
            .map_err(|_| ArtifactError::Invalid)?;
        Ok((bytes, permit))
    })
    .await
    .map_err(|_| ArtifactError::Unavailable)??;
    let req = CreateUpload {
        upload_id: upload.clone(),
        sha256: digest,
        size_bytes: len.to_string(),
        media_type: format.mime().into(),
    };
    let original = api.store.begin_upload(&actor, &owner, &req).await?;
    if original.state == "deleted" {
        return Err(ArtifactError::Deleted.into());
    }
    let input = tokio_stream::iter([Ok(opendal::Buffer::from(bytes))]);
    let item = api.store.put(actor, owner, upload, input).await?;
    if item.version_id != original.version_id
        || item.artifact_id != original.artifact_id
        || item.state != "available"
    {
        return Err(ArtifactError::Integrity.into());
    }
    Ok(private(Json(item).into_response()))
}
async fn content(
    State(api): State<Api>,
    headers: HeaderMap,
    Path((upload, version)): Path<(String, String)>,
    RawQuery(query): RawQuery,
    method: Method,
) -> Result<Response, Error> {
    check_id(&upload, query)?;
    if method != Method::GET || !id_ok(&version) {
        return Err(ArtifactError::Invalid.into());
    }
    let (actor, owner) = media_actor(&api.identity, &headers, false).await?;
    download_as(api, actor, owner, upload, version).await
}
async fn remove(
    State(api): State<Api>,
    headers: HeaderMap,
    Path((upload, version)): Path<(String, String)>,
    RawQuery(query): RawQuery,
) -> Result<Response, Error> {
    check_id(&upload, query)?;
    if !id_ok(&version) {
        return Err(ArtifactError::Invalid.into());
    }
    let (actor, owner) = media_actor(&api.identity, &headers, true).await?;
    consent(&headers, &actor, &owner, &upload, DELETE_CONSENT)?;
    // Upload mappings and version IDs are immutable, including after tombstoning.
    let current = api.store.status(&actor, &owner, &upload).await?;
    if current.version_id != version {
        return Err(ArtifactError::Conflict.into());
    }
    let deleted = api
        .store
        .delete_with_reference_check(&actor, &owner, &upload, true)
        .await?;
    Ok(private(Json(deleted).into_response()))
}
