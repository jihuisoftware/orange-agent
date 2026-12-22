//! A read-only view of reviewed capacity in the isolated personal pilot.
//! The two branches below are independent; listing-derived trial records
//! never establish friend access. A search result cannot authorize payment.
use super::*;
use orange_protocol::personal_sharing::{
    Candidate, Directory, Placement, Policy, Preference, Search, Selection, Source,
};

use orange_protocol::pricing::TextPriceView;
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct RegionalSearch {
    search: Search,
    additional_regions: Vec<String>,
    model_sha256: String,
}
#[derive(serde::Serialize)]
pub(crate) struct RegionalMatch {
    regions: Vec<String>,
    directory: Directory,
    model: ReviewedTextModel,
}
struct Snapshot {
    page: Directory,
    selected: Option<(Placement, i64)>,
    rates: Vec<TextPriceView>,
}
impl ArtifactStore {
    pub(crate) async fn personal_directory(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        spec: &Search,
    ) -> Result<Directory, ArtifactError> {
        Ok(self
            .directory_snapshot(actor, owner, spec, std::slice::from_ref(&spec.region), None)
            .await?
            .page)
    }

    pub(crate) async fn regional_match(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        query: RegionalSearch,
    ) -> Result<RegionalMatch, ArtifactError> {
        let spec = query.search;
        if !spec.valid()
            || query.additional_regions.len() > 3
            || !orange_protocol::valid_digest(&query.model_sha256)
        {
            return Err(ArtifactError::Invalid);
        }
        let mut regions = vec![spec.region.clone()];
        for key in query.additional_regions {
            if !matches!(key.as_str(), "us" | "jp" | "hk" | "cn") || regions.contains(&key) {
                return Err(ArtifactError::Invalid);
            }
            regions.push(key);
        }
        let mut model = self
            .reviewed_text_model()?
            .ok_or(ArtifactError::PricingUnavailable)?;
        if model.model_version != spec.model_version || model.model_sha256 != query.model_sha256 {
            return Err(ArtifactError::NotReady);
        }
        let snapshot = self
            .directory_snapshot(actor, owner, &spec, &regions, None)
            .await?;
        model.offers = snapshot.rates;
        Ok(RegionalMatch {
            regions,
            directory: snapshot.page,
            model,
        })
    }

    pub(crate) async fn resolve_selection(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        spec: &Search,
        selection: &Selection,
    ) -> Result<(Placement, i64), ArtifactError> {
        if !selection.valid() || !spec.scope.allows(selection.source) {
            return Err(ArtifactError::Invalid);
        }
        self.directory_snapshot(
            actor,
            owner,
            spec,
            std::slice::from_ref(&spec.region),
            Some(selection),
        )
        .await?
        .selected
        .ok_or(ArtifactError::NotReady)
    }

    async fn directory_snapshot(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        spec: &Search,
        regions: &[String],
        chosen: Option<&Selection>,
    ) -> Result<Snapshot, ArtifactError> {
        if !spec.valid() {
            return Err(ArtifactError::Invalid);
        }
        if actor.order.is_none() {
            return Err(ArtifactError::Forbidden);
        }
        let pages = if spec.scope.public && chosen.is_none() {
            self.public_pages(actor, owner, regions, i64::from(spec.output_limit))
                .await?
        } else {
            None
        };
        let mut tx = self.inner.pool.begin().await?;
        authority::scope(&mut tx, actor, owner, false).await?;
        let at: i64 =
            sqlx::query_scalar("SELECT floor(extract(epoch FROM clock_timestamp()))::bigint")
                .fetch_one(&mut *tx)
                .await?;
        let mut rates = Vec::new();
        let mut page = Directory {
            candidates: vec![],
            observed_unix: at,
            more: false,
        };
        if (!spec.scope.public && !spec.scope.friends)
            || chosen.is_some_and(|s| s.valid_until <= at || s.valid_until > at + 30)
        {
            authority::finish(tx, actor).await?;
            return Ok(Snapshot {
                page,
                rates,
                selected: None,
            });
        }
        // An unavailable region is an incomplete search, never an empty
        // inventory that would let automatic matching silently move elsewhere.
        // Lock in canonical order on the writer. All regions are mandatory,
        // and a pending change fails this advisory read immediately. Bound
        // matcher work so a slow read cannot hold off a regional pause.
        sqlx::query("SET LOCAL statement_timeout='3s'")
            .execute(&mut *tx)
            .await?;
        let epochs:Vec<(String,i64)>=sqlx::query_as(
           "SELECT region_id,epoch FROM personal_regions WHERE region_id=ANY($1::text[]) AND accepting
            ORDER BY region_id FOR SHARE NOWAIT")
           .bind(regions).fetch_all(&mut *tx).await.map_err(|e|{
                if e.as_database_error().and_then(|err|err.code()).as_deref()==Some("55P03"){ArtifactError::NotReady}
                else{e.into()}
           })?;
        if epochs.len() != regions.len() {
            return Err(ArtifactError::NotReady);
        }
        let origins = match pages {
            Some(pages) => Some(pages.verify(&mut tx, regions).await?),
            None => None,
        };
        let meter = self
            .inner
            .meter
            .as_ref()
            .filter(|m| m.available())
            .ok_or(ArtifactError::PricingUnavailable)?;
        let d = meter.descriptor();
        if d.model_version != spec.model_version
            || spec.input_units + spec.output_limit > d.context_tokens
        {
            authority::finish(tx, actor).await?;
            return Ok(Snapshot {
                page,
                rates,
                selected: None,
            });
        }
        let rows=sqlx::query(concat!(
            "WITH eligible AS (",eligible_price_sql!(
            "SELECT p.price_version,p.node_id,p.fee_bps,p.input_price,p.output_price,p.output_limit,
                    n.owner_id AS provider,n.region_id,n.version,r.execution_profile_id,
                    div($7::bigint*p.input_price::numeric+999,1000)+div($8::bigint*p.output_price::numeric+999,1000) AS estimate ",
            " AND n.region_id=ANY($6::text[]) AND u.personal_owner_id=n.owner_id AND n.owner_id<>$10
              AND p.output_limit>=$8
              AND c.node_id=n.node_id AND worker_control_path_allowed(s.node_id,s.session_id,c.certificate_sha256)
              AND public.orange_inference_candidate($10,n.node_id)
              AND personal_gate_allows(n.node_id,clock_timestamp())
              AND s.last_seen_at BETWEEN clock_timestamp()-interval '45 seconds' AND clock_timestamp()
              AND (EXISTS(SELECT 1 FROM reviewed_cpu_profiles cpu WHERE cpu.execution_profile_id=p.execution_profile_id
                         AND cpu.context_tokens>=$7+$8)
                   OR (personal_gpu_live(p.node_id,p.execution_profile_id,p.meter_profile_digest)
                       AND EXISTS(SELECT FROM reviewed_gpu_profiles g WHERE g.execution_profile_id=p.execution_profile_id
                                 AND g.context_tokens>=$7+$8)))
              AND NOT EXISTS(SELECT FROM personal_selected_slots slot WHERE slot.node_id=n.node_id)
              AND NOT EXISTS(SELECT FROM worker_execution_attempts a WHERE a.node_id=n.node_id
                         AND a.state IN ('offered','started','unknown'))
              AND NOT EXISTS(SELECT FROM quote_execution_plans qp JOIN jobs j USING(quote_id) WHERE qp.target_node_id=n.node_id
                         AND j.execution_state='queued' AND j.settlement_state='pending' AND qp.job_deadline>clock_timestamp())"
            ),"), sources AS (
              SELECT i.node_id,i.provider,true AS friend,i.invite_id AS origin,i.not_before AS begins,
                     least(i.expires_at,t.ends_at) AS ends,i.max_jobs-i.used_jobs AS left_jobs,
                     i.max_credits-i.held-i.spent AS left_amount,
                     current_personal_rate(i.price_pin,i.peak_price,statement_timestamp()) AS price_pin,
                     i.allow_free,i.peak_price IS NOT NULL AS automatic
              FROM personal_invites i CROSS JOIN personal_trial t
              WHERE $11 AND i.buyer=$10 AND i.listing_id IS NULL AND i.revoked_at IS NULL
                    AND personal_invitation_live(i.invite_id,$10,i.node_id)
              UNION ALL
              SELECT l.node_id,l.provider,false,l.listing_id,l.begins,least(l.ends,t.ends_at),
                     l.max_jobs-l.used_jobs,l.max_credits-l.held-l.spent,
                     current_personal_rate(l.price_pin,l.peak_price,statement_timestamp()),l.allow_free,l.peak_price IS NOT NULL
              FROM personal_listings l CROSS JOIN personal_trial t
              WHERE $12 AND ($14::text[] IS NULL OR l.listing_id=ANY($14::text[]::uuid[]))
                    AND personal_listing_live(l.listing_id,$10,l.node_id)
                    AND NOT EXISTS(SELECT FROM personal_invites i WHERE i.listing_id=l.listing_id
                                AND i.buyer=$10 AND i.revoked_at IS NOT NULL)
            ), candidates AS (
              SELECT e.*,s.friend,s.allow_free,s.origin::text AS source_id,s.left_jobs,s.left_amount,
                     floor(extract(epoch FROM s.begins))::bigint AS begins,
                     floor(extract(epoch FROM s.ends))::bigint AS ends,
                     coalesce(policy.revision,0)+1 AS policy_epoch,
                     (SELECT epoch FROM personal_trial) AS trial_epoch,
                     stats.ms
              FROM eligible e JOIN sources s USING(node_id,provider)
              LEFT JOIN personal_supply_policy policy ON policy.node_id=e.node_id AND policy.owner_id=e.provider
              LEFT JOIN LATERAL(
                SELECT CASE WHEN count(*)>=3 THEN percentile_disc(0.5) WITHIN GROUP (ORDER BY recent.ms) END AS ms
                FROM (
                  SELECT floor(extract(epoch FROM (o.created_at-a.created_at))*1000)::bigint AS ms
                  FROM worker_execution_attempts a JOIN worker_output_uploads o USING(attempt_id,job_id,node_id)
                  JOIN jobs j ON j.job_id=a.job_id JOIN quote_execution_plans qp ON qp.quote_id=j.quote_id
                  WHERE a.node_id=e.node_id AND a.state='closed' AND j.execution_state='succeeded'
                    AND qp.execution_profile_id=e.execution_profile_id AND o.created_at>a.created_at
                    AND a.created_at>=clock_timestamp()-interval '7 days'
                  ORDER BY a.created_at DESC LIMIT 32
                ) recent
              ) stats ON true
              WHERE coalesce(policy.mode,'enabled')='enabled' AND s.left_jobs>0 AND e.estimate<=s.left_amount
                    AND (s.price_pin=e.price_version OR (NOT s.automatic AND s.price_pin IS NULL))
                    AND s.allow_free=(e.input_price=0 AND e.output_price=0)
                    AND e.estimate<=$9::bigint
            )
            SELECT * FROM candidates
            ORDER BY CASE WHEN $13='speed' THEN ms END ASC NULLS LAST,
                     CASE WHEN $13='balanced' THEN friend END DESC,
                     estimate,ms ASC NULLS LAST,friend DESC,array_position($6::text[],region_id),source_id,price_version
            LIMIT 11"
        )).bind(&d.profile_digest).bind(serde_json::to_value(d).map_err(|_|ArtifactError::Integrity)?)
            .bind(&d.execution_digest).bind(&d.model_sha256).bind(&d.model_version).bind(regions)
            .bind(i64::from(spec.input_units)).bind(i64::from(spec.output_limit)).bind(spec.maximum.0.units())
            .bind(owner).bind(spec.scope.friends).bind(spec.scope.public)
            .bind(match spec.preference {Preference::Speed=>"speed", Preference::Cost=>"cost",Preference::Balanced=>"balanced"})
            .bind(origins).fetch_all(&mut *tx).await?;
        for row in rows {
            let region: String = row.try_get("region_id")?;
            let epoch = epochs
                .iter()
                .find(|(key, _)| key == &region)
                .map(|(_, e)| *e)
                .ok_or(ArtifactError::Integrity)?;
            // Bind each result to its selected region, never an implicitly
            // interchangeable set of possible processing destinations.
            let mut local = spec.clone();
            local.region.clone_from(&region);
            let spec = &local;
            let friend: bool = row.try_get("friend")?;
            let policy = Policy {
                provider: row.try_get("provider")?,
                node: row.try_get("node_id")?,
                model_version: d.model_version.clone(),
                model_sha256: d.model_sha256.clone(),
                region,
                policy_epoch: row.try_get("policy_epoch")?,
                enabled: true,
                stopped: false,
                source: if friend {
                    Source::FriendGrant
                } else {
                    Source::PublicListing
                },
                source_id: row.try_get("source_id")?,
                // Trial grants/listings are immutable. Terms change by replacement.
                source_revision: row.try_get("trial_epoch")?,
                subject: friend.then(|| owner.to_owned()),
                start: row.try_get("begins")?,
                end: row.try_get("ends")?,
                jobs_left: u32::try_from(row.try_get::<i32, _>("left_jobs")?)
                    .map_err(|_| ArtifactError::Integrity)?,
                credits_left: money(row.try_get("left_amount")?)?,
                input_price: money(row.try_get("input_price")?)?,
                output_price: money(row.try_get("output_price")?)?,
                output_limit: u32::try_from(row.try_get::<i64, _>("output_limit")?)
                    .map_err(|_| ArtifactError::Integrity)?,
                context_tokens: d.context_tokens,
                fee_bps: u16::try_from(row.try_get::<i32, _>("fee_bps")?)
                    .map_err(|_| ArtifactError::Integrity)?,
                price_version: row.try_get("price_version")?,
                meter_digest: d.profile_digest.clone(),
                approved_free: row.try_get("allow_free")?,
            };
            let Ok((placement, cost)) = policy.eligible(owner, spec, at) else {
                continue;
            };
            let deadline = chosen.map_or(policy.end.min(at + 30), |s| s.valid_until);
            if deadline > policy.end {
                continue;
            }
            let offer = request_digest(
                "personal-directory-region-v1",
                &(&placement, spec, deadline, epoch),
            )
            .map_err(|_| ArtifactError::Integrity)?;
            if let Some(selection) = chosen {
                if selection.offer_id == offer
                    && selection.source == placement.source
                    && selection.provider_alias
                        == placement
                            .provider_alias()
                            .map_err(|_| ArtifactError::Integrity)?
                {
                    authority::finish(tx, actor).await?;
                    return Ok(Snapshot {
                        page,
                        rates,
                        selected: Some((placement, epoch)),
                    });
                }
                continue;
            }
            let ms = row
                .try_get::<Option<i64>, _>("ms")?
                .and_then(|v| u32::try_from(v).ok());
            if page.candidates.len() == 10 {
                page.more = true;
                break;
            }
            // The client sees only a per-offer alias and a commitment to
            // the rate version. It verifies the original version at review.
            let mut masked = placement;
            masked.node = format!("offer.{offer}");
            masked.price_version =
                request_digest("personal-match-rate-v1", &(&offer, &masked.price_version))
                    .map_err(|_| ArtifactError::Integrity)?;
            let item: Candidate = masked
                .project(offer, cost, ms, deadline)
                .map_err(|_| ArtifactError::Integrity)?;
            rates.push(TextPriceView {
                price_version: masked.price_version,
                model_version: masked.model_version,
                node_id: masked.node,
                meter_profile_digest: masked.meter_digest,
                input_price: masked.input_price,
                output_price: masked.output_price,
                output_limit: masked.output_limit.to_string(),
                fee_bps: masked.fee_bps,
            });
            page.candidates.push(item);
        }
        authority::finish(tx, actor).await?;
        Ok(Snapshot {
            page,
            rates,
            selected: None,
        })
    }
}
