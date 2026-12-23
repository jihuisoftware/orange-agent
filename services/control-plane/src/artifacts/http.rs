//! User object endpoints and separate, scoped personal desktop orders.
//! Neither a development owner header nor a Worker credential grants access.
#[path = "personal_cancel.rs"]
mod personal_cancel;
#[path = "personal_media.rs"]
mod personal_media;
#[path = "personal_order.rs"]
mod personal_order;
#[path = "personal_result.rs"]
mod personal_result;
#[path = "personal_stream.rs"]
mod personal_stream;
#[path = "job_socket.rs"]
mod socket;
use super::*;
use crate::auth::{AuthError, users::UserIdentity};
use axum::{
    Json, Router,
    body::{Body, Bytes},
    extract::{DefaultBodyLimit, Path, Query, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
};
use serde::Deserialize;
#[derive(Clone)]
struct Api {
    identity: UserIdentity,
    store: ArtifactStore,
    downloads: Arc<Semaphore>,
    media_inputs: Arc<Semaphore>,
    event_connections: socket::Admissions,
    #[cfg(unix)]
    audio: Option<AudioMeter>,
}
pub fn router(identity: UserIdentity, store: ArtifactStore) -> Router {
    build_router(
        identity,
        store,
        #[cfg(unix)]
        None,
    )
}
pub fn build_router(
    identity: UserIdentity,
    store: ArtifactStore,
    #[cfg(unix)] audio: Option<AudioMeter>,
) -> Router {
    let connectors = crate::auth::routes::hosted_connector_router(identity.clone(), store.clone());
    Router::new()
        .merge(personal_media::routes())
        .merge(personal_cancel::routes())
        .merge(personal_stream::routes())
        .merge(personal_order::routes())
        .merge(personal_result::routes())
        .route(
            "/api/v1/owners/{owner}/worker-offers/{kind}",
            get(provider_offers),
        )
        .route(
            "/api/v1/owners/{owner}/worker-offers/{kind}/{price}/minimum-net-rates",
            axum::routing::put(set_provider_floor),
        )
        .route(
            "/api/v1/owners/{owner}/quotes/{quote}/funding",
            get(quote_funding),
        )
        .route("/api/v1/agent/runs/{run}/model", get(cloud_status))
        .route(
            "/api/v1/agent/runs/{run}/model/quotes",
            axum::routing::post(cloud_quote),
        )
        .route(
            "/api/v1/agent/runs/{run}/model/submit",
            axum::routing::post(cloud_submit),
        )
        .route("/api/v1/agent/runs/{run}/model/result", get(cloud_result))
        .route(
            "/api/v1/agent/runs/{run}/model/continuation",
            axum::routing::post(cloud_continuation),
        )
        .route("/api/v1/agent/runs/{run}/model/history", get(cloud_history))
        .route("/api/v1/agent/runs/{run}/model/usage", get(cloud_usage))
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}/upload-authorizations",
            get(latest_upload).post(authorize_upload),
        )
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}/upload-authorizations/{transfer}",
            get(observe_upload),
        )
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}/upload-confirmations",
            axum::routing::post(confirm_upload),
        )
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}/download-authorizations",
            axum::routing::post(download_authorization),
        )
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}/image-output-inspection",
            get(image_inspection),
        )
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}/transcription-measurements",
            axum::routing::post(audio_measurement),
        )
        .route(
            "/api/v1/owners/{owner}/transcription-input-grants",
            axum::routing::post(create_audio_grant),
        )
        .route(
            "/api/v1/owners/{owner}/transcription-input-grants/{id}",
            get(audio_grant_status).delete(revoke_audio_grant),
        )
        .route("/api/v1/transcription-targets/{id}", get(audio_target))
        .route(
            "/api/v1/owners/{owner}/transcription-input-grants/{id}/prices",
            get(audio_prices),
        )
        .route(
            "/api/v1/owners/{owner}/transcription-quotes",
            axum::routing::post(audio_quote),
        )
        .route("/api/v1/models", get(market_models))
        .route("/api/v1/text-prices", get(prices))
        .route("/api/v1/text-capacity", get(text_capacity))
        .route(
            "/api/v1/owners/{owner}/market-text-quotes",
            axum::routing::post(owner_market_quote),
        )
        .route("/api/v1/owners/{owner}/text-prices", get(owner_text_prices))
        .route(
            "/api/v1/owners/{owner}/text-capacity",
            get(owner_text_capacity),
        )
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}/retention",
            get(retention),
        )
        .route(
            "/api/v1/owners/{owner}/constrained-text-quotes",
            axum::routing::post(constrained_text_quote),
        )
        .route(
            "/api/v1/owners/{owner}/text-quotes",
            axum::routing::post(text_quote),
        )
        .route(
            "/api/v1/owners/{owner}/upload-capacity",
            get(upload_capacity),
        )
        .route(
            "/api/v1/owners/{owner}/uploads",
            axum::routing::post(create),
        )
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}",
            get(status).delete(delete),
        )
        .route(
            "/api/v1/owners/{owner}/uploads/{upload}/content",
            get(download).put(upload),
        )
        .route(
            "/api/v1/owners/{owner}/jobs",
            get(job_list).post(submit_job),
        )
        .route(
            "/api/v1/owners/{owner}/jobs/{job}/events/ws",
            get(socket::upgrade),
        )
        .route("/api/v1/owners/{owner}/jobs/{job}", get(job_status))
        .route("/api/v1/owners/{owner}/jobs/{job}/events", get(job_events))
        .route(
            "/api/v1/owners/{owner}/jobs/{job}/placement",
            get(job_placement),
        )
        .route(
            "/api/v1/owners/{owner}/jobs/{job}/execution-capacity",
            get(job_execution_capacity),
        )
        .route(
            "/api/v1/owners/{owner}/jobs/{job}/attempts",
            get(job_attempts),
        )
        .route(
            "/api/v1/owners/{owner}/invocations/{invocation}/withdraw",
            axum::routing::post(withdraw_invocation),
        )
        .route(
            "/api/v1/owners/{owner}/jobs/by-invocation/{invocation}",
            get(job_lookup),
        )
        .route("/api/v1/owners/{owner}/jobs/{job}/result", get(job_result))
        .route(
            "/api/v1/owners/{owner}/jobs/{job}/cancel",
            axum::routing::post(cancel_job),
        )
        .route(
            "/api/v1/owners/{owner}/jobs/{job}/input",
            axum::routing::post(bind_input),
        )
        .layer(DefaultBodyLimit::max(64 * 1024))
        .with_state(Api {
            identity,
            store,
            downloads: Arc::new(Semaphore::new(2)),
            media_inputs: Arc::new(Semaphore::new(2)),
            event_connections: socket::Admissions::new(),
            #[cfg(unix)]
            audio,
        })
        .merge(connectors)
}
async fn audio_prices(
    State(api): State<Api>,
    Path((owner, id)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.audio_prices(&actor, &owner, &id).await?).into_response(),
    ))
}
async fn audio_quote(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    body: Result<
        Json<orange_protocol::pricing::CreateTranscriptionQuote>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(req) = body.map_err(|_| ArtifactError::Invalid)?;
    original_key(&headers, &req.request_id)?;
    Ok(private(
        (
            StatusCode::CREATED,
            Json(api.store.audio_quote(&actor, &owner, &req).await?),
        )
            .into_response(),
    ))
}
async fn audio_target(
    State(api): State<Api>,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.audio_target(&actor, &id).await?).into_response(),
    ))
}
async fn create_audio_grant(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    body: Result<
        Json<orange_protocol::pricing::CreateTranscriptionInputGrant>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(r) = body.map_err(|_| ArtifactError::Invalid)?;
    original_key(&headers, &r.grant_id)?;
    #[cfg(unix)]
    {
        let meter = api.audio.as_ref().ok_or(ArtifactError::Unavailable)?;
        Ok(private(
            Json(
                api.store
                    .grant_audio_input(meter, &actor, &owner, &r)
                    .await?,
            )
            .into_response(),
        ))
    }
    #[cfg(not(unix))]
    {
        let _ = (actor, owner, r);
        Err(ArtifactError::Unavailable.into())
    }
}
async fn audio_grant_status(
    State(api): State<Api>,
    Path((owner, id)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.audio_grant_status(&actor, &owner, &id).await?).into_response(),
    ))
}
async fn revoke_audio_grant(
    State(api): State<Api>,
    Path((owner, id)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    original_key(&headers, &id)?;
    Ok(private(
        Json(api.store.revoke_audio_input(&actor, &owner, &id).await?).into_response(),
    ))
}
async fn audio_measurement(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    body: Result<
        Json<orange_protocol::pricing::MeasureAudio>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    original_key(&headers, &upload)?;
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    #[cfg(unix)]
    {
        let meter = api.audio.as_ref().ok_or(ArtifactError::Unavailable)?;
        let measured = meter
            .measure(&api.store, &actor, &owner, &upload, &request.version_id)
            .await?;
        Ok(private(Json(measured).into_response()))
    }
    #[cfg(not(unix))]
    {
        let _ = (actor, owner, upload, request);
        Err(ArtifactError::Unavailable.into())
    }
}
struct Error(StatusCode, &'static str);
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ProviderOfferPage {
    after: Option<String>,
    limit: Option<u16>,
}
async fn provider_offers(
    State(api): State<Api>,
    Path((owner, kind)): Path<(String, String)>,
    headers: HeaderMap,
    options: Result<Query<ProviderOfferPage>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let Query(q) = options.map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        Json(
            api.store
                .provider_offers(&actor, &owner, &kind, q.after, q.limit.unwrap_or(24))
                .await?,
        )
        .into_response(),
    ))
}
async fn set_provider_floor(
    State(api): State<Api>,
    Path((owner, kind, price)): Path<(String, String, String)>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
    body: Result<
        Json<orange_protocol::provider_rates::SetMinimumNetRates>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    if query.is_some() || headers.get_all("idempotency-key").iter().count() != 1 {
        return Err(ArtifactError::Invalid.into());
    }
    let key = headers
        .get("idempotency-key")
        .and_then(|v| v.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    let Json(req) = body.map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        Json(
            api.store
                .set_provider_floor(&actor, &owner, &kind, &price, key, req)
                .await?,
        )
        .into_response(),
    ))
}
#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum FundingDetail {
    FeeSplit,
    CostItems,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FundingQuery {
    include: Option<FundingDetail>,
}
async fn quote_funding(
    State(api): State<Api>,
    Path((owner, quote)): Path<(String, String)>,
    headers: HeaderMap,
    query: Result<Query<FundingQuery>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let Query(options) = query.map_err(|_| ArtifactError::Invalid)?;
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let (view, terms) = api
        .store
        .funding(
            &actor,
            &owner,
            &quote,
            matches!(options.include, Some(FundingDetail::CostItems)),
        )
        .await?;
    Ok(private(match options.include {
        Some(FundingDetail::FeeSplit) => Json(view).into_response(),
        Some(FundingDetail::CostItems) => Json(orange_protocol::pricing::ItemizedQuote {
            breakdown: view,
            terms: terms.ok_or(ArtifactError::Integrity)?,
        })
        .into_response(),
        None => Json(view.funding).into_response(),
    }))
}

async fn market_models(
    State(api): State<Api>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    if query.as_deref().is_some_and(|query| !query.is_empty()) {
        return Err(ArtifactError::Invalid.into());
    }
    Ok(private(
        Json(api.store.market_models(&actor).await?).into_response(),
    ))
}

async fn prices(State(api): State<Api>, headers: HeaderMap) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.prices(&actor).await?).into_response(),
    ))
}
async fn text_capacity(
    State(api): State<Api>,
    headers: HeaderMap,
    query: Result<
        Query<orange_protocol::pricing::TextCapacityQuery>,
        axum::extract::rejection::QueryRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let Query(query) = query.map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        Json(
            api.store
                .text_capacity(&actor, None, &query)
                .await?
                .capacity,
        )
        .into_response(),
    ))
}

async fn owner_text_prices(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    if query.is_some() {
        return Err(ArtifactError::Invalid.into());
    }
    Ok(private(
        Json(api.store.market_prices(&actor, Some(&owner)).await?).into_response(),
    ))
}

async fn owner_text_capacity(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    query: Result<
        Query<orange_protocol::pricing::TextCapacityQuery>,
        axum::extract::rejection::QueryRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let Query(query) = query.map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        Json(
            api.store
                .text_capacity(&actor, Some(&owner), &query)
                .await?,
        )
        .into_response(),
    ))
}

async fn owner_market_quote(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    body: Result<
        Json<orange_protocol::pricing::CreateOwnerMarketQuote>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(input) = body.map_err(|_| ArtifactError::Invalid)?;
    original_key(&headers, &input.request.request_id)?;
    let result = api.store.owner_market_quote(&actor, &owner, &input).await?;
    Ok(private((StatusCode::CREATED, Json(result)).into_response()))
}
async fn constrained_text_quote(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    body: Result<
        Json<orange_protocol::pricing::CreateConstrainedTextQuote>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    original_key(&headers, &request.request.request_id)?;
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let quote = api
        .store
        .constrained_text_quote(&actor, &owner, &request)
        .await?;
    Ok(private((StatusCode::CREATED, Json(quote)).into_response()))
}

async fn text_quote(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    body: Result<
        Json<orange_protocol::pricing::CreateTextQuote>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    original_key(&headers, &request.request_id)?;
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let quote = api
        .store
        .create_text_quote(&actor, &owner, &request)
        .await?;
    Ok(private((StatusCode::CREATED, Json(quote)).into_response()))
}
async fn job_result(
    State(api): State<Api>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let result = api.store.job_result(&actor, &owner, &job).await?;
    Ok(private(Json(result).into_response()))
}
impl From<ArtifactError> for Error {
    fn from(e: ArtifactError) -> Self {
        match e {
            ArtifactError::Forbidden => Self(StatusCode::FORBIDDEN, "FORBIDDEN"),
            ArtifactError::NotFound => Self(StatusCode::NOT_FOUND, "NOT_FOUND"),
            ArtifactError::Deleted => Self(StatusCode::GONE, "ARTIFACT_DELETED"),
            ArtifactError::Invalid | ArtifactError::Input => {
                Self(StatusCode::UNPROCESSABLE_ENTITY, "VALIDATION_ERROR")
            }
            ArtifactError::Integrity => {
                Self(StatusCode::UNPROCESSABLE_ENTITY, "INTEGRITY_MISMATCH")
            }
            ArtifactError::Conflict => Self(StatusCode::CONFLICT, "IDEMPOTENCY_CONFLICT"),
            ArtifactError::DirectUnavailable => Self(
                StatusCode::SERVICE_UNAVAILABLE,
                "DIRECT_STORAGE_UNAVAILABLE",
            ),
            ArtifactError::NotReady => Self(StatusCode::CONFLICT, "ARTIFACT_NOT_READY"),
            ArtifactError::RetentionExpired => Self(StatusCode::GONE, "ARTIFACT_RETENTION_EXPIRED"),
            ArtifactError::InUse => Self(StatusCode::CONFLICT, "ARTIFACT_IN_USE"),
            ArtifactError::Busy => Self(StatusCode::CONFLICT, "TRANSFER_BUSY"),
            ArtifactError::Capacity => Self(StatusCode::INSUFFICIENT_STORAGE, "STORAGE_CAPACITY"),
            ArtifactError::PlacementCeilingExceeded => {
                Self(StatusCode::CONFLICT, "PLACEMENT_CEILING_EXCEEDED")
            }
            ArtifactError::UploadIntentRate => {
                Self(StatusCode::TOO_MANY_REQUESTS, "UPLOAD_INTENT_RATE")
            }
            ArtifactError::UploadLimit => {
                Self(StatusCode::TOO_MANY_REQUESTS, "UPLOAD_ADMISSION_LIMIT")
            }
            ArtifactError::PeriodBudget => Self(StatusCode::CONFLICT, "PERIOD_BUDGET_EXCEEDED"),
            ArtifactError::OpenJobLimit => Self(StatusCode::TOO_MANY_REQUESTS, "OPEN_JOB_LIMIT"),
            ArtifactError::BudgetClosing => Self(StatusCode::CONFLICT, "BUDGET_CLOSING"),
            ArtifactError::Budget => Self(StatusCode::CONFLICT, "BUDGET_EXCEEDED"),
            ArtifactError::Database(ref e)
                if e.as_database_error().and_then(|v| v.code()).as_deref() == Some("OA105") =>
            {
                Self(StatusCode::CONFLICT, "PROVIDER_MINIMUM_RATE")
            }
            ArtifactError::Database(ref e)
                if e.as_database_error().and_then(|v| v.code()).as_deref() == Some("OA086") =>
            {
                Self(StatusCode::CONFLICT, "PRICING_UNAVAILABLE")
            }
            ArtifactError::Database(ref e)
                if e.as_database_error().and_then(|v| v.code()).as_deref() == Some("OA074") =>
            {
                Self(StatusCode::CONFLICT, "INFERENCE_ROUTE_UNAVAILABLE")
            }
            ArtifactError::Database(ref e)
                if e.as_database_error().and_then(|v| v.code()).as_deref() == Some("OA070") =>
            {
                Self(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "OWNER_AUTHORITY_UNAVAILABLE",
                )
            }
            ArtifactError::MarketAuthorityChanged => Self(
                StatusCode::PRECONDITION_FAILED,
                "OWNER_MARKET_AUTHORITY_CHANGED",
            ),
            ArtifactError::InferenceRouteUnavailable => {
                Self(StatusCode::CONFLICT, "INFERENCE_ROUTE_UNAVAILABLE")
            }
            ArtifactError::PricingUnavailable => {
                Self(StatusCode::SERVICE_UNAVAILABLE, "PRICING_UNAVAILABLE")
            }
            ArtifactError::Expired => Self(StatusCode::REQUEST_TIMEOUT, "TRANSFER_EXPIRED"),
            _ => Self(StatusCode::SERVICE_UNAVAILABLE, "SERVICE_UNAVAILABLE"),
        }
    }
}
impl From<AuthError> for Error {
    fn from(e: AuthError) -> Self {
        match e {
            AuthError::Unauthenticated => Self(StatusCode::UNAUTHORIZED, "UNAUTHENTICATED"),
            AuthError::Csrf => Self(StatusCode::FORBIDDEN, "CSRF_INVALID"),
            AuthError::Forbidden | AuthError::Context => Self(StatusCode::FORBIDDEN, "FORBIDDEN"),
            AuthError::Invalid => Self(StatusCode::UNPROCESSABLE_ENTITY, "VALIDATION_ERROR"),
            AuthError::Unavailable => Self(StatusCode::SERVICE_UNAVAILABLE, "SERVICE_UNAVAILABLE"),
        }
    }
}
fn private(mut r: Response) -> Response {
    for (k, v) in [
        ("cache-control", "no-store"),
        ("x-content-type-options", "nosniff"),
        ("cross-origin-resource-policy", "same-origin"),
        ("referrer-policy", "no-referrer"),
    ] {
        r.headers_mut()
            .insert(k, axum::http::HeaderValue::from_static(v));
    }
    r
}
impl IntoResponse for Error {
    fn into_response(self) -> Response {
        private(crate::diagnostics::typed_failure(
            self.0,
            orange_protocol::ApiError {
                code: self.1.into(),
                message: self.1.into(),
                request_id: id(),
                retry_class: if matches!(
                    self.1,
                    "OPEN_JOB_LIMIT" | "UPLOAD_ADMISSION_LIMIT" | "UPLOAD_INTENT_RATE"
                ) {
                    "backoff"
                } else if matches!(
                    self.1,
                    "QUOTE_AUTHORITY_CHANGED"
                        | "INFERENCE_ROUTE_UNAVAILABLE"
                        | "OWNER_MARKET_AUTHORITY_CHANGED"
                ) {
                    "requote"
                } else if self.0 == StatusCode::UNAUTHORIZED {
                    "after_reauth"
                } else if self.0.is_server_error()
                    || matches!(
                        self.0,
                        StatusCode::REQUEST_TIMEOUT | StatusCode::PRECONDITION_FAILED
                    )
                {
                    "query_original"
                } else {
                    "never"
                }
                .into(),
            },
        ))
    }
}
fn original_key(headers: &HeaderMap, upload: &str) -> Result<(), Error> {
    if headers.get("idempotency-key").and_then(|v| v.to_str().ok()) != Some(upload) {
        return Err(ArtifactError::Conflict.into());
    }
    Ok(())
}
async fn upload_capacity(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    if query.is_some_and(|q| !q.is_empty()) || !orange_protocol::valid_id(&owner) {
        return Err(ArtifactError::Invalid.into());
    }
    Ok(private(
        Json(api.store.upload_capacity(&actor, &owner).await?).into_response(),
    ))
}

async fn create(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    body: Result<Json<CreateUpload>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(req) = body.map_err(|_| ArtifactError::Invalid)?;
    original_key(&headers, &req.upload_id)?;
    Ok(private(
        Json(api.store.begin_upload(&actor, &owner, &req).await?).into_response(),
    ))
}
async fn status(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.status(&actor, &owner, &upload).await?).into_response(),
    ))
}
async fn retention(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    if query.as_deref().is_some_and(|q| !q.is_empty()) {
        return Err(ArtifactError::Invalid.into());
    }
    Ok(private(
        Json(api.store.retention(&actor, &owner, &upload).await?).into_response(),
    ))
}

async fn delete(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    original_key(&headers, &upload)?;
    Ok(private(
        Json(
            api.store
                .delete_with_reference_check(&actor, &owner, &upload, true)
                .await?,
        )
        .into_response(),
    ))
}
async fn upload(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    body: Body,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    original_key(&headers, &upload)?;
    let input = body.into_data_stream().map(|r| {
        r.map(opendal::Buffer::from)
            .map_err(|_| ArtifactError::Input)
    });
    let result = tokio::time::timeout(
        Duration::from_secs(300),
        api.store.put(actor, owner, upload, input),
    )
    .await
    .map_err(|_| ArtifactError::Expired)??;
    Ok(private(Json(result).into_response()))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Version {
    version_id: String,
}
async fn authorize_upload(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    body: Result<Json<Version>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let key = headers
        .get("idempotency-key")
        .and_then(|v| v.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    let Json(v) = body.map_err(|_| ArtifactError::Invalid)?;
    let _permit = api
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| ArtifactError::Busy)?;
    Ok(private(
        Json(
            api.store
                .direct_upload(&actor, &owner, &upload, &v.version_id, key)
                .await?,
        )
        .into_response(),
    ))
}
async fn latest_upload(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    if query.is_some_and(|q| !q.is_empty()) {
        return Err(ArtifactError::Invalid.into());
    }
    let _permit = api
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| ArtifactError::Busy)?;
    Ok(private(
        Json(api.store.latest_upload(&actor, &owner, &upload).await?).into_response(),
    ))
}

async fn observe_upload(
    State(api): State<Api>,
    Path((owner, upload, transfer)): Path<(String, String, String)>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    if query.is_some_and(|q| !q.is_empty()) {
        return Err(ArtifactError::Invalid.into());
    }
    let _permit = api
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| ArtifactError::Busy)?;
    Ok(private(
        Json(
            api.store
                .observe_upload(&actor, &owner, &upload, &transfer)
                .await?,
        )
        .into_response(),
    ))
}
async fn confirm_upload(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    body: Result<
        Json<super::versioned_store::ConfirmUpload>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(r) = body.map_err(|_| ArtifactError::Invalid)?;
    original_key(&headers, &r.transfer_id)?;
    Ok(private(
        Json(api.store.confirm_direct(actor, owner, upload, r).await?).into_response(),
    ))
}
async fn download_authorization(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    body: Result<Json<Version>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let request = headers
        .get("idempotency-key")
        .and_then(|v| v.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    let Json(body) = body.map_err(|_| ArtifactError::Invalid)?;
    let _permit = api
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| ArtifactError::Busy)?;
    let grant = api
        .store
        .authorize_download(&actor, &owner, &upload, &body.version_id, request)
        .await?;
    Ok(private(Json(grant).into_response()))
}

async fn image_inspection(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    query: Result<Query<Version>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let Query(query) = query.map_err(|_| ArtifactError::Invalid)?;
    let permit = api
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| ArtifactError::Busy)?;
    let result = api
        .store
        .inspect_image_output(&actor, &owner, &upload, &query.version_id, permit)
        .await?;
    Ok(private(Json(result).into_response()))
}

async fn download(
    State(api): State<Api>,
    Path((owner, upload)): Path<(String, String)>,
    headers: HeaderMap,
    query: Result<Query<Version>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let Query(query) = query.map_err(|_| ArtifactError::Invalid)?;
    download_as(api, actor, owner, upload, query.version_id).await
}
async fn download_as(
    api: Api,
    actor: ArtifactActor,
    owner: String,
    upload: String,
    version: String,
) -> Result<Response, Error> {
    let permit = api
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| ArtifactError::Busy)?;
    let (view, data, stamp) = tokio::time::timeout(
        Duration::from_secs(60),
        api.store.read(&actor, &owner, &upload, &version),
    )
    .await
    .map_err(|_| ArtifactError::Expired)??;
    let length = view.size_bytes.clone();
    let etag = format!("\"{}\"", view.sha256);
    let (send, receive) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(1);
    let store = api.store.clone();
    api.store
        .start_owned(async move {
            let _permit = permit;
            let bytes = data.to_bytes();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(60);
            for offset in (0..bytes.len()).step_by(64 * 1024) {
                let authority =
                    tokio::time::timeout_at(deadline, store.check_read(&actor, &view, &stamp))
                        .await;
                if !matches!(authority, Ok(Ok(()))) {
                    let _ = tokio::time::timeout_at(
                        deadline,
                        send.send(Err(std::io::Error::new(
                            std::io::ErrorKind::PermissionDenied,
                            "artifact authority changed",
                        ))),
                    )
                    .await;
                    return;
                }
                let end = (offset + 64 * 1024).min(bytes.len());
                if !matches!(
                    tokio::time::timeout_at(deadline, send.send(Ok(bytes.slice(offset..end))))
                        .await,
                    Ok(Ok(()))
                ) {
                    return;
                }
            }
        })
        .await?;
    let response = Response::builder()
        .status(StatusCode::OK)
        .header("content-type", "application/octet-stream")
        .header("content-disposition", "attachment")
        .header("content-length", length)
        .header("etag", etag)
        .body(Body::from_stream(
            tokio_stream::wrappers::ReceiverStream::new(receive),
        ))
        .map_err(|_| ArtifactError::Unavailable)?;
    Ok(private(response))
}

async fn submit_job(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    body: Result<Json<orange_protocol::SubmitJob>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    let key = headers
        .get("idempotency-key")
        .and_then(|v| v.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    let job = api
        .store
        .submit_job(&actor, &owner, key, &request)
        .await
        .map_err(|e| match e {
            crate::store::StoreError::PeriodBudget => {
                Error(StatusCode::CONFLICT, "PERIOD_BUDGET_EXCEEDED")
            }
            crate::store::StoreError::BudgetClosing => {
                Error(StatusCode::CONFLICT, "BUDGET_CLOSING")
            }
            crate::store::StoreError::OpenJobLimit => {
                Error(StatusCode::TOO_MANY_REQUESTS, "OPEN_JOB_LIMIT")
            }
            crate::store::StoreError::SpendingPaused => {
                Error(StatusCode::CONFLICT, "SPENDING_PAUSED")
            }
            crate::store::StoreError::PlacementChanged => {
                Error(StatusCode::CONFLICT, "QUOTED_PLACEMENT_CHANGED")
            }
            crate::store::StoreError::InvocationWithdrawn => {
                Error(StatusCode::CONFLICT, "INVOCATION_WITHDRAWN")
            }
            crate::store::StoreError::Forbidden => Error(StatusCode::FORBIDDEN, "FORBIDDEN"),
            crate::store::StoreError::QuoteModalityMismatch => {
                Error(StatusCode::CONFLICT, "QUOTE_MODALITY_MISMATCH")
            }
            crate::store::StoreError::NotFound => Error(StatusCode::NOT_FOUND, "NOT_FOUND"),
            crate::store::StoreError::Database(ref e)
                if e.as_database_error().and_then(|v| v.code()).as_deref() == Some("OA105") =>
            {
                Error(StatusCode::CONFLICT, "PROVIDER_MINIMUM_RATE")
            }
            crate::store::StoreError::InferenceRouteUnavailable => {
                Error(StatusCode::CONFLICT, "INFERENCE_ROUTE_UNAVAILABLE")
            }
            crate::store::StoreError::QuoteAuthorityChanged => {
                Error(StatusCode::CONFLICT, "QUOTE_AUTHORITY_CHANGED")
            }
            crate::store::StoreError::AuthorityUnavailable => Error(
                StatusCode::SERVICE_UNAVAILABLE,
                "OWNER_AUTHORITY_UNAVAILABLE",
            ),
            crate::store::StoreError::Database(_) | crate::store::StoreError::Migration(_) => {
                Error(StatusCode::SERVICE_UNAVAILABLE, "SERVICE_UNAVAILABLE")
            }
            _ => Error(StatusCode::CONFLICT, "JOB_SUBMISSION_REJECTED"),
        })?;
    let id = job.job_id.clone();
    Ok(crate::diagnostics::job_response(
        private(Json(job).into_response()),
        &id,
    ))
}
async fn bind_input(
    State(api): State<Api>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
    body: Result<
        Json<orange_protocol::artifacts::BindJobInput>,
        axum::extract::rejection::JsonRejection,
    >,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    original_key(&headers, &job)?;
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        Json(
            api.store
                .bind_job_input(&actor, &owner, &job, &request)
                .await?,
        )
        .into_response(),
    ))
}

fn owned_job_path<'a>(
    owner: &'a str,
    job: &'a str,
    query: Option<String>,
) -> Result<
    (
        orange_domain::identity::OwnerId<'a>,
        orange_domain::identity::JobId<'a>,
    ),
    ArtifactError,
> {
    if query.is_some_and(|q| !q.is_empty()) {
        return Err(ArtifactError::Invalid);
    }
    use orange_domain::identity::{JobId, OwnerId};
    let owner = OwnerId::try_from(owner).map_err(|_| ArtifactError::Invalid)?;
    let job = JobId::try_from(job).map_err(|_| ArtifactError::Invalid)?;
    Ok((owner, job))
}

async fn job_placement(
    State(api): State<Api>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let (owner, job) = owned_job_path(&owner, &job, query)?;
    Ok(private(
        Json(api.store.job_placement(&actor, owner, job).await?).into_response(),
    ))
}

async fn job_execution_capacity(
    State(api): State<Api>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let (owner, job) = owned_job_path(&owner, &job, query)?;
    Ok(private(
        Json(api.store.execution_capacity(&actor, owner, job).await?).into_response(),
    ))
}

async fn job_attempts(
    State(api): State<Api>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let (owner, job) = owned_job_path(&owner, &job, query)?;
    Ok(private(
        Json(api.store.job_attempts(&actor, owner, job).await?).into_response(),
    ))
}

async fn job_events(
    State(api): State<Api>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
    query: Result<Query<super::job_events::HistoryQuery>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let Query(query) = query.map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        Json(api.store.job_history(&actor, &owner, &job, &query).await?).into_response(),
    ))
}

async fn job_status(
    State(api): State<Api>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    use orange_domain::identity::{JobId, OwnerId};
    let owner = OwnerId::try_from(owner.as_str()).map_err(|_| ArtifactError::Invalid)?;
    let job = JobId::try_from(job.as_str()).map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        api.store
            .submitted_job(&actor, owner, job)
            .await?
            .into_response(),
    ))
}

/// Strict empty body: user-requested cancellation has no arbitrary state,
/// refund amount, target identity or bypass flag supplied by the browser.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CancelJob {}
async fn cancel_job(
    State(api): State<Api>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
    body: Result<Json<CancelJob>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(_) = body.map_err(|_| ArtifactError::Invalid)?;
    let key = headers
        .get("idempotency-key")
        .and_then(|v| v.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    let view = crate::store::Store::from_pool(api.store.inner.pool.clone())
        .cancel_as(
            Some(&actor),
            &owner,
            &job,
            key,
            crate::job_revision::Expected::from_headers(&headers)
                .map_err(|_| ArtifactError::Invalid)?,
        )
        .await
        .map_err(|e| match e {
            crate::store::StoreError::StaleJobVersion => {
                Error(StatusCode::PRECONDITION_FAILED, "STALE_JOB_VERSION")
            }
            crate::store::StoreError::Forbidden => Error(StatusCode::FORBIDDEN, "FORBIDDEN"),
            crate::store::StoreError::NotFound => Error(StatusCode::NOT_FOUND, "NOT_FOUND"),
            crate::store::StoreError::Invalid => {
                Error(StatusCode::UNPROCESSABLE_ENTITY, "VALIDATION_ERROR")
            }
            crate::store::StoreError::Conflict => {
                Error(StatusCode::CONFLICT, "IDEMPOTENCY_CONFLICT")
            }
            crate::store::StoreError::AuthorityUnavailable => Error(
                StatusCode::SERVICE_UNAVAILABLE,
                "OWNER_AUTHORITY_UNAVAILABLE",
            ),
            crate::store::StoreError::Database(_) | crate::store::StoreError::Migration(_) => {
                Error(StatusCode::SERVICE_UNAVAILABLE, "SERVICE_UNAVAILABLE")
            }
            _ => Error(StatusCode::CONFLICT, "CANCELLATION_REJECTED"),
        })?;
    Ok(private(Json(view).into_response()))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct JobListQuery {
    after: Option<String>,
    limit: Option<u16>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct NoQuery {}
async fn job_lookup(
    State(api): State<Api>,
    Path((owner, invocation)): Path<(String, String)>,
    headers: HeaderMap,
    query: Result<Query<NoQuery>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let Query(_) = query.map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        Json(
            api.store
                .job_by_invocation(&actor, &owner, &invocation)
                .await?,
        )
        .into_response(),
    ))
}
async fn job_list(
    State(api): State<Api>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    query: Result<Query<JobListQuery>, axum::extract::rejection::QueryRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    let Query(query) = query.map_err(|_| ArtifactError::Invalid)?;
    let result = api
        .store
        .jobs_for_user(
            &actor,
            &owner,
            query.after.as_deref().unwrap_or(""),
            query.limit.unwrap_or(50),
        )
        .await?;
    Ok(private(Json(result).into_response()))
}

async fn withdraw_invocation(
    State(api): State<Api>,
    Path((owner, invocation)): Path<(String, String)>,
    headers: HeaderMap,
    body: Result<Json<orange_protocol::SubmitJob>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(request) = body.map_err(|_| ArtifactError::Invalid)?;
    if request.invocation_id != invocation {
        return Err(ArtifactError::Invalid.into());
    }
    let key = headers
        .get("idempotency-key")
        .and_then(|v| v.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    let receipt = crate::store::Store::from_pool(api.store.inner.pool.clone())
        .withdraw_invocation(&actor, &owner, key, &request)
        .await
        .map_err(|e| match e {
            crate::store::StoreError::Forbidden => Error(StatusCode::FORBIDDEN, "FORBIDDEN"),
            crate::store::StoreError::NotFound => Error(StatusCode::NOT_FOUND, "NOT_FOUND"),
            crate::store::StoreError::Invalid => {
                Error(StatusCode::UNPROCESSABLE_ENTITY, "VALIDATION_ERROR")
            }
            crate::store::StoreError::AuthorityUnavailable => Error(
                StatusCode::SERVICE_UNAVAILABLE,
                "OWNER_AUTHORITY_UNAVAILABLE",
            ),
            crate::store::StoreError::Database(_) | crate::store::StoreError::Migration(_) => {
                Error(StatusCode::SERVICE_UNAVAILABLE, "SERVICE_UNAVAILABLE")
            }
            _ => Error(StatusCode::CONFLICT, "WITHDRAWAL_REJECTED"),
        })?;
    Ok(private(Json(receipt).into_response()))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EmptyCloudRequest {}
fn cloud_key(h: &HeaderMap) -> Result<&str, Error> {
    h.get("idempotency-key")
        .and_then(|v| v.to_str().ok())
        .filter(|v| valid_id(v))
        .ok_or_else(|| ArtifactError::Invalid.into())
}
async fn cloud_status(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(run): Path<String>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.cloud_status(&actor, &run).await?).into_response(),
    ))
}
async fn cloud_quote(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(run): Path<String>,
    body: Result<Json<EmptyCloudRequest>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let _ = body.map_err(|_| ArtifactError::Invalid)?;
    let actor = api.identity.artifact_actor(&headers, true).await?;
    Ok(private(
        Json(
            api.store
                .cloud_quote(&actor, &run, cloud_key(&headers)?)
                .await?,
        )
        .into_response(),
    ))
}
async fn cloud_submit(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(run): Path<String>,
    body: Result<Json<cloud_turn::Confirmation>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, true).await?;
    let Json(order) = body.map_err(|_| ArtifactError::Invalid)?;
    Ok(private(
        Json(
            api.store
                .confirm_cloud_model(&actor, &run, cloud_key(&headers)?, order)
                .await?,
        )
        .into_response(),
    ))
}
async fn cloud_result(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(run): Path<String>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.cloud_result(&actor, &run).await?).into_response(),
    ))
}

async fn cloud_continuation(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(run): Path<String>,
    body: Result<Json<EmptyCloudRequest>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let _ = body.map_err(|_| ArtifactError::Invalid)?;
    let actor = api.identity.artifact_actor(&headers, true).await?;
    Ok(private(
        Json(
            api.store
                .prepare_continuation(&actor, &run, cloud_key(&headers)?)
                .await?,
        )
        .into_response(),
    ))
}

async fn cloud_usage(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(run): Path<String>,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Response, Error> {
    if query.is_some() {
        return Err(ArtifactError::Invalid.into());
    }
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.cloud_usage(&actor, &run).await?).into_response(),
    ))
}

async fn cloud_history(
    State(api): State<Api>,
    headers: HeaderMap,
    Path(run): Path<String>,
) -> Result<Response, Error> {
    let actor = api.identity.artifact_actor(&headers, false).await?;
    Ok(private(
        Json(api.store.cloud_history(&actor, &run).await?).into_response(),
    ))
}
