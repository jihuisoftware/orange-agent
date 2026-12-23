//! Return only the caller's identity and trial accounting evidence.
//! Never include either message, a job ID, or the counterparty's identity.
use super::*;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

fn conflict() -> UserApiError {
    UserApiError(StatusCode::CONFLICT, "REVIEW_CHANGED")
}
fn ticket(raw: &str) -> Result<uuid::Uuid, UserApiError> {
    let id = uuid::Uuid::parse_str(raw).map_err(|_| AuthError::Invalid)?;
    if id.get_version_num() != 4 || id.to_string() != raw {
        return Err(AuthError::Invalid.into());
    }
    Ok(id)
}

async fn access(
    identity: &UserIdentity,
    headers: &HeaderMap,
    writing: bool,
) -> Result<Access, UserApiError> {
    let a = Access::scoped(identity, headers, DesktopScope::Review, writing).await?;
    if a.environment != "dev" {
        return Err(AuthError::Forbidden.into());
    }
    Ok(a)
}
fn receipt(mut value: Value, supplier: bool) -> Result<Value, UserApiError> {
    value["party"] = json!(if supplier { "supplier" } else { "requester" });
    value.sort_all_objects();
    let mut h = Sha256::new();
    h.update(b"personal.delivery-review.v1\0");
    h.update(serde_json::to_vec(&value).map_err(|_| AuthError::Unavailable)?);
    value["basis"] = Value::String(hex::encode(h.finalize()));
    Ok(value)
}

pub(super) async fn list(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<Page>, QueryRejection>,
) -> Result<Json<Value>, UserApiError> {
    let mut a = access(&identity, &headers, false).await?;
    let Query(page) = query.map_err(|_| AuthError::Invalid)?;
    let cursor = page.after.as_deref().map(ticket).transpose()?;
    let sql="SELECT evidence,provider=$1 FROM personal_review_dialogue
       WHERE (provider=$1 OR (buyer=$1 AND requester=$2)) AND ($3::text IS NULL OR (opened_at,ticket) <
       (SELECT opened_at,ticket FROM personal_review_dialogue WHERE ticket=$3::text::uuid AND (provider=$1 OR (buyer=$1 AND requester=$2))))
       ORDER BY opened_at DESC,ticket DESC LIMIT 13";
    let rows: Vec<(Value, bool)> = sqlx::query_as(sql)
        .bind(&a.owner)
        .bind(&a.user)
        .bind(cursor.map(|id| id.to_string()))
        .fetch_all(&mut *a.tx)
        .await?;
    let more = rows.len() > 12;
    let items = rows
        .into_iter()
        .take(12)
        .map(|(v, s)| receipt(v, s))
        .collect::<Result<Vec<_>, _>>()?;
    let next = if more {
        items.last().map(|i| i["ticket"].clone())
    } else {
        None
    };
    let page = json!({"version":1,"scope":"delivery:review","owner_id":a.owner,"user_id":a.user,"items":items,"next":next});
    a.finish().await?;
    Ok(Json(page))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Decision {
    ticket: String,
    basis: String,
    position: String,
    confirmed: bool,
}

async fn current(a: &mut Access, id: &str) -> Result<Value, UserApiError> {
    let sql = "SELECT evidence,provider=$1 FROM personal_review_dialogue
        WHERE (provider=$1 OR (buyer=$1 AND requester=$2)) AND ticket=$3::text::uuid";
    let (value, supplier): (Value, bool) = sqlx::query_as(sql)
        .bind(&a.owner)
        .bind(&a.user)
        .bind(id)
        .fetch_optional(&mut *a.tx)
        .await?
        .ok_or_else(conflict)?;
    receipt(value, supplier)
}
pub(super) async fn respond(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    body: Result<Json<Decision>, JsonRejection>,
) -> Result<Json<Value>, UserApiError> {
    let mut a = access(&identity, &headers, true).await?;
    let Json(d) = body.map_err(|_| AuthError::Invalid)?;
    ticket(&d.ticket)?;
    if !d.confirmed
        || d.basis.len() != 64
        || !d
            .basis
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        || headers.get_all("idempotency-key").iter().count() != 1
        || headers.get("idempotency-key").and_then(|v| v.to_str().ok()) != Some(d.ticket.as_str())
    {
        return Err(AuthError::Invalid.into());
    }
    let party = match d.position.as_str() {
        "stand_by_delivery" | "acknowledge_issue" => "supplier",
        "agree" | "contest" => "requester",
        _ => return Err(AuthError::Invalid.into()),
    };
    // Same job lock as original assessment/withdrawal. Re-read the evidence
    // after waiting so two concurrent actions cannot both see an open ticket.
    let sql="SELECT j.job_id FROM jobs j JOIN personal_review_dialogue v USING(job_id)
        WHERE (provider=$1 OR (buyer=$1 AND requester=$2)) AND v.ticket=$3::text::uuid FOR UPDATE OF j";
    let job: String = sqlx::query_scalar(sql)
        .bind(&a.owner)
        .bind(&a.user)
        .bind(&d.ticket)
        .fetch_optional(&mut *a.tx)
        .await?
        .ok_or(UserApiError(StatusCode::NOT_FOUND, "NOT_FOUND"))?;
    let state = current(&mut a, &d.ticket).await?;
    if state["party"] != party {
        return Err(AuthError::Forbidden.into());
    }
    let prior: Option<(String, String, String)> = sqlx::query_as(
        "SELECT author,position,basis FROM personal_review_positions WHERE job_id=$1 AND party=$2",
    )
    .bind(&job)
    .bind(party)
    .fetch_optional(&mut *a.tx)
    .await?;
    if let Some((author, position, basis)) = prior {
        if author != a.user || d.position != position || d.basis != basis {
            return Err(conflict());
        }
    } else {
        let expected = if party == "supplier" {
            "awaiting_supplier"
        } else {
            "answered"
        };
        if state["basis"] != d.basis
            || state["state"] != expected
            || (d.position == "agree" && state["verified"] != true)
        {
            return Err(conflict());
        }
        sqlx::query("INSERT INTO personal_review_positions(job_id,party,author,position,basis) VALUES($1,$2,$3,$4,$5)")
            .bind(&job).bind(party).bind(&a.user).bind(&d.position).bind(&d.basis).execute(&mut *a.tx).await?;
        if d.position == "agree" {
            sqlx::query("INSERT INTO personal_review_closures(job_id,requester,action) VALUES($1,$2,'resolved')")
                .bind(&job).bind(&a.user).execute(&mut *a.tx).await?;
        }
    }
    let result = current(&mut a, &d.ticket).await?;
    a.finish().await?;
    Ok(Json(json!({"version":1,"item":result})))
}
