use super::*;
use orange_domain::{Budget, Credits, TextQuote};
use orange_model_runtime::market_text;
use orange_model_runtime::meter_service::{MeasuredOutput, MeterError, TrustedMeter};
use orange_protocol::pricing::{ConstrainedTextQuote, CreateConstrainedTextQuote, TextPlacement};
fn meter_error(error: MeterError) -> ArtifactError {
    match error {
        MeterError::Invalid | MeterError::Limit => ArtifactError::Invalid,
        MeterError::Busy => ArtifactError::Busy,
        MeterError::Unavailable => ArtifactError::PricingUnavailable,
    }
}

// Return catalogue metadata only for the exact licensed model behind the
// running, server-owned counter. A listing still needs an independent
// execution profile, authenticated heartbeat, price and provider approval.
fn licensed_model(
    version: &str,
    sha: &str,
    context: u32,
) -> Result<Option<ReviewedTextModel>, ArtifactError> {
    #[derive(serde::Deserialize)]
    struct Pin {
        model: Weight,
    }
    #[derive(serde::Deserialize)]
    struct Weight {
        repository: String,
        revision: String,
        license: String,
        sha256: String,
    }
    let weight = if version == market_text::VERSION {
        if !market_text::matches(version, sha, context) {
            return Ok(None);
        }
        // Pinned Ollama manifest. The layer and license references are
        // recorded in server/docs/personal-text-order.md.
        Weight {
            repository: "registry.ollama.ai/library/qwen3.5:9b".into(),
            revision: "85879493124988ce76ff36a6ac583504cc8d893727db6a0c4f9992a079e6ca49".into(),
            license: "Apache-2.0".into(),
            sha256: market_text::SHA256.into(),
        }
    } else {
        let pin: Pin = serde_json::from_str(include_str!(
            "../../../../server/config/local-model.lock.json"
        ))
        .map_err(|_| ArtifactError::Integrity)?;
        pin.model
    };
    Ok((sha == weight.sha256).then_some(ReviewedTextModel {
        modality: CatalogueModality::Text,
        model_version: version.to_owned(),
        model_sha256: weight.sha256,
        repository: weight.repository,
        revision: weight.revision,
        license: weight.license,
        context_tokens: context,
        max_request_bytes: MAX_QUOTE_REQUEST_BYTES as u32,
        offers: Vec::new(),
    }))
}

#[cfg(test)]
#[test]
fn market_profile_licenses_exact_bytes_but_creates_no_offer() {
    use market_text::{CONTEXT, SHA256, VERSION};
    let item = licensed_model(VERSION, SHA256, CONTEXT).unwrap().unwrap();
    assert!(item.offers.is_empty());
    assert_eq!(item.license, "Apache-2.0");
    assert!(
        licensed_model("orange-private-qwen35-9b", SHA256, CONTEXT)
            .unwrap()
            .is_none()
    );
    assert!(licensed_model(VERSION, SHA256, 8192).unwrap().is_none());
    assert!(
        licensed_model(VERSION, &"a".repeat(64), CONTEXT)
            .unwrap()
            .is_none()
    );
}
use orange_protocol::{
    Money,
    pricing::{
        CatalogueModality, CreateTextQuote, MAX_QUOTE_REQUEST_BYTES, MarketModelList,
        ReviewedTextModel, TextPriceView, TextQuoteView,
    },
};
fn money(n: i64) -> Result<Money, ArtifactError> {
    Ok(Money(
        Credits::new(n).map_err(|_| ArtifactError::Integrity)?,
    ))
}
fn quote_view(row: &sqlx::postgres::PgRow) -> Result<TextQuoteView, ArtifactError> {
    Ok(TextQuoteView {
        quote_id: row.try_get("quote_id")?,
        root_budget_id: row.try_get("root_budget_id")?,
        invocation_id: row.try_get("invocation_id")?,
        request_projection_digest: row.try_get("projection_digest")?,
        price_version: row.try_get("price_version")?,
        meter_profile_digest: row.try_get("meter_profile_digest")?,
        input_units: row.try_get::<i64, _>("input_units")?.to_string(),
        output_limit: row.try_get::<i64, _>("output_limit")?.to_string(),
        max_amount: money(row.try_get("max_amount")?)?,
        expires_at_unix: row.try_get::<i64, _>("expires")?.to_string(),
    })
}
// Candidate selection and locked price revalidation share exactly the same
// authority conditions. Apply the bounded catalog LIMIT only after eligibility,
// so historical/offline prices cannot hide currently usable nodes.
macro_rules! eligible_price_sql {
    ($select:literal, $suffix:literal) => {
        concat!($select, "FROM text_prices p JOIN trusted_meter_profiles m ON m.profile_digest=p.meter_profile_digest JOIN reviewed_execution_profiles r USING(execution_profile_id) JOIN nodes n USING(node_id) JOIN owners o ON o.owner_id=n.owner_id JOIN wallets w ON w.owner_id=n.owner_id JOIN worker_sessions s USING(node_id) JOIN worker_credentials c ON c.certificate_sha256=s.certificate_sha256 JOIN users u ON u.user_id=c.enrollment_user_id WHERE p.enabled AND provider_rate_allows(p.node_id,p.execution_profile_id,'text',p.input_price,p.output_price,p.fee_bps) AND p.admission='development_only' AND m.enabled AND m.profile_digest=$1 AND m.descriptor=$2 AND r.enabled AND registry_profile_current(r.execution_profile_id) AND ((r.execution_profile_digest=$3 AND NOT EXISTS(SELECT FROM personal_gpu_boards gb WHERE gb.node_id=p.node_id)) OR personal_gpu_live(p.node_id,p.execution_profile_id,p.meter_profile_digest)) AND r.model_sha256=$4 AND r.model_version_id=$5 AND n.environment='dev' AND n.state='online' AND o.state='active' AND s.expires_at>clock_timestamp() AND s.output_version=1 AND c.active AND c.not_before<=clock_timestamp() AND c.expires_at>clock_timestamp() AND u.active AND (u.personal_owner_id=n.owner_id OR EXISTS(SELECT 1 FROM memberships ms WHERE ms.organization_id=n.owner_id AND ms.user_id=u.user_id AND ms.active AND ms.role IN('owner','admin')))", $suffix)
    };
}

#[path = "personal_directory.rs"]
mod personal_directory;
pub(crate) use personal_directory::RegionalSearch;

async fn price_in(
    tx: &mut Tx<'_>,
    version: &str,
    meter: &TrustedMeter,
    placement: Option<&TextPlacement>,
) -> Result<sqlx::postgres::PgRow, ArtifactError> {
    if !meter.available() {
        return Err(ArtifactError::PricingUnavailable);
    }
    if placement.is_some() {
        sqlx::query("SELECT lock_worker_issuer_policy()")
            .execute(&mut **tx)
            .await?;
    }
    let d = meter.descriptor();
    let node: String = sqlx::query_scalar("SELECT node_id FROM text_prices WHERE price_version=$1")
        .bind(version)
        .fetch_optional(&mut **tx)
        .await?
        .ok_or(ArtifactError::PricingUnavailable)?;
    sqlx::query("SELECT node_id FROM nodes WHERE node_id=$1 FOR SHARE")
        .bind(&node)
        .fetch_one(&mut **tx)
        .await?;

    let row = sqlx::query(eligible_price_sql!(
        "SELECT p.*,r.model_version_id,r.model_sha256,r.execution_profile_digest,n.region_id,n.owner_id AS provider_owner_id ",
        " AND p.price_version=$6 FOR SHARE OF p,m,r,n,o,s,c,u"
    ))
        .bind(&d.profile_digest)
        .bind(serde_json::to_value(d).map_err(|_| ArtifactError::Invalid)?)
        .bind(&d.execution_digest)
        .bind(&d.model_sha256)
        .bind(&d.model_version)
        .bind(version)
        .fetch_optional(&mut **tx)
        .await?
        .ok_or(ArtifactError::PricingUnavailable)?;
    check_placement(tx, &row, placement).await?;
    Ok(row)
}
fn price_view(row: &sqlx::postgres::PgRow) -> Result<TextPriceView, ArtifactError> {
    Ok(TextPriceView {
        price_version: row.try_get("price_version")?,
        model_version: row.try_get("model_version_id")?,
        node_id: row.try_get("node_id")?,
        meter_profile_digest: row.try_get("meter_profile_digest")?,
        input_price: money(row.try_get("input_price")?)?,
        output_price: money(row.try_get("output_price")?)?,
        output_limit: row.try_get::<i64, _>("output_limit")?.to_string(),
        fee_bps: u16::try_from(row.try_get::<i32, _>("fee_bps")?)
            .map_err(|_| ArtifactError::Integrity)?,
    })
}

async fn owner_price_in(
    tx: &mut Tx<'_>,
    owner: &str,
    version: &str,
    meter: &TrustedMeter,
    placement: Option<&TextPlacement>,
    personal_order: bool,
) -> Result<sqlx::postgres::PgRow, ArtifactError> {
    let row = price_in(tx, version, meter, placement).await?;
    let allowed: bool = sqlx::query_scalar(
        "SELECT public.orange_inference_candidate($1,$2) AND (personal_trial_candidate($1,$2) OR ($3 AND (personal_public_candidate($1,$2) OR personal_free_candidate($1,$2,$4))))",
    )
    .bind(owner)
    .bind(row.try_get::<&str, _>("node_id")?)
    .bind(personal_order)
    .bind(version)
    .fetch_one(&mut **tx)
    .await?;
    if !allowed {
        return Err(ArtifactError::InferenceRouteUnavailable);
    }
    Ok(row)
}
async fn confirm_placement(
    tx: &mut Tx<'_>,
    quote: &str,
    terms: Option<&TextPlacement>,
) -> Result<(), ArtifactError> {
    if let Some(terms) = terms {
        let matches:bool=sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM quote_execution_plans
            WHERE quote_id=$1 AND placement_region=$2 AND placement_model=$3 AND placement_ceiling=$4)")
            .bind(quote).bind(&terms.region_id).bind(&terms.model_version).bind(terms.max_amount.0.units()).fetch_one(&mut **tx).await?;
        if !matches {
            return Err(ArtifactError::Integrity);
        }
    }
    Ok(())
}
async fn check_placement(
    tx: &mut Tx<'_>,
    price: &sqlx::postgres::PgRow,
    terms: Option<&TextPlacement>,
) -> Result<(), ArtifactError> {
    let Some(terms) = terms else { return Ok(()) };
    if price.try_get::<&str, _>("region_id")? != terms.region_id
        || price.try_get::<&str, _>("model_version_id")? != terms.model_version
    {
        return Err(ArtifactError::PricingUnavailable);
    }
    let trusted:bool=sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM worker_sessions s JOIN worker_credentials c ON
        c.node_id=s.node_id AND c.certificate_sha256=s.certificate_sha256 WHERE s.node_id=$1 AND s.expires_at>clock_timestamp()
        AND c.active AND c.not_before<=clock_timestamp() AND c.expires_at>clock_timestamp()
        AND worker_control_path_allowed(s.node_id,s.session_id,s.certificate_sha256)
        AND (EXISTS(SELECT 1 FROM reviewed_cpu_profiles cpu WHERE cpu.execution_profile_id=$2) OR EXISTS(SELECT FROM reviewed_gpu_profiles g WHERE g.node_id=$1 AND g.execution_profile_id=$2 AND s.capabilities_digest=g.capabilities_digest)))")
        .bind(price.try_get::<&str,_>("node_id")?).bind(price.try_get::<&str,_>("execution_profile_id")?).fetch_one(&mut **tx).await?;
    if !trusted {
        return Err(ArtifactError::PricingUnavailable);
    }
    Ok(())
}
async fn observed_authority(
    tx: &mut Tx<'_>,
    owner: &str,
    expected: Option<&orange_protocol::owner_authority::AuthorityBinding>,
) -> Result<(), ArtifactError> {
    let Some(expected) = expected else {
        return Ok(());
    };
    sqlx::query("SELECT public.orange_require_market_observation($1,$2)")
        .bind(owner)
        .bind(sqlx::types::Json(expected))
        .execute(&mut **tx)
        .await
        .map_err(
            |err| match err.as_database_error().and_then(|db| db.code()).as_deref() {
                Some("OA077") => ArtifactError::MarketAuthorityChanged,
                _ => ArtifactError::Database(err),
            },
        )?;
    Ok(())
}

async fn prior_quote(
    tx: &mut Tx<'_>,
    owner: &str,
    request: &CreateTextQuote,
    actor: &ArtifactActor,
    digest: &str,
    origin: Option<&str>,
    placement: Option<&TextPlacement>,
) -> Result<Option<TextQuoteView>, ArtifactError> {
    let Some(row) = sqlx::query(
        "SELECT q.*,m.*,floor(extract(epoch FROM q.expires_at))::bigint AS expires FROM quotes q
        JOIN quote_metering m USING(quote_id) WHERE m.owner_id=$1 AND m.request_id=$2",
    )
    .bind(owner)
    .bind(&request.request_id)
    .fetch_optional(&mut **tx)
    .await?
    else {
        return Ok(None);
    };
    if row.try_get::<&str, _>("requester_id")? != actor.user
        || row.try_get::<&str, _>("request_digest")? != digest
    {
        return Err(ArtifactError::Conflict);
    }
    let view = quote_view(&row)?;
    crate::cloud_model::check_quote_origin(tx, &view.quote_id, origin).await?;
    confirm_placement(tx, &view.quote_id, placement).await?;
    Ok(Some(view))
}
fn aborted_market_read(error: &ArtifactError) -> bool {
    matches!(error,ArtifactError::Database(e) if crate::store::aborted_transaction(e))
}
// Market metadata may be inspected by every active organization member, including billing.
// This access does not grant any right to read an input or spend an organization's budget.
async fn market_binding(
    tx: &mut Tx<'_>,
    actor: &ArtifactActor,
    requested: Option<&str>,
) -> Result<orange_protocol::owner_authority::AuthorityBinding, ArtifactError> {
    let personal = authority::authenticated_personal(tx, actor).await?;
    let owner = requested.unwrap_or(&personal);
    if !valid_id(owner) {
        return Err(ArtifactError::Invalid);
    }
    if owner != personal {
        fn hidden(error: crate::team::TeamError) -> ArtifactError {
            match error {
                crate::team::TeamError::Database(e) => ArtifactError::Database(e),
                _ => ArtifactError::Forbidden,
            }
        }
        crate::team::organization_row(tx, owner, false)
            .await
            .map_err(hidden)?;
        crate::team::membership(tx, owner, &actor.user)
            .await
            .map_err(hidden)?;
    }
    let binding:Option<sqlx::types::Json<orange_protocol::owner_authority::AuthorityBinding>>=sqlx::query_scalar(
        "SELECT jsonb_build_object('owner_id',owner_id,'state',state,'home_domain',home_domain,
          'authority_epoch',authority_epoch::text,'policy_version',policy_version::text) FROM public.owner_route_bindings WHERE owner_id=$1")
        .bind(owner).fetch_optional(&mut **tx).await?;
    binding
        .map(|value| value.0)
        .ok_or(ArtifactError::Unavailable)
}
impl ArtifactStore {
    pub async fn prices(&self, actor: &ArtifactActor) -> Result<Vec<TextPriceView>, ArtifactError> {
        Ok(self.market_prices(actor, None).await?.prices)
    }
    pub(super) async fn market_prices(
        &self,
        actor: &ArtifactActor,
        requested: Option<&str>,
    ) -> Result<orange_protocol::pricing::OwnerTextPrices, ArtifactError> {
        crate::store::retry_aborted_transaction(
            || self.market_prices_once(actor, requested),
            aborted_market_read,
        )
        .await
    }
    async fn market_prices_once(
        &self,
        actor: &ArtifactActor,
        requested: Option<&str>,
    ) -> Result<orange_protocol::pricing::OwnerTextPrices, ArtifactError> {
        let mut tx = self.inner.pool.begin().await?;
        sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            .execute(&mut *tx)
            .await?;
        let binding = market_binding(&mut tx, actor, requested).await?;
        let meter = self
            .inner
            .meter
            .as_ref()
            .ok_or(ArtifactError::PricingUnavailable)?;
        let d = meter.descriptor();
        let versions: Vec<String> = sqlx::query_scalar(eligible_price_sql!(
            "SELECT p.price_version ",
            " AND public.orange_inference_candidate($6,n.node_id) AND (personal_trial_candidate($6,n.node_id) OR ($7 AND (personal_public_candidate($6,n.node_id) OR personal_free_candidate($6,n.node_id,p.price_version)))) ORDER BY p.price_version LIMIT 100"
        ))
        .bind(&d.profile_digest)
        .bind(serde_json::to_value(d).map_err(|_| ArtifactError::Invalid)?)
        .bind(&d.execution_digest)
        .bind(&d.model_sha256)
        .bind(&d.model_version)
        .bind(&binding.owner_id)
        .bind(actor.order.is_some())
        .fetch_all(&mut *tx)
        .await?;
        let mut result = vec![];
        for version in versions {
            match owner_price_in(
                &mut tx,
                &binding.owner_id,
                &version,
                meter,
                None,
                actor.order.is_some(),
            )
            .await
            {
                Ok(row) => result.push(price_view(&row)?),
                Err(
                    ArtifactError::NotReady
                    | ArtifactError::PricingUnavailable
                    | ArtifactError::InferenceRouteUnavailable,
                ) => {}
                Err(e) => return Err(e),
            }
        }
        authority::finish(tx, actor).await?;
        Ok(orange_protocol::pricing::OwnerTextPrices {
            authority: binding,
            prices: result,
        })
    }
    pub(super) async fn text_capacity(
        &self,
        actor: &ArtifactActor,
        requested: Option<&str>,
        query: &orange_protocol::pricing::TextCapacityQuery,
    ) -> Result<orange_protocol::pricing::OwnerTextCapacity, ArtifactError> {
        crate::store::retry_aborted_transaction(
            || self.text_capacity_once(actor, requested, query),
            aborted_market_read,
        )
        .await
    }
    async fn text_capacity_once(
        &self,
        actor: &ArtifactActor,
        requested: Option<&str>,
        query: &orange_protocol::pricing::TextCapacityQuery,
    ) -> Result<orange_protocol::pricing::OwnerTextCapacity, ArtifactError> {
        use orange_protocol::pricing::{TextCapacityOffer, TextCapacityView};
        let terms = TextPlacement {
            region_id: query.region_id.clone(),
            model_version: query.model_version.clone(),
            max_amount: query.max_amount,
        };
        if !terms.valid()
            || !(1..=32768).contains(&query.estimated_input_units)
            || !(1..=4096).contains(&query.output_limit)
        {
            return Err(ArtifactError::Invalid);
        }
        let mut tx = self.inner.pool.begin().await?;
        sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            .execute(&mut *tx)
            .await?;
        let binding = market_binding(&mut tx, actor, requested).await?;
        let owner = &binding.owner_id;
        let meter = self
            .inner
            .meter
            .as_ref()
            .ok_or(ArtifactError::PricingUnavailable)?;
        if !meter.available() {
            return Err(ArtifactError::PricingUnavailable);
        }
        let d = meter.descriptor();
        let mut candidates = Vec::new();
        if d.model_version == query.model_version
            && query.estimated_input_units + query.output_limit <= d.context_tokens
        {
            let rows=sqlx::query(concat!("WITH eligible AS (",eligible_price_sql!(
                "SELECT p.price_version,p.node_id,p.input_price,p.output_price,p.output_limit,p.fee_bps,m.profile_digest AS meter_profile_digest,r.model_version_id,n.region_id,
                 div($7::bigint*p.input_price::numeric+999,1000)+div($8::bigint*p.output_price::numeric+999,1000) AS estimate ",
                " AND n.region_id=$6 AND public.orange_inference_candidate($10,n.node_id) AND personal_trial_candidate($10,n.node_id) AND c.node_id=n.node_id AND p.output_limit>=$8 AND worker_control_path_allowed(s.node_id,s.session_id,c.certificate_sha256)
                 AND EXISTS(SELECT 1 FROM reviewed_cpu_profiles cpu WHERE cpu.execution_profile_id=p.execution_profile_id AND cpu.context_tokens>=$7+$8)
                 AND NOT EXISTS(SELECT 1 FROM worker_execution_attempts attempt WHERE attempt.node_id=n.node_id AND attempt.state IN ('offered','started','unknown'))
                 AND NOT EXISTS(SELECT 1 FROM quote_execution_plans qp JOIN jobs j USING(quote_id) WHERE qp.target_node_id=n.node_id
                        AND j.execution_state='queued' AND j.settlement_state='pending' AND qp.job_deadline>statement_timestamp())"
            ),") SELECT e.*,e.estimate::text AS estimated_units FROM eligible e LEFT JOIN LATERAL (
               SELECT avg(CASE WHEN h.state='closed' AND j.execution_state='succeeded' THEN 1 ELSE 0 END) AS success_rate
               FROM (SELECT a.state,a.job_id FROM worker_execution_attempts a WHERE a.node_id=e.node_id AND a.state IN('closed','rejected')
                     ORDER BY a.created_at DESC,a.attempt_id DESC LIMIT 32) h JOIN jobs j USING(job_id)
             ) hist ON true WHERE e.estimate<=$9::bigint ORDER BY e.estimate,hist.success_rate DESC NULLS LAST,e.node_id,e.price_version LIMIT 32"))
                .bind(&d.profile_digest).bind(serde_json::to_value(d).map_err(|_|ArtifactError::Invalid)?)
                .bind(&d.execution_digest).bind(&d.model_sha256).bind(&d.model_version).bind(&query.region_id)
                .bind(i64::from(query.estimated_input_units)).bind(i64::from(query.output_limit)).bind(query.max_amount.0.units()).bind(owner)
                .fetch_all(&mut *tx).await?;
            for row in rows {
                let price = price_view(&row)?;
                let maximum = TextQuote {
                    input_units: u64::from(query.estimated_input_units),
                    output_limit: u64::from(query.output_limit),
                    input_price: price.input_price.0,
                    output_price: price.output_price.0,
                }
                .maximum()
                .map_err(|_| ArtifactError::Integrity)?;
                if maximum.units() > query.max_amount.0.units()
                    || maximum.units().to_string() != row.try_get::<String, _>("estimated_units")?
                {
                    return Err(ArtifactError::Integrity);
                }
                candidates.push(TextCapacityOffer {
                    price,
                    region_id: row.try_get("region_id")?,
                    estimated_max_amount: Money(maximum),
                });
            }
        }
        authority::finish(tx, actor).await?;
        Ok(orange_protocol::pricing::OwnerTextCapacity {
            authority: binding,
            capacity: TextCapacityView { candidates },
        })
    }
    // In a pilot the model picker only needs the verified model description.
    // Returning all node prices here could expose a private offer, and would
    // make a global catalogue limit suppress valid prices in other regions.
    pub(super) async fn market_models(
        &self,
        actor: &ArtifactActor,
    ) -> Result<MarketModelList, ArtifactError> {
        if actor.order.is_some() {
            let mut tx = self.inner.pool.begin().await?;
            authority::authenticated_personal(&mut tx, actor).await?;
            let pilot: bool = sqlx::query_scalar("SELECT EXISTS(SELECT FROM personal_trial)")
                .fetch_one(&mut *tx)
                .await?;
            authority::finish(tx, actor).await?;
            if pilot {
                return Ok(MarketModelList {
                    data: self.reviewed_text_model()?.into_iter().collect(),
                });
            }
        }
        let offers = self.prices(actor).await?;
        let mut data = vec![];
        if !offers.is_empty()
            && let Some(mut model) = self.reviewed_text_model()?
        {
            model.offers = offers;
            data.push(model);
        }
        Ok(MarketModelList { data })
    }

    /// Expose a license only when the running meter and the pinned licensed bytes agree.
    fn reviewed_text_model(&self) -> Result<Option<ReviewedTextModel>, ArtifactError> {
        let meter = self
            .inner
            .meter
            .as_ref()
            .ok_or(ArtifactError::PricingUnavailable)?;
        if !meter.available() {
            return Err(ArtifactError::PricingUnavailable);
        }
        let descriptor = meter.descriptor();
        licensed_model(
            &descriptor.model_version,
            &descriptor.model_sha256,
            descriptor.context_tokens,
        )
    }
    pub async fn create_text_quote(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        r: &CreateTextQuote,
    ) -> Result<TextQuoteView, ArtifactError> {
        self.quote_with_origin(actor, owner, r, None, None, None)
            .await
    }
    pub(super) async fn constrained_text_quote(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        r: &CreateConstrainedTextQuote,
    ) -> Result<ConstrainedTextQuote, ArtifactError> {
        if !r.placement.valid() {
            return Err(ArtifactError::Invalid);
        }
        let quote = self
            .quote_with_origin(actor, owner, &r.request, None, Some(&r.placement), None)
            .await?;
        Ok(ConstrainedTextQuote {
            quote,
            placement: r.placement.clone(),
        })
    }
    pub(super) async fn owner_market_quote(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        input: &orange_protocol::pricing::CreateOwnerMarketQuote,
    ) -> Result<orange_protocol::pricing::OwnerMarketQuote, ArtifactError> {
        if input.observed_authority.owner_id != owner || !input.placement.valid() {
            return Err(ArtifactError::Invalid);
        }
        let quote = self
            .quote_with_origin(
                actor,
                owner,
                &input.request,
                None,
                Some(&input.placement),
                Some(&input.observed_authority),
            )
            .await?;
        Ok(orange_protocol::pricing::OwnerMarketQuote {
            authority: input.observed_authority.clone(),
            quote,
            placement: input.placement.clone(),
        })
    }
    pub(super) async fn job_placement(
        &self,
        actor: &ArtifactActor,
        owner: orange_domain::identity::OwnerId<'_>,
        job: orange_domain::identity::JobId<'_>,
    ) -> Result<orange_protocol::pricing::JobPlacementReceipt, ArtifactError> {
        use orange_protocol::pricing::JobPlacementReceipt;
        let mut tx = self.inner.pool.begin().await?;
        let job_row = inputs::lock_submitted_job(&mut tx, actor, owner, job).await?;
        let quote_id: String = job_row.try_get("quote_id")?;
        let terms = sqlx::query("SELECT q.price_version,q.max_amount,p.placement_model,p.placement_region,p.placement_ceiling
            FROM quotes q LEFT JOIN quote_execution_plans p USING(quote_id) WHERE q.quote_id=$1 AND q.owner_id=$2")
            .bind(&quote_id).bind(owner.as_str()).fetch_optional(&mut *tx).await?.ok_or(ArtifactError::Integrity)?;
        let job_id = job.as_str().to_owned();
        let result = match (
            terms.try_get::<Option<String>, _>("placement_model")?,
            terms.try_get::<Option<String>, _>("placement_region")?,
            terms.try_get::<Option<i64>, _>("placement_ceiling")?,
        ) {
            (None, None, None) => JobPlacementReceipt::Unspecified { job_id },
            (Some(model_version), Some(region_id), Some(ceiling)) => {
                let maximum: i64 = terms.try_get("max_amount")?;
                let placement = TextPlacement {
                    model_version,
                    region_id,
                    max_amount: money(ceiling)?,
                };
                if !placement.valid()
                    || maximum > ceiling
                    || maximum != job_row.try_get::<i64, _>("reserved")?
                {
                    return Err(ArtifactError::Integrity);
                }
                JobPlacementReceipt::Bound {
                    job_id,
                    quote_id,
                    price_version: terms.try_get("price_version")?,
                    placement,
                    quoted_max_amount: money(maximum)?,
                }
            }
            _ => return Err(ArtifactError::Integrity),
        };
        authority::finish(tx, actor).await?;
        Ok(result)
    }
    pub(crate) async fn cloud_quote(
        &self,
        actor: &ArtifactActor,
        run: &str,
        key: &str,
    ) -> Result<TextQuoteView, ArtifactError> {
        let mut tx = self.inner.pool.begin().await?;
        let owner: String =
            sqlx::query_scalar("SELECT personal_owner_id FROM users WHERE user_id=$1 AND active")
                .bind(&actor.user)
                .fetch_optional(&mut *tx)
                .await?
                .ok_or(ArtifactError::Forbidden)?;
        authority::scope(&mut tx, actor, &owner, true).await?;
        let request =
            crate::cloud_model::quote_request(&mut tx, run, &owner, &actor.user, key).await?;
        authority::finish(tx, actor).await?;
        self.quote_with_origin(actor, &owner, &request, Some(run), None, None)
            .await
    }
    async fn quote_with_origin(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        r: &CreateTextQuote,
        origin: Option<&str>,
        placement: Option<&TextPlacement>,
        observed: Option<&orange_protocol::owner_authority::AuthorityBinding>,
    ) -> Result<TextQuoteView, ArtifactError> {
        if !r.valid() {
            return Err(ArtifactError::Invalid);
        }
        let digest = match (placement, observed) {
            (Some(terms), Some(binding)) => {
                request_digest("text.quote.observed-placement.v1", &(r, terms, binding))
            }
            (Some(terms), None) => request_digest("text.quote.placement.v1", &(r, terms)),
            (None, None) => request_digest("text.quote.v1", r),
            (None, Some(_)) => return Err(ArtifactError::Invalid),
        }
        .map_err(|_| ArtifactError::Invalid)?;
        let mut tx = self.inner.pool.begin().await?;
        authority::scope(&mut tx, actor, owner, true).await?;
        crate::cloud_model::quote_authority(&mut tx, owner, &actor.user, r, origin).await?;
        crate::store::check_budget_actor(&mut tx, &actor.user, owner, &r.root_budget_id)
            .await
            .map_err(|_| ArtifactError::Forbidden)?;
        if let Some(view) =
            prior_quote(&mut tx, owner, r, actor, &digest, origin, placement).await?
        {
            authority::finish(tx, actor).await?;
            return Ok(view);
        }
        observed_authority(&mut tx, owner, observed).await?;
        let meter = self
            .inner
            .meter
            .as_ref()
            .ok_or(ArtifactError::PricingUnavailable)?;
        owner_price_in(
            &mut tx,
            owner,
            &r.price_version,
            meter,
            placement,
            actor.order.is_some(),
        )
        .await?;
        let root:Option<String>=sqlx::query_scalar("SELECT root_budget_id FROM budget_roots WHERE root_budget_id=$1 AND owner_id=$2 AND state='active' FOR SHARE").bind(&r.root_budget_id).bind(owner).fetch_optional(&mut *tx).await?;
        if root.is_none() {
            return Err(ArtifactError::Forbidden);
        }
        authority::finish(tx, actor).await?;
        let (input, bytes, stamp) = self
            .read(actor, owner, &r.input_upload_id, &r.input_version_id)
            .await?;
        if input.media_type != "application/json" || bytes.len() > MAX_QUOTE_REQUEST_BYTES {
            return Err(ArtifactError::Invalid);
        }
        let value = orange_protocol::canonical::parse_tool_arguments(
            std::str::from_utf8(&bytes.to_vec()).map_err(|_| ArtifactError::Invalid)?,
        )
        .map_err(|_| ArtifactError::Invalid)?;
        let request: orange_protocol::model::GenerateRequest =
            serde_json::from_value(value).map_err(|_| ArtifactError::Invalid)?;
        request.validate().map_err(|_| ArtifactError::Invalid)?;
        let measured = meter.input(request.clone()).await.map_err(meter_error)?;
        let mut tx = self.inner.pool.begin().await?;
        authority::scope(&mut tx, actor, owner, true).await?;
        crate::store::lock_model_invocation(&mut tx, owner, &request.invocation_id)
            .await
            .map_err(|_| ArtifactError::Busy)?;
        // Different invocations and budgets may still collide on the same owner/request key.
        let request_lock = request_digest("text.quote.request.lock.v1", &(owner, &r.request_id))
            .map_err(|_| ArtifactError::Invalid)?;
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))")
            .bind(request_lock)
            .execute(&mut *tx)
            .await?;
        let source =
            crate::cloud_model::quote_authority(&mut tx, owner, &actor.user, r, origin).await?;
        if let Some(row) = &source
            && (row.invocation_id != request.invocation_id
                || row.projection != measured.request_digest())
        {
            return Err(ArtifactError::Conflict);
        }

        crate::store::check_budget_actor(&mut tx, &actor.user, owner, &r.root_budget_id)
            .await
            .map_err(|_| ArtifactError::Forbidden)?;
        // A concurrent submitter may have committed while the meter was outside the transaction.
        if let Some(view) =
            prior_quote(&mut tx, owner, r, actor, &digest, origin, placement).await?
        {
            authority::finish(tx, actor).await?;
            return Ok(view);
        }
        observed_authority(&mut tx, owner, observed).await?;
        let price = owner_price_in(
            &mut tx,
            owner,
            &r.price_version,
            meter,
            placement,
            actor.order.is_some(),
        )
        .await?;
        let root = sqlx::query(
            "SELECT * FROM budget_roots WHERE root_budget_id=$1 AND owner_id=$2 FOR UPDATE",
        )
        .bind(&r.root_budget_id)
        .bind(owner)
        .fetch_optional(&mut *tx)
        .await?
        .ok_or(ArtifactError::Forbidden)?;
        // Root lock serializes same-owner quote request races without holding
        // any DB transaction while counting with the owned backend.
        if let Some(view) =
            prior_quote(&mut tx, owner, r, actor, &digest, origin, placement).await?
        {
            authority::finish(tx, actor).await?;
            return Ok(view);
        }
        if i64::from(r.output_limit) > price.try_get::<i64, _>("output_limit")?
            || measured.profile_digest() != meter.descriptor().profile_digest
        {
            return Err(ArtifactError::Invalid);
        }
        let current = self.row_in(&mut tx, owner, &r.input_upload_id).await?;
        authority::resource(&mut tx, actor, owner, &current, false, false).await?;
        if view(&current)? != input || authority::stamp(&mut tx, &current).await? != stamp {
            return Err(ArtifactError::Forbidden);
        }
        let pricing = TextQuote {
            input_units: measured.units(),
            output_limit: u64::from(r.output_limit),
            input_price: money(price.try_get("input_price")?)?.0,
            output_price: money(price.try_get("output_price")?)?.0,
        };
        let maximum = pricing.maximum().map_err(|_| ArtifactError::Budget)?;
        if placement.is_some_and(|terms| maximum.units() > terms.max_amount.0.units()) {
            return Err(ArtifactError::PlacementCeilingExceeded);
        }
        Budget {
            limit: money(root.try_get("limit_amount")?)?.0,
            spent: money(root.try_get("spent")?)?.0,
            reserved: money(root.try_get("reserved")?)?.0,
            closing: root.try_get::<String, _>("state")? != "active",
        }
        .reserve(maximum)
        .map_err(|_| ArtifactError::Budget)?;
        let quote = id();
        let expires:i64=sqlx::query_scalar("INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at) VALUES($1,$2,$3,$4,$5,$6,$7,clock_timestamp()+interval '60 seconds') RETURNING floor(extract(epoch FROM expires_at))::bigint").bind(&quote).bind(owner).bind(&r.root_budget_id).bind(&request.invocation_id).bind(measured.request_digest()).bind(&r.price_version).bind(maximum.units()).fetch_one(&mut *tx).await?;
        if let Some(terms) = placement {
            sqlx::query("INSERT INTO quote_execution_plans(quote_id,target_node_id,execution_profile_id,request_projection_digest,job_deadline,
               placement_region,placement_model,placement_ceiling) VALUES($1,$2,$3,$4,date_trunc('second',clock_timestamp()+interval '5 minutes'),$5,$6,$7)")
                .bind(&quote).bind(price.try_get::<String,_>("node_id")?).bind(price.try_get::<String,_>("execution_profile_id")?)
                .bind(measured.request_digest()).bind(&terms.region_id).bind(&terms.model_version).bind(terms.max_amount.0.units()).execute(&mut *tx).await?;
        } else {
            sqlx::query("INSERT INTO quote_execution_plans(quote_id,target_node_id,execution_profile_id,request_projection_digest,job_deadline) VALUES($1,$2,$3,$4,date_trunc('second',clock_timestamp()+interval '5 minutes'))").bind(&quote).bind(price.try_get::<String,_>("node_id")?).bind(price.try_get::<String,_>("execution_profile_id")?).bind(measured.request_digest()).execute(&mut *tx).await?;
        }
        sqlx::query("INSERT INTO quote_metering(quote_id,request_id,owner_id,requester_id,request_digest,input_artifact_id,input_version_id,input_units,output_limit,price_version,meter_profile_digest,provider_owner_id,input_price,output_price,fee_bps) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15)").bind(&quote).bind(&r.request_id).bind(owner).bind(&actor.user).bind(&digest).bind(&input.artifact_id).bind(&input.version_id).bind(measured.units() as i64).bind(i64::from(r.output_limit)).bind(&r.price_version).bind(measured.profile_digest()).bind(price.try_get::<String,_>("provider_owner_id")?).bind(pricing.input_price.units()).bind(pricing.output_price.units()).bind(price.try_get::<i32,_>("fee_bps")?).execute(&mut *tx).await?;
        if let Some(row) = source {
            let run = row.run_id;
            sqlx::query(
                "INSERT INTO cloud_model_quotes(quote_id,run_id,allocation_id) VALUES($1,$2,$3)",
            )
            .bind(&quote)
            .bind(&run)
            .bind(row.allocation_id)
            .execute(&mut *tx)
            .await?;
            crate::cloud_model::live(&mut tx, &run, owner, &actor.user).await?;
        }
        crate::events::append(&mut tx, owner, &quote, "quote.created", &digest).await?;
        authority::finish(tx, actor).await?;
        Ok(TextQuoteView {
            quote_id: quote,
            root_budget_id: r.root_budget_id.clone(),
            invocation_id: request.invocation_id,
            request_projection_digest: measured.request_digest().into(),
            price_version: r.price_version.clone(),
            meter_profile_digest: measured.profile_digest().into(),
            input_units: measured.units().to_string(),
            output_limit: r.output_limit.to_string(),
            max_amount: Money(maximum),
            expires_at_unix: expires.to_string(),
        })
    }
    pub(super) async fn measure_job_output(
        &self,
        job: &str,
        request: orange_protocol::model::GenerateRequest,
        candidate: orange_protocol::model::ResponseCandidate,
    ) -> Result<Option<MeasuredOutput>, ArtifactError> {
        let row = sqlx::query(
            "SELECT m.* FROM jobs j JOIN quote_metering m USING(quote_id) WHERE j.job_id=$1",
        )
        .bind(job)
        .fetch_optional(&self.inner.pool)
        .await?;
        let Some(row) = row else {
            return Ok(None);
        };
        let meter = self
            .inner
            .meter
            .as_ref()
            .ok_or(ArtifactError::PricingUnavailable)?;
        if row.try_get::<String, _>("meter_profile_digest")? != meter.descriptor().profile_digest {
            return Err(ArtifactError::Forbidden);
        }
        let fact = meter
            .output(
                request,
                candidate,
                row.try_get::<i64, _>("output_limit")? as u64,
            )
            .await
            .map_err(meter_error)?;
        if fact.input().units() != row.try_get::<i64, _>("input_units")? as u64 {
            return Err(ArtifactError::Integrity);
        }
        Ok(Some(fact))
    }
    pub(super) async fn record_usage(
        &self,
        tx: &mut Tx<'_>,
        job: &str,
        response: &str,
        fact: Option<&MeasuredOutput>,
    ) -> Result<(), ArtifactError> {
        let snapshot=sqlx::query("SELECT m.*,q.projection_digest,q.max_amount FROM jobs j JOIN quotes q USING(quote_id) JOIN quote_metering m USING(quote_id) WHERE j.job_id=$1").bind(job).fetch_optional(&mut **tx).await?;
        let Some(snapshot) = snapshot else {
            return if fact.is_none() {
                Ok(())
            } else {
                Err(ArtifactError::Integrity)
            };
        };
        let fact = fact.ok_or(ArtifactError::PricingUnavailable)?;
        let meter = self
            .inner
            .meter
            .as_ref()
            .ok_or(ArtifactError::PricingUnavailable)?;
        price_in(
            tx,
            &snapshot.try_get::<String, _>("price_version")?,
            meter,
            None,
        )
        .await?;
        if fact.input().profile_digest() != snapshot.try_get::<String, _>("meter_profile_digest")?
            || fact.input().request_digest()
                != snapshot.try_get::<String, _>("projection_digest")?
            || fact.response_digest() != response
            || fact.input().units() != snapshot.try_get::<i64, _>("input_units")? as u64
            || fact.units() > snapshot.try_get::<i64, _>("output_limit")? as u64
        {
            return Err(ArtifactError::Integrity);
        }
        sqlx::query("INSERT INTO job_usage_facts(job_id,meter_profile_digest,request_projection_digest,response_digest,output_projection_digest,input_units,output_units,has_tools) VALUES($1,$2,$3,$4,$5,$6,$7,$8)").bind(job).bind(fact.input().profile_digest()).bind(fact.input().request_digest()).bind(response).bind(fact.projection_digest()).bind(fact.input().units() as i64).bind(fact.units() as i64).bind(fact.has_tools()).execute(&mut **tx).await?;
        Ok(())
    }
}
