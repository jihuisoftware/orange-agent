//! Select only negotiated work. The owner row stays locked through the actual offer.
use super::{DeviceSession, SessionError};
use sqlx::{Postgres, Transaction};

const SOURCES: &str = " FROM jobs j JOIN quote_execution_plans p USING(quote_id)
    JOIN reviewed_execution_profiles r USING(execution_profile_id) JOIN quotes q USING(quote_id)
    JOIN owners o ON o.owner_id=j.owner_id JOIN budget_roots b ON b.root_budget_id=j.root_budget_id ";
const ELIGIBILITY: &str = " WHERE p.target_node_id=$1 AND j.execution_state='queued' AND j.settlement_state='pending'
    AND o.state='active' AND b.state='active' AND r.enabled AND p.request_projection_digest=q.projection_digest
    AND p.job_deadline>clock_timestamp()+interval '11 seconds'
    AND NOT EXISTS(SELECT 1 FROM quote_metering qm JOIN text_prices tp ON tp.price_version=qm.price_version
        JOIN trusted_meter_profiles mp ON mp.profile_digest=qm.meter_profile_digest WHERE qm.quote_id=j.quote_id
        AND (NOT provider_rate_allows(tp.node_id,tp.execution_profile_id,'text',qm.input_price,qm.output_price,qm.fee_bps) OR NOT tp.enabled OR NOT mp.enabled OR qm.price_version<>q.price_version OR tp.execution_profile_id<>p.execution_profile_id
        OR tp.node_id<>p.target_node_id OR qm.provider_owner_id<>(SELECT owner_id FROM nodes WHERE node_id=p.target_node_id)
        OR (mp.descriptor->>'execution_digest'<>r.execution_profile_digest AND NOT (personal_gpu_live(tp.node_id,tp.execution_profile_id,tp.meter_profile_digest) AND EXISTS(SELECT FROM personal_trial_holds h JOIN personal_text_reviews rv USING(quote_id) WHERE h.job_id=j.job_id AND rv.offer_id IS NOT NULL)))))
    AND ((j.purpose<>'transcription' AND (NOT j.input_required OR ($2=1 AND ";
const LEGACY_TEXT_INPUT: &str = "EXISTS(SELECT 1 FROM job_inputs i WHERE i.job_id=j.job_id)";

// Rank work that can still use its original input. The locked checks in
// artifacts::inputs also run at offer and at ACK, after this snapshot.
const CURRENT_TEXT_INPUT: &str = "EXISTS(
    SELECT 1 FROM job_inputs i JOIN artifacts a USING(artifact_id)
    JOIN artifact_pins pin ON pin.artifact_id=a.artifact_id AND pin.reference_id='job-input:'||i.job_id
    JOIN users buyer ON buyer.user_id=i.authorizing_user_id
    WHERE i.job_id=j.job_id AND buyer.user_id=j.submitting_user_id AND i.owner_id=j.owner_id AND a.owner_id=j.owner_id
      AND a.state='available' AND orange_artifact_content_live(a.artifact_id)
      AND ((buyer.personal_owner_id=j.owner_id AND a.resource_id IS NULL AND i.organization_policy IS NULL AND i.acl_version IS NULL)
        OR (buyer.personal_owner_id<>j.owner_id AND EXISTS (
            SELECT 1 FROM team_resources resource JOIN organizations org USING(organization_id)
            JOIN resource_acl acl ON acl.resource_id=resource.resource_id AND acl.user_id=buyer.user_id
            WHERE resource.resource_id=a.resource_id AND resource.organization_id=j.owner_id AND NOT resource.deleted
              AND NOT acl.revoked AND acl.access IN ('read','write') AND org.policy_version=i.organization_policy
              AND resource.acl_version=i.acl_version)))) ";
const AUDIO: &str = " OR (j.purpose='transcription' AND j.input_required
    AND NOT EXISTS(SELECT 1 FROM transcription_quote_terms qt JOIN transcription_prices pr USING(price_version)
        WHERE qt.quote_id=j.quote_id AND (NOT pr.enabled OR NOT provider_rate_allows(pr.node_id,pr.execution_profile_id,'transcription',qt.price_per_minute,0,qt.fee_bps)))
    AND EXISTS(SELECT 1 FROM transcription_input_candidates c WHERE c.owner_id=j.owner_id AND c.invocation_id=j.invocation_id
        AND c.root_budget_id=j.root_budget_id AND c.author_id=j.submitting_user_id AND c.node_id=p.target_node_id
        AND c.execution_profile_id=p.execution_profile_id AND c.projection_digest=q.projection_digest
        AND c.session_id=$3 AND c.connection_epoch=$4)) ";
const FRESH: &str =
    " NOT EXISTS(SELECT 1 FROM worker_execution_attempts past WHERE past.job_id=j.job_id) ";

// Eligibility is a read-side filter. The later locked job_authority checks still decide
// whether the offer and StartGrant can commit if a buyer loses authority after selection.
const CURRENT_BUYER: &str = " AND (j.submitting_user_id IS NULL OR EXISTS (
    SELECT 1 FROM users buyer JOIN owners personal ON personal.owner_id=buyer.personal_owner_id
    WHERE buyer.user_id=j.submitting_user_id AND buyer.active AND personal.state='active'
      AND (personal.owner_id=j.owner_id OR EXISTS (
          SELECT 1 FROM memberships m JOIN organizations org USING(organization_id)
          JOIN budget_user_grants g ON g.user_id=m.user_id AND g.root_budget_id=j.root_budget_id
          WHERE m.organization_id=j.owner_id AND m.user_id=buyer.user_id AND m.active
            AND m.role IN ('owner','admin','member') AND g.can_submit)))) ";

pub(super) async fn next_candidate(
    tx: &mut Transaction<'_, Postgres>,
    session: &DeviceSession,
) -> Result<Option<(String, Option<String>)>, SessionError> {
    // Historical live sessions may still be serving the schema predating retries or quotas.
    let (has_quota, has_retry, has_subject, has_authority): (bool, bool, bool, bool) = sqlx::query_as(
        "SELECT to_regclass('worker_dispatch_owners') IS NOT NULL,
                to_regclass('worker_ready_prestart_retries') IS NOT NULL,
                to_regclass('worker_dispatch_subjects') IS NOT NULL, to_regnamespace('orange_authority') IS NOT NULL",
    )
    .fetch_one(&mut **tx)
    .await?;
    let trial: bool = sqlx::query_scalar("SELECT to_regclass('public.personal_trial') IS NOT NULL")
        .fetch_one(&mut **tx)
        .await?;
    let retry = has_retry && session.rejection_receipts_version == 1;
    let audio = session.transcription_input_version == 1;
    let mut statement = sqlx::QueryBuilder::<Postgres>::new("SELECT j.job_id,");
    statement.push(if retry { "t.attempt_id" } else { "NULL::text" });
    statement.push(SOURCES);
    if retry {
        statement.push(" LEFT JOIN worker_ready_prestart_retries t ON t.job_id=j.job_id AND t.node_id=p.target_node_id ");
    }
    if has_quota {
        statement.push(" JOIN worker_dispatch_owners policy ON policy.owner_id=j.owner_id
            LEFT JOIN ledger_transactions hold ON hold.owner_id=j.owner_id AND hold.business_key='reserve:'||j.job_id ");
    }
    if has_subject {
        statement.push(
            " JOIN worker_dispatch_subjects subject ON subject.subject_kind=
            CASE WHEN j.submitting_user_id IS NULL THEN 'legacy_owner' ELSE 'user' END
            AND subject.subject_id=coalesce(j.submitting_user_id,j.owner_id) ",
        );
    }
    statement.push(ELIGIBILITY);
    statement.push(if has_quota {
        CURRENT_TEXT_INPUT
    } else {
        LEGACY_TEXT_INPUT
    });
    statement.push("))) ");
    if audio {
        statement.push(AUDIO);
    }
    statement.push(") AND (");
    statement.push(FRESH);
    if retry {
        statement.push(" OR (j.purpose<>'transcription' AND t.attempt_id IS NOT NULL)");
    }
    statement.push(')');
    if trial {
        statement.push(" AND public.personal_trial_dispatch(j.job_id,p.target_node_id) ");
    }
    if has_authority {
        statement.push(
            " AND public.orange_inference_offer_candidate(j.quote_id,p.target_node_id,
            (SELECT certificate_sha256 FROM worker_sessions WHERE node_id=p.target_node_id)) ",
        );
    }
    if has_quota {
        statement.push(CURRENT_BUYER);
        if has_subject {
            statement.push(" AND (subject.slot_limit IS NULL OR subject.occupied<subject.slot_limit)
                AND (policy.occupied<10 OR NOT EXISTS(SELECT 1 FROM organizations org WHERE org.organization_id=j.owner_id))");
        }
        statement.push(" AND policy.occupied<policy.concurrency_limit AND registry_profile_current(r.execution_profile_id)
            ORDER BY policy.last_offer,hold.created_at NULLS LAST,j.job_id LIMIT 1 FOR UPDATE OF policy");
        if has_subject {
            statement.push(",subject");
        }
        statement.push(" SKIP LOCKED");
    } else if retry {
        statement.push(" ORDER BY (t.attempt_id IS NOT NULL),j.job_id LIMIT 1");
    } else {
        statement.push(" ORDER BY j.job_id LIMIT 1");
    }
    let mut query = statement
        .build_query_as()
        .bind(&session.node_id)
        .bind(session.input_artifacts_version as i32);
    if audio {
        query = query
            .bind(&session.session_id)
            .bind(session.connection_epoch);
    }
    Ok(query.fetch_optional(&mut **tx).await?)
}
