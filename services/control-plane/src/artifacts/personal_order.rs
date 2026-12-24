//! Dedicated text orders. Only a single user message may be uploaded for review.
//! Nothing from the local session, tool catalog or workspace is inherited.
use super::*;
use crate::{
    auth::routes::text_order_actor,
    store::{Store, StoreError, personal_order::terms_digest},
};
use axum::{extract::rejection::JsonRejection, routing::post};
use orange_protocol::{
    Money,
    personal_order::{Approval, Prepare, Review, Sources, Terms},
    personal_sharing::{Placement, SelectedReview, Selection, Source},
    pricing::{
        ConstrainedTextQuote, CreateConstrainedTextQuote, CreateTextQuote, TextCapacityQuery,
    },
};

pub(super) fn routes() -> Router<Api> {
    Router::new()
        .route("/network/v1/offers/status", get(offer_status))
        .route("/network/v1/offers/search", post(offers))
        .route(
            "/network/v1/offers/match",
            post(regional_match).layer(DefaultBodyLimit::max(4096)),
        )
        .route(
            "/network/v1/offers/check",
            post(check_selection).layer(DefaultBodyLimit::max(4096)),
        )
        .route("/network/v1/offers/review", post(prepare_selected))
        .route("/api/v1/automation/text-order/budgets", get(budgets))
        .route(
            "/api/v1/automation/text-order/first-budget",
            post(first_budget).layer(DefaultBodyLimit::max(1024)),
        )
        .route("/api/v1/automation/text-order/sharing", get(sharing))
        .route(
            "/api/v1/automation/text-order/assessment/{invocation}",
            get(assessment).post(change_assessment),
        )
        .route("/api/v1/automation/text-order/models", get(models))
        .route("/api/v1/automation/text-order/capacity", get(capacity))
        .route("/api/v1/automation/text-order/review", post(prepare))
        .route("/api/v1/automation/text-order/submit", post(submit))
        .route(
            "/api/v1/automation/text-order/orders/{invocation}",
            get(recover),
        )
        .layer(DefaultBodyLimit::max(300 * 1024))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Page {
    after: Option<String>,
}
async fn budgets(
    State(api): State<Api>,
    headers: HeaderMap,
    page: Result<Query<Page>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let Query(page) = page.map_err(|_| ArtifactError::Invalid)?;
    let mut tx = api
        .identity
        .pool
        .begin()
        .await
        .map_err(ArtifactError::Database)?;
    authority::scope(&mut tx, &actor, &owner, false).await?;
    let list = Store::budgets_for_owner(
        &mut tx,
        &actor.user,
        &owner,
        page.after.as_deref().unwrap_or(""),
        32,
    )
    .await
    .map_err(order_error)?;
    authority::finish(tx, &actor).await?;
    Ok(private(Json(list).into_response()))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FirstBudget {
    user_id: String,
    owner_id: String,
    limit: Money,
    confirmed: bool,
}
async fn first_budget(
    State(api): State<Api>,
    headers: HeaderMap,
    body: Result<Json<FirstBudget>, JsonRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    invocation_key(&headers, "first-personal-budget")?;
    if !request.confirmed || request.owner_id != owner || request.user_id != actor.user {
        return Err(ArtifactError::Forbidden.into());
    }
    let mut tx = api
        .identity
        .pool
        .begin()
        .await
        .map_err(ArtifactError::Database)?;
    authority::scope(&mut tx, &actor, &owner, true).await?;
    let budget = Store::first_order_budget(&mut tx, &owner, request.limit)
        .await
        .map_err(order_error)?;
    authority::finish(tx, &actor).await?;
    Ok(private(Json(budget).into_response()))
}

async fn models(State(api): State<Api>, headers: HeaderMap) -> Result<Response, Error> {
    let (actor, _) = text_order_actor(&api.identity, &headers).await?;
    Ok(private(
        Json(api.store.market_models(&actor).await?).into_response(),
    ))
}
/// This endpoint cannot accept a message, mint a quote, or create a job.
async fn offers(
    State(api): State<Api>,
    headers: HeaderMap,
    body: Result<Json<orange_protocol::personal_sharing::Search>, JsonRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let Json(search) = body.map_err(|_| ArtifactError::Invalid)?;
    let candidates = api
        .store
        .personal_directory(&actor, &owner, &search)
        .await?;
    Ok(private(Json(candidates).into_response()))
}

async fn regional_match(
    State(api): State<Api>,
    headers: HeaderMap,
    body: Result<Json<crate::artifacts::pricing::RegionalSearch>, JsonRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    let result = api.store.regional_match(&actor, &owner, request).await?;
    Ok(private(Json(result).into_response()))
}

async fn capacity(
    State(api): State<Api>,
    headers: HeaderMap,
    query: Result<Query<TextCapacityQuery>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let Query(q) = query.map_err(|_| ArtifactError::Invalid)?;
    let mut result = api.store.text_capacity(&actor, None, &q).await?.capacity;
    let codes: Vec<_> = result
        .candidates
        .iter()
        .map(|v| v.price.price_version.clone())
        .collect();
    if !codes.is_empty()
        && let Some(allowed) = legacy_prices(&api.identity.pool, &owner, &codes).await?
    {
        result
            .candidates
            .retain(|item| allowed.contains(&item.price.price_version));
        for item in &mut result.candidates {
            item.price.node_id = legacy_alias(&owner, &item.price.node_id)?;
        }
    }
    Ok(private(Json(result).into_response()))
}
// Unscoped discovery is available only to the original unpinned trial.
// A buyer cannot use this path to enumerate other rates on a scoped node
// or upload a message without first resolving the chosen permission.
async fn legacy_prices(
    pool: &PgPool,
    owner: &str,
    codes: &[String],
) -> Result<Option<Vec<String>>, ArtifactError> {
    Ok(sqlx::query_scalar("SELECT CASE WHEN NOT EXISTS(SELECT FROM personal_trial)
      THEN NULL::text[] ELSE ARRAY(SELECT p.price_version FROM text_prices p JOIN nodes n USING(node_id)
        JOIN personal_regions g USING(region_id)
        WHERE p.price_version=ANY($1::text[]) AND p.enabled AND g.accepting AND n.environment='dev'
          AND personal_trial_candidate($2,p.node_id)
          AND NOT EXISTS(SELECT FROM personal_invites i WHERE i.buyer=$2 AND i.node_id=p.node_id
              AND i.listing_id IS NULL AND i.revoked_at IS NULL AND i.price_pin IS NOT NULL)
          AND NOT EXISTS(SELECT FROM personal_listings l WHERE l.node_id=p.node_id AND l.stopped IS NULL AND l.price_pin IS NOT NULL)
        ) END").bind(codes).bind(owner).fetch_one(pool).await?)
}
fn legacy_alias(owner: &str, node: &str) -> Result<String, ArtifactError> {
    request_digest("personal-legacy-device-v1", &(owner, node))
        .map_err(|_| ArtifactError::Integrity)
}
fn invocation_key(headers: &HeaderMap, invocation: &str) -> Result<(), Error> {
    if headers.get_all("idempotency-key").iter().count() != 1 {
        return Err(ArtifactError::Invalid.into());
    }
    original_key(headers, invocation)
}
async fn prepare(
    State(api): State<Api>,
    headers: HeaderMap,
    body: Result<Json<Prepare>, JsonRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let Json(r) = body.map_err(|_| ArtifactError::Invalid)?;
    invocation_key(&headers, &r.invocation_id)?;
    if r.user_id != actor.user || r.owner_id != owner {
        return Err(ArtifactError::Forbidden.into());
    }
    // Check trial access before accepting any input bytes into the object store.
    if legacy_prices(
        &api.identity.pool,
        &owner,
        std::slice::from_ref(&r.price_version),
    )
    .await?
    .is_some_and(|versions| versions.is_empty())
    {
        return Err(ArtifactError::Forbidden.into());
    }
    upload_and_review(api, actor, owner, r, None).await
}

/// Verify a single pinned choice without accepting text, issuing a new
/// candidate or extending the original deadline. Review repeats the check.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CheckSelection {
    search: orange_protocol::personal_sharing::Search,
    selection: Selection,
}
async fn check_selection(
    State(api): State<Api>,
    headers: HeaderMap,
    body: Result<Json<CheckSelection>, JsonRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let Json(check) = body.map_err(|_| ArtifactError::Invalid)?;
    let (pinned, _) = api
        .store
        .resolve_selection(&actor, &owner, &check.search, &check.selection)
        .await
        .map_err(|err| match err {
            ArtifactError::NotReady => Error(StatusCode::CONFLICT, "OFFER_CHANGED"),
            other => other.into(),
        })?;
    let offer = check.selection.offer_id;
    let rate = request_digest("personal-match-rate-v1", &(&offer, &pinned.price_version))
        .map_err(|_| ArtifactError::Integrity)?;
    Ok(private(
        Json(serde_json::json!({"offer_id":offer,"rate":rate})).into_response(),
    ))
}

async fn prepare_selected(
    State(api): State<Api>,
    headers: HeaderMap,
    body: Result<Json<SelectedReview>, JsonRejection>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    invocation_key(&headers, &request.invocation_id)?;
    if request.user_id != actor.user || request.owner_id != owner {
        return Err(ArtifactError::Forbidden.into());
    }
    // Resolve against current eligibility before storing even the single message.
    // A stale selection never falls back to the other channel of this node.
    let (pinned, epoch) = api
        .store
        .resolve_selection(&actor, &owner, &request.search, &request.selection)
        .await?;
    let r = Prepare {
        user_id: request.user_id,
        owner_id: request.owner_id,
        invocation_id: request.invocation_id,
        root_budget_id: request.root_budget_id,
        price_version: pinned.price_version.clone(),
        placement: orange_protocol::pricing::TextPlacement {
            region_id: pinned.region.clone(),
            model_version: pinned.model_version.clone(),
            max_amount: request.search.maximum,
        },
        output_limit: request.search.output_limit,
        prompt: request.prompt,
        consent: request.consent,
    };
    upload_and_review(
        api,
        actor,
        owner,
        r,
        Some((request.selection, pinned, epoch)),
    )
    .await
}

async fn upload_and_review(
    api: Api,
    actor: ArtifactActor,
    owner: String,
    r: Prepare,
    selected: Option<(Selection, Placement, i64)>,
) -> Result<Response, Error> {
    let bytes = r.input().map_err(|_| ArtifactError::Invalid)?;
    let upload_id = request_digest(
        "personal.text.upload.v1",
        &(&owner, &actor.user, &r.invocation_id),
    )
    .map_err(|_| ArtifactError::Invalid)?;
    let upload = CreateUpload {
        upload_id: upload_id.clone(),
        sha256: hex::encode(Sha256::digest(&bytes)),
        size_bytes: bytes.len().to_string(),
        media_type: "application/json".into(),
    };
    let descriptor = api.store.begin_upload(&actor, &owner, &upload).await?;
    if descriptor.state != "available" {
        api.store
            .put(
                actor.clone(),
                owner.clone(),
                upload_id.clone(),
                tokio_stream::iter([Ok(opendal::Buffer::from(bytes))]),
            )
            .await?;
    }
    let req = CreateConstrainedTextQuote {
        request: CreateTextQuote {
            request_id: upload_id.clone(),
            root_budget_id: r.root_budget_id.clone(),
            price_version: r.price_version.clone(),
            input_upload_id: upload_id,
            input_version_id: descriptor.version_id,
            output_limit: r.output_limit,
        },
        placement: r.placement.clone(),
    };
    let quoted = api
        .store
        .constrained_text_quote(&actor, &owner, &req)
        .await?;
    let review = record_review(&api.identity.pool, &actor, &r, quoted, selected).await?;
    Ok(private(Json(review).into_response()))
}

fn money(n: i64) -> Result<Money, ArtifactError> {
    Ok(Money(
        orange_domain::Credits::new(n).map_err(|_| ArtifactError::Integrity)?,
    ))
}
async fn record_review(
    pool: &PgPool,
    actor: &ArtifactActor,
    r: &Prepare,
    quoted: ConstrainedTextQuote,
    selected: Option<(Selection, Placement, i64)>,
) -> Result<Review, ArtifactError> {
    if actor.order.is_none() || r.user_id != actor.user {
        return Err(ArtifactError::Forbidden);
    }
    let mut tx = pool.begin().await?;
    authority::scope(&mut tx, actor, &r.owner_id, true).await?;
    let row=sqlx::query("SELECT w.gift,w.earned,w.purchased,b.limit_amount-b.spent-b.reserved AS remaining,
        m.input_version_id,m.input_price,m.output_price,m.fee_bps,a.sha256,p.target_node_id,m.provider_owner_id,
        EXISTS(SELECT FROM personal_trial) AS pilot,
        floor(extract(epoch FROM clock_timestamp()))::bigint AS observed
        FROM quotes q JOIN budget_roots b USING(owner_id,root_budget_id)
        JOIN wallets w USING(owner_id) JOIN quote_metering m ON m.quote_id=q.quote_id AND m.owner_id=q.owner_id
        JOIN quote_execution_plans p ON p.quote_id=q.quote_id
        JOIN artifacts a ON a.artifact_id=m.input_artifact_id AND a.version_id=m.input_version_id
        WHERE q.owner_id=$1 AND q.quote_id=$2 AND m.requester_id=$3 AND b.state='active'
        AND a.creator_id=m.requester_id AND a.owner_id=q.owner_id AND a.state='available' AND a.resource_id IS NULL
        AND orange_artifact_content_live(a.artifact_id) AND q.expires_at>clock_timestamp()
        AND NOT EXISTS(SELECT 1 FROM test_dispute_work d WHERE d.owner_id=q.owner_id AND d.blocks_spend AND q.max_amount>0)
        FOR SHARE OF a")
        .bind(&r.owner_id).bind(&quoted.quote.quote_id).bind(&actor.user).fetch_optional(&mut *tx).await?.ok_or(ArtifactError::NotReady)?;
    let mut node_id: String = row.try_get("target_node_id")?;
    if selected.is_none() && row.try_get::<bool, _>("pilot")? {
        node_id = legacy_alias(&r.owner_id, &node_id)?;
    }
    let mut grant = None;
    let mut listing = None;
    if let Some((s, p, _)) = &selected {
        if p.node != node_id
            || p.provider != row.try_get::<String, _>("provider_owner_id")?
            || i32::from(p.fee_bps) != row.try_get::<i32, _>("fee_bps")?
            || p.meter_digest != quoted.quote.meter_profile_digest
            || p.input_price != money(row.try_get("input_price")?)?
            || p.output_price != money(row.try_get("output_price")?)?
            || s.valid_until <= row.try_get::<i64, _>("observed")?
        {
            return Err(ArtifactError::NotReady);
        }
        node_id = s.alias();
        match p.source {
            Source::FriendGrant => grant = Some(&p.source_id),
            Source::PublicListing => listing = Some(&p.source_id),
        }
    }
    let terms = Terms {
        user_id: actor.user.clone(),
        owner_id: r.owner_id.clone(),
        input_version_id: row.try_get("input_version_id")?,
        input_sha256: row.try_get("sha256")?,
        quote: quoted.quote,
        placement: quoted.placement,
        node_id,
        selection: selected.as_ref().map(|(s, _, _)| s.clone()),
        input_price: money(row.try_get("input_price")?)?,
        output_price: money(row.try_get("output_price")?)?,
        fee_bps: row
            .try_get::<i32, _>("fee_bps")?
            .try_into()
            .map_err(|_| ArtifactError::Integrity)?,
    };
    r.matches(&terms).map_err(|_| ArtifactError::Integrity)?;
    let digest = terms_digest(&terms).map_err(|_| ArtifactError::Integrity)?;
    sqlx::query("INSERT INTO personal_text_reviews(quote_id,terms_digest,offer_id,friend_id,listing_id,policy_epoch,trial_epoch,offer_until,region_epoch)
        VALUES($1,$2,$3,$4::text::uuid,$5::text::uuid,$6,$7,$8,$9) ON CONFLICT(quote_id) DO NOTHING")
        .bind(&terms.quote.quote_id).bind(&digest).bind(terms.selection.as_ref().map(|s| &s.offer_id))
        .bind(grant).bind(listing).bind(selected.as_ref().map(|(_,p,_)|p.policy_epoch))
        .bind(selected.as_ref().map(|(_,p,_)|p.source_revision)).bind(terms.selection.as_ref().map(|s|s.valid_until))
        .bind(selected.as_ref().map(|(_,_,epoch)|*epoch))
        .execute(&mut *tx).await.map_err(|err| if err.as_database_error().and_then(|e|e.code()).as_deref()==Some("OP501"){ArtifactError::NotReady}else{err.into()})?;
    let prior: String =
        sqlx::query_scalar("SELECT terms_digest FROM personal_text_reviews WHERE quote_id=$1")
            .bind(&terms.quote.quote_id)
            .fetch_one(&mut *tx)
            .await?;
    if prior != digest {
        return Err(ArtifactError::Conflict);
    }
    let review = Review {
        terms,
        observed_unix: row.try_get::<i64, _>("observed")?.to_string(),
        budget_remaining: money(row.try_get("remaining")?)?,
        available: Sources {
            gift: money(row.try_get("gift")?)?,
            earned: money(row.try_get("earned")?)?,
            purchased: money(row.try_get("purchased")?)?,
        },
    };
    if let Ok(hold) = review.preview(&actor.user, &r.owner_id, Duration::ZERO) {
        let id = &review.terms.quote.quote_id;
        let digest = crate::store::personal_order::preview_digest(actor, id, hold)
            .map_err(|_| ArtifactError::Integrity)?;
        sqlx::query("INSERT INTO personal_text_previews(quote_id,preview_digest) VALUES($1,$2) ON CONFLICT DO NOTHING")
            .bind(id).bind(digest).execute(&mut *tx).await?;
    }
    authority::finish(tx, actor).await?;
    Ok(review)
}
fn order_error(err: StoreError) -> Error {
    match err {
        StoreError::Forbidden => ArtifactError::Forbidden.into(),
        StoreError::Invalid => ArtifactError::Invalid.into(),
        StoreError::Database(sqlx::Error::Database(e)) if e.code().as_deref() == Some("OP501") => {
            Error(StatusCode::CONFLICT, "TRIAL_NOT_ELIGIBLE")
        }
        StoreError::Database(_) | StoreError::Migration(_) => ArtifactError::Unavailable.into(),
        StoreError::QuoteExpired => Error(StatusCode::CONFLICT, "QUOTE_EXPIRED"),
        StoreError::QuoteAuthorityChanged => Error(StatusCode::CONFLICT, "FUNDING_CHANGED"),
        StoreError::Balance => Error(StatusCode::CONFLICT, "INSUFFICIENT_FUNDS"),
        StoreError::Budget | StoreError::BudgetClosing => {
            Error(StatusCode::CONFLICT, "INSUFFICIENT_BUDGET")
        }
        StoreError::SpendingPaused => Error(StatusCode::CONFLICT, "SPENDING_PAUSED"),
        _ => Error(StatusCode::CONFLICT, "ORDER_REJECTED"),
    }
}
async fn submit(
    State(api): State<Api>,
    headers: HeaderMap,
    body: Result<Json<Approval>, JsonRejection>,
) -> Result<Response, Error> {
    let (actor, _) = text_order_actor(&api.identity, &headers).await?;
    let Json(order) = body.map_err(|_| ArtifactError::Invalid)?;
    invocation_key(&headers, &order.terms.quote.invocation_id)?;
    let job = Store::from_pool(api.identity.pool)
        .submit_personal_order(&actor, &order)
        .await
        .map_err(order_error)?;
    Ok(private(Json(job).into_response()))
}

/// Reconcile a lost response without creating an order or exposing a different
/// job submitted by the same account through another channel.
async fn recover(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(invocation): Path<String>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    if !valid_id(&invocation) || matches!(invocation.as_str(), "." | "..") {
        return Err(ArtifactError::Invalid.into());
    }
    let mut tx = api
        .identity
        .pool
        .begin()
        .await
        .map_err(ArtifactError::Database)?;
    authority::scope(&mut tx, &actor, &owner, false).await?;
    let row = sqlx::query(
        "SELECT j.* FROM jobs j JOIN personal_text_approvals a
        ON a.job_id=j.job_id AND a.quote_id=j.quote_id
        WHERE j.owner_id=$1 AND j.submitting_user_id=$2 AND j.invocation_id=$3 FOR SHARE OF j",
    )
    .bind(&owner)
    .bind(&actor.user)
    .bind(invocation)
    .fetch_optional(&mut *tx)
    .await
    .map_err(ArtifactError::Database)?
    .ok_or(ArtifactError::NotFound)?;
    let job = crate::store::job_view(&row).map_err(order_error)?;
    authority::finish(tx, &actor).await?;
    Ok(private(Json(job).into_response()))
}

/// Quota status is independent of device online status. No node IDs, other
/// buyers, shared listing expenditure or credentials leave this handler.
async fn offer_status(State(api): State<Api>, headers: HeaderMap) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let mut tx = api
        .identity
        .pool
        .begin()
        .await
        .map_err(ArtifactError::Database)?;
    authority::scope(&mut tx, &actor, &owner, false).await?;
    let rows=sqlx::query("WITH policy AS (
       SELECT CASE WHEN paused THEN 'paused' WHEN ends_at<=clock_timestamp() THEN 'expired'
         WHEN EXISTS(SELECT FROM personal_listings WHERE stopped IS NULL AND ends>clock_timestamp()) THEN 'market'
         ELSE 'invited' END AS mode,sandbox_funds FROM personal_trial
    ), routes AS (
       SELECT true AS friend,i.invite_id AS ref,i.provider,n.region_id,i.expires_at AS ends,
              i.max_jobs-i.used_jobs AS remaining,i.max_credits-i.held-i.spent AS amount,i.held,i.spent,i.allow_free,
              (g.accepting AND personal_invitation_live(i.invite_id,$1,i.node_id)) AS live
         FROM personal_invites i JOIN nodes n USING(node_id) JOIN personal_regions g USING(region_id)
        WHERE i.buyer=$1 AND i.listing_id IS NULL AND i.revoked_at IS NULL AND n.owner_id=i.provider AND n.environment='dev'
       UNION ALL
       SELECT false,l.listing_id,l.provider,n.region_id,l.ends,l.max_jobs-l.used_jobs,
              l.max_credits-l.held-l.spent,0,0,l.allow_free,g.accepting
         FROM personal_listings l JOIN nodes n USING(node_id) JOIN personal_regions g USING(region_id)
        WHERE personal_listing_live(l.listing_id,$1,l.node_id)
          AND NOT EXISTS(SELECT FROM personal_invites i WHERE i.buyer=$1 AND i.listing_id=l.listing_id AND i.revoked_at IS NOT NULL)
    )
    SELECT p.*,r.friend,r.ref::text AS origin,r.provider,r.region_id,
        floor(extract(epoch FROM r.ends))::bigint::text AS deadline,r.remaining,
        r.amount::text AS amount,r.held::text AS held,r.spent::text AS spent,r.allow_free,
        (r.live AND r.remaining>0 AND (r.allow_free OR r.amount>0)) AS eligible
      FROM policy p LEFT JOIN routes r ON true
     ORDER BY eligible DESC,r.friend DESC,r.ends DESC,r.ref LIMIT 32").bind(&owner)
        .fetch_all(&mut *tx).await.map_err(ArtifactError::Database)?;
    let mut mode = "unconfigured";
    let mut sandbox = false;
    let mut routes = Vec::new();
    for row in &rows {
        mode = row.try_get("mode").map_err(ArtifactError::Database)?;
        sandbox = row
            .try_get("sandbox_funds")
            .map_err(ArtifactError::Database)?;
        let Some(friend) = row
            .try_get::<Option<bool>, _>("friend")
            .map_err(ArtifactError::Database)?
        else {
            continue;
        };
        let source = if friend {
            Source::FriendGrant
        } else {
            Source::PublicListing
        };
        let text = |key: &str| {
            row.try_get::<String, _>(key)
                .map_err(ArtifactError::Database)
        };
        let alias = request_digest(
            "personal-offer-alias-v1",
            &(&owner, source, text("origin")?, text("provider")?),
        )
        .map_err(|_| ArtifactError::Integrity)?;
        routes.push(serde_json::json!({
            "provider_alias":alias,"source":source,"region":text("region_id")?,"ends_unix":text("deadline")?,
            "amount_left":text("amount")?,"held":text("held")?,"spent":text("spent")?,
            "jobs_left":row.try_get::<i32,_>("remaining").map_err(ArtifactError::Database)?,
            "eligible":row.try_get::<bool,_>("eligible").map_err(ArtifactError::Database)?,
            "free":row.try_get::<bool,_>("allow_free").map_err(ArtifactError::Database)?,
        }));
    }
    authority::finish(tx, &actor).await?;
    Ok(private(
        Json(
            serde_json::json!({"version":2,"owner_id":owner,"user_id":actor.user,"mode":mode,
        "sandbox_funds":sandbox,"routes":routes}),
        )
        .into_response(),
    ))
}

/// Read-only status under the existing personal order grant. Never expose
/// provider account IDs, other participants, wallet keys or invitation secrets.
async fn sharing(State(api): State<Api>, headers: HeaderMap) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    let mut tx = api
        .identity
        .pool
        .begin()
        .await
        .map_err(ArtifactError::Database)?;
    authority::scope(&mut tx, &actor, &owner, false).await?;
    let mut page:serde_json::Value=sqlx::query_scalar("SELECT jsonb_build_object(
         'version',1,'owner_id',$1::text,'user_id',$2::text,
         'mode',coalesce((SELECT CASE WHEN paused THEN 'paused' WHEN ends_at<=clock_timestamp() THEN 'expired' WHEN EXISTS(SELECT FROM personal_listings WHERE stopped IS NULL AND ends>clock_timestamp()) THEN 'market' ELSE 'invited' END FROM personal_trial),'unconfigured'),
         'routes',coalesce((SELECT jsonb_agg(jsonb_build_object('node_id',node_id,
           'region',region_id,'ends_unix',floor(extract(epoch FROM expires_at))::bigint::text,
           'jobs_left',max_jobs-used_jobs,'amount_left',(max_credits-held-spent)::text,
           'held',held::text,'spent',spent::text,'eligible',eligible) ORDER BY expires_at,node_id) FROM (
              SELECT i.node_id,n.region_id,i.expires_at,i.max_jobs,i.used_jobs,i.max_credits,i.held,i.spent,
                     personal_trial_candidate(i.buyer,n.node_id) AS eligible
              FROM personal_invites i JOIN nodes n USING(node_id)
              WHERE i.buyer=$1 AND i.revoked_at IS NULL AND i.listing_id IS NULL AND n.owner_id=i.provider AND n.environment='dev'
              UNION ALL
              SELECT l.node_id,n.region_id,l.ends,l.max_jobs-l.used_jobs,0,l.max_credits-l.held-l.spent,0,0,
                     personal_trial_candidate($1,n.node_id) AS eligible
              FROM personal_listings l JOIN nodes n USING(node_id)
              WHERE personal_listing_live(l.listing_id,$1,l.node_id) AND l.max_credits>l.held+l.spent
               AND NOT EXISTS(SELECT FROM personal_invites i WHERE i.buyer=$1 AND i.node_id=l.node_id AND i.revoked_at IS NULL AND i.listing_id IS NULL)
              ORDER BY expires_at DESC,node_id LIMIT 32) AS recent),'[]'::jsonb))")
        .bind(&owner).bind(&actor.user).fetch_one(&mut *tx).await.map_err(ArtifactError::Database)?;
    for route in page["routes"]
        .as_array_mut()
        .ok_or(ArtifactError::Integrity)?
    {
        let raw = route["node_id"].as_str().ok_or(ArtifactError::Integrity)?;
        route["node_id"] = legacy_alias(&owner, raw)?.into();
    }
    authority::finish(tx, &actor).await?;
    Ok(private(Json(page).into_response()))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReviewDecision {
    job_id: String,
    action: String,
    ticket: Option<String>,
    confirmed: bool,
}

async fn assessment(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(invocation): Path<String>,
) -> Result<Response, Error> {
    assess(api, headers, invocation, None).await
}
async fn change_assessment(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(invocation): Path<String>,
    body: Result<Json<ReviewDecision>, JsonRejection>,
) -> Result<Response, Error> {
    let Json(action) = body.map_err(|_| ArtifactError::Invalid)?;
    if !action.confirmed {
        return Err(ArtifactError::Invalid.into());
    }
    invocation_key(&headers, &invocation)?;
    assess(api, headers, invocation, Some(action)).await
}
/// User-scoped delivery review. Recompute the two independently rounded
/// amounts from committed usage. A review never inserts a monetary posting.
async fn assess(
    api: Api,
    headers: HeaderMap,
    invocation: String,
    change: Option<ReviewDecision>,
) -> Result<Response, Error> {
    let (actor, owner) = text_order_actor(&api.identity, &headers).await?;
    if !valid_id(&invocation) || matches!(invocation.as_str(), "." | "..") {
        return Err(ArtifactError::Invalid.into());
    }
    let mut tx = api
        .identity
        .pool
        .begin()
        .await
        .map_err(ArtifactError::Database)?;
    authority::scope(&mut tx, &actor, &owner, change.is_some()).await?;
    let user = actor.user.clone();
    let row:(String,serde_json::Value,bool,bool)=sqlx::query_as(
        "SELECT j.job_id,jsonb_build_object(
        'input_units',x.input_units::text,'output_units',x.output_units::text,'input_price',x.input_price::text,
        'output_price',x.output_price::text,'maximum',j.reserved::text,'charge',x.charge::text,
        'platform_fee',x.platform_fee::text,'provider_pending',x.provider_pending::text,
        'node_id',x.node_id,'price_version',x.price_version,
        'result_available',coalesce(orange_artifact_content_live(c.artifact_id),false)),
        x.verified, r.offer_id IS NULL AS legacy
        FROM jobs j JOIN personal_trial_receipts x USING(job_id)
        JOIN personal_text_reviews r ON r.quote_id=j.quote_id
        JOIN job_response_commits c ON c.job_id=j.job_id
        WHERE j.owner_id=$1 AND j.submitting_user_id=$2 AND j.invocation_id=$3 AND j.settlement_state='settled'
        FOR UPDATE OF j")
        .bind(&owner).bind(&user).bind(&invocation).fetch_optional(&mut *tx).await
        .map_err(ArtifactError::Database)?.ok_or(ArtifactError::NotFound)?;
    let (job, mut evidence, verified, legacy) = row;
    if legacy {
        let raw = evidence["node_id"]
            .as_str()
            .ok_or(ArtifactError::Integrity)?;
        evidence["node_id"] = legacy_alias(&owner, raw)?.into();
    }
    if let Some(decision) = change {
        if decision.job_id != job {
            return Err(ArtifactError::Forbidden.into());
        }
        let action = decision.action.as_str();
        if matches!(action, "charge" | "delivery" | "quality") && decision.ticket.is_none() {
            let disposition = if verified && action == "charge" {
                "verified"
            } else {
                "needs_review"
            };
            sqlx::query("INSERT INTO personal_delivery_reviews(job_id,requester,ticket,category,evidence,disposition)
               VALUES($1,$2,gen_random_uuid(),$3,$4,$5) ON CONFLICT(job_id) DO NOTHING")
                .bind(&job).bind(&user).bind(action).bind(&evidence).bind(disposition).execute(&mut *tx).await.map_err(ArtifactError::Database)?;
            let same:bool=sqlx::query_scalar("SELECT EXISTS(SELECT FROM personal_delivery_reviews WHERE job_id=$1 AND requester=$2 AND category=$3)")
                .bind(&job).bind(&user).bind(action).fetch_one(&mut *tx).await.map_err(ArtifactError::Database)?;
            if !same {
                return Err(ArtifactError::Conflict.into());
            }
        } else if matches!(action, "accepted" | "withdrawn") {
            let ticket = decision.ticket.ok_or(ArtifactError::Invalid)?;
            let allowed:bool=sqlx::query_scalar("SELECT EXISTS(SELECT FROM personal_delivery_reviews WHERE job_id=$1 AND requester=$2 AND ticket::text=$3
                AND ($4='withdrawn' OR (disposition='verified' AND $5)))")
                .bind(&job).bind(&user).bind(&ticket).bind(action).bind(verified).fetch_one(&mut *tx).await.map_err(ArtifactError::Database)?;
            if !allowed {
                return Err(ArtifactError::Conflict.into());
            }
            sqlx::query("INSERT INTO personal_review_closures(job_id,requester,action) VALUES($1,$2,$3) ON CONFLICT(job_id) DO NOTHING")
                .bind(&job).bind(&user).bind(action).execute(&mut *tx).await.map_err(ArtifactError::Database)?;
            let actual: String = sqlx::query_scalar(
                "SELECT action FROM personal_review_closures WHERE job_id=$1 AND requester=$2",
            )
            .bind(&job)
            .bind(&user)
            .fetch_one(&mut *tx)
            .await
            .map_err(ArtifactError::Database)?;
            if actual != action {
                return Err(ArtifactError::Conflict.into());
            }
        } else {
            return Err(ArtifactError::Invalid.into());
        }
    }
    let review:Option<serde_json::Value>=sqlx::query_scalar("SELECT jsonb_build_object('ticket',r.ticket::text,'category',r.category,
       'status',coalesce(c.action,r.disposition)) FROM personal_delivery_reviews r LEFT JOIN personal_review_closures c USING(job_id,requester)
       WHERE r.job_id=$1 AND r.requester=$2").bind(&job).bind(&user).fetch_optional(&mut *tx).await.map_err(ArtifactError::Database)?;
    authority::finish(tx, &actor).await?;
    Ok(private(
        Json(
            serde_json::json!({"version":1,"user_id":user,"owner_id":owner,"job_id":job,
         "invocation_id":invocation,"evidence":evidence,"verified":verified,"review":review}),
        )
        .into_response(),
    ))
}
