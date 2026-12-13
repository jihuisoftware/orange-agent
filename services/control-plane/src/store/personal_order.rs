//! One transaction for exact personal funding, immutable input and the approval
//! receipt. Reconciliation compares the historical approval, never today's funds.
use super::*;
use orange_protocol::personal_order::{Approval, Terms};

#[derive(Clone, Copy)]
pub(super) enum Origin<'a> {
    Standard,
    Cloud(&'a str),
    Personal(&'a Approval),
}
impl Store {
    pub(crate) async fn submit_personal_order(
        &self,
        actor: &crate::artifacts::ArtifactActor,
        approval: &Approval,
    ) -> Result<JobView, StoreError> {
        let req = approval.submission().map_err(|_| StoreError::Invalid)?;
        let grant = actor.order.as_ref().ok_or(StoreError::Forbidden)?;
        if approval.terms.owner_id != grant.owner || approval.terms.user_id != actor.user {
            return Err(StoreError::Forbidden);
        }
        self.submit_as(
            Some(actor),
            &grant.owner,
            &req.invocation_id,
            &req,
            Origin::Personal(approval),
        )
        .await
    }
}

pub(crate) fn terms_digest(t: &Terms) -> Result<String, StoreError> {
    request_digest("personal.text.terms.v1", t).map_err(|_| StoreError::Invalid)
}
pub(crate) fn preview_digest(
    actor: &crate::artifacts::ArtifactActor,
    quote: &str,
    hold: orange_protocol::personal_order::Sources,
) -> Result<String, StoreError> {
    let grant = actor.order.as_ref().ok_or(StoreError::Forbidden)?;
    request_digest("personal.text.preview.v1", &(&grant.id, quote, hold))
        .map_err(|_| StoreError::Invalid)
}
fn digest(a: &Approval) -> Result<String, StoreError> {
    request_digest("personal.text.approval.v1", a).map_err(|_| StoreError::Invalid)
}
impl Origin<'_> {
    pub(super) async fn replay(
        self,
        tx: &mut Transaction<'_, Postgres>,
        job: &str,
    ) -> Result<(), StoreError> {
        if let Self::Personal(a) = self {
            let original:Option<String>=sqlx::query_scalar("SELECT approval_digest FROM personal_text_approvals WHERE job_id=$1 AND quote_id=$2")
                .bind(job).bind(&a.terms.quote.quote_id).fetch_optional(&mut **tx).await?;
            if original != Some(digest(a)?) {
                return Err(StoreError::Conflict);
            }
        }
        Ok(())
    }
    pub(super) async fn admission(
        self,
        tx: &mut Transaction<'_, Postgres>,
        actor: Option<&crate::artifacts::ArtifactActor>,
        quote: &str,
    ) -> Result<(), StoreError> {
        let expected: Option<String> =
            sqlx::query_scalar("SELECT terms_digest FROM personal_text_reviews WHERE quote_id=$1")
                .bind(quote)
                .fetch_optional(&mut **tx)
                .await?;
        match (self, expected) {
            (Self::Personal(a), Some(d)) if terms_digest(&a.terms)? == d => {
                let digest = preview_digest(actor.ok_or(StoreError::Forbidden)?, quote, a.hold)?;
                let seen:bool=sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM personal_text_previews WHERE quote_id=$1 AND preview_digest=$2)")
                    .bind(quote).bind(digest).fetch_one(&mut **tx).await?;
                if seen {
                    Ok(())
                } else {
                    Err(StoreError::QuoteAuthorityChanged)
                }
            }
            (Self::Personal(_), _) | (_, Some(_)) => Err(StoreError::QuoteMismatch),
            (_, None) => Ok(()),
        }
    }
    pub(super) fn check_hold(self, held: [i64; 3]) -> Result<(), StoreError> {
        if let Self::Personal(a) = self
            && a.hold.units() != held
        {
            return Err(StoreError::QuoteAuthorityChanged);
        }
        Ok(())
    }
    pub(super) async fn bind(
        self,
        tx: &mut Transaction<'_, Postgres>,
        job: &str,
    ) -> Result<(), StoreError> {
        let Self::Personal(a) = self else {
            return Ok(());
        };
        let t = &a.terms;
        let artifact:String=sqlx::query_scalar("INSERT INTO job_inputs(job_id,artifact_id,version_id,owner_id,authorizing_user_id,artifact_sha256,size_bytes,projection_digest)
            SELECT j.job_id,a.artifact_id,a.version_id,a.owner_id,m.requester_id,a.sha256,a.size_bytes,q.projection_digest
            FROM jobs j JOIN quotes q ON q.quote_id=j.quote_id AND q.owner_id=j.owner_id
            JOIN quote_metering m ON m.quote_id=q.quote_id AND m.owner_id=q.owner_id AND m.requester_id=j.submitting_user_id
            JOIN quote_execution_plans p ON p.quote_id=q.quote_id AND p.request_projection_digest=q.projection_digest
            JOIN artifacts a ON a.artifact_id=m.input_artifact_id AND a.version_id=m.input_version_id
            WHERE j.job_id=$1 AND j.owner_id=$2 AND j.submitting_user_id=$3 AND j.input_required
            AND a.owner_id=j.owner_id AND a.creator_id=m.requester_id AND a.resource_id IS NULL
            AND a.version_id=$4 AND a.sha256=$5 AND a.media_type='application/json' AND a.size_bytes BETWEEN 1 AND 262144
            AND a.state='available' AND orange_artifact_content_live(a.artifact_id)
            AND q.max_amount=j.reserved AND q.max_amount=$6 AND p.job_deadline>clock_timestamp()
            AND p.placement_region=$7 AND p.placement_model=$8 AND p.placement_ceiling=$9
            AND q.expires_at>clock_timestamp() AND floor(extract(epoch FROM clock_timestamp()))::bigint<$10
            RETURNING artifact_id")
            .bind(job).bind(&t.owner_id).bind(&t.user_id).bind(&t.input_version_id).bind(&t.input_sha256)
            .bind(t.quote.max_amount.0.units()).bind(&t.placement.region_id).bind(&t.placement.model_version)
            .bind(t.placement.max_amount.0.units()).bind(t.quote.expires_at_unix.parse::<i64>().map_err(|_|StoreError::Invalid)?)
            .fetch_optional(&mut **tx).await?.ok_or(StoreError::QuoteMismatch)?;
        crate::artifacts::inputs::record_input_bound(
            tx,
            &t.owner_id,
            job,
            &artifact,
            &t.quote.request_projection_digest,
        )
        .await?;
        sqlx::query(
            "INSERT INTO personal_text_approvals(job_id,quote_id,approval_digest) VALUES($1,$2,$3)",
        )
        .bind(job)
        .bind(&t.quote.quote_id)
        .bind(digest(a)?)
        .execute(&mut **tx)
        .await?;
        Ok(())
    }
}
