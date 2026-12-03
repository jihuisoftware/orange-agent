use super::*;
use orange_protocol::{
    events::parse_cursor,
    job_events::{JobEvent, JobEventCursor, JobHistory},
};
use serde::Deserialize;
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

#[derive(Deserialize, Default)]
#[serde(default, deny_unknown_fields)]
pub(super) struct HistoryQuery {
    pub stream_id: Option<String>,
    pub after: Option<String>,
    pub limit: Option<u16>,
}

impl ArtifactStore {
    pub(super) async fn job_history(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        job: &str,
        query: &HistoryQuery,
    ) -> Result<JobHistory, ArtifactError> {
        if !valid_id(owner) || !valid_id(job) {
            return Err(ArtifactError::Invalid);
        }
        let limit = query.limit.unwrap_or(32);
        if !(1..=64).contains(&limit) {
            return Err(ArtifactError::Invalid);
        }
        let requested = match (&query.stream_id, &query.after) {
            (Some(id), Some(seq)) if valid_id(id) => {
                Some((id, parse_cursor(seq).ok_or(ArtifactError::Invalid)?))
            }
            (None, None) => None,
            _ => return Err(ArtifactError::Invalid),
        };
        let mut tx = self.inner.pool.begin().await?;
        authority::scope(&mut tx, actor, owner, false).await?;
        let status=sqlx::query("SELECT * FROM jobs WHERE job_id=$1 AND owner_id=$2 AND submitting_user_id=$3 FOR SHARE")
            .bind(job).bind(owner).bind(&actor.user).fetch_optional(&mut *tx).await?.ok_or(ArtifactError::NotFound)?;
        let stream:Option<(String,i64,i64)>=sqlx::query_as("SELECT stream_id,oldest_seq,next_seq FROM event_streams WHERE owner_id=$1 AND entity_kind='job' AND entity_id=$2 FOR SHARE")
            .bind(owner).bind(job).fetch_optional(&mut *tx).await?;
        let history = match (requested, stream.as_ref()) {
            (Some((id, after)), Some((stream_id, oldest, next)))
                if id == stream_id && after >= oldest - 1 =>
            {
                if after >= *next {
                    return Err(ArtifactError::Invalid);
                }
                let rows=sqlx::query("SELECT event_id,seq,event_type,attempt_id,payload_digest,FLOOR(EXTRACT(EPOCH FROM occurred_at))::bigint AS occurred FROM durable_events WHERE stream_id=$1 AND seq>$2 ORDER BY seq LIMIT $3")
                    .bind(id).bind(after).bind(i64::from(limit)).fetch_all(&mut *tx).await?;
                let available = next - 1 - after;
                if rows.len() as i64 != available.min(i64::from(limit)) {
                    return Err(ArtifactError::Integrity);
                }
                let mut events = Vec::with_capacity(rows.len());
                let mut last = after;
                for row in rows {
                    let sequence: i64 = row.try_get("seq")?;
                    if sequence != last + 1 {
                        return Err(ArtifactError::Integrity);
                    }
                    last = sequence;
                    let occurred_at = OffsetDateTime::from_unix_timestamp(row.try_get("occurred")?)
                        .map_err(|_| ArtifactError::Integrity)?
                        .format(&Rfc3339)
                        .map_err(|_| ArtifactError::Integrity)?;
                    events.push(JobEvent {
                        event_id: row.try_get("event_id")?,
                        seq: last.to_string(),
                        event_type: row.try_get("event_type")?,
                        attempt_id: row.try_get("attempt_id")?,
                        occurred_at,
                        payload_digest: row.try_get("payload_digest")?,
                    });
                }
                JobHistory::Page {
                    job_id: job.to_owned(),
                    cursor: JobEventCursor {
                        stream_id: id.clone(),
                        after: last.to_string(),
                    },
                    events,
                }
            }
            _ => {
                let view = crate::store::job_view(&status).map_err(|_| ArtifactError::Integrity)?;
                let revision = status.try_get::<i64, _>("state_revision")?.to_string();
                let cursor = stream.map(|(stream_id, _, next)| JobEventCursor {
                    stream_id,
                    after: (next - 1).to_string(),
                });
                if requested.is_none() {
                    JobHistory::Snapshot {
                        job: view,
                        job_version: revision,
                        cursor,
                    }
                } else {
                    JobHistory::Reset {
                        job: view,
                        job_version: revision,
                        cursor,
                    }
                }
            }
        };
        authority::finish(tx, actor).await?;
        Ok(history)
    }
}

impl ArtifactStore {
    pub(super) async fn job_attempts(
        &self,
        actor: &ArtifactActor,
        owner: orange_domain::identity::OwnerId<'_>,
        job: orange_domain::identity::JobId<'_>,
    ) -> Result<orange_protocol::job_events::JobAttemptHistory, ArtifactError> {
        use orange_protocol::job_events::{JobAttemptHistory, JobAttemptSummary};
        let mut tx = self.inner.pool.begin().await?;
        inputs::lock_submitted_job(&mut tx, actor, owner, job).await?;
        let rows = sqlx::query(
            "SELECT attempt_id,attempt_number,state,prestart_outcome,
             floor(extract(epoch FROM created_at))::bigint AS offered,
             ceil(extract(epoch FROM retry_after))::bigint AS retry_from
             FROM worker_execution_attempts WHERE job_id=$1 ORDER BY attempt_number LIMIT 4",
        )
        .bind(job.as_str())
        .fetch_all(&mut *tx)
        .await?;
        let mut attempts = Vec::with_capacity(rows.len());
        for (index, row) in rows.into_iter().enumerate() {
            let number = u8::try_from(row.try_get::<i16, _>("attempt_number")?)
                .map_err(|_| ArtifactError::Integrity)?;
            if number > 3 || usize::from(number) != index + 1 {
                return Err(ArtifactError::Integrity);
            }
            let stamp = |value: i64| {
                OffsetDateTime::from_unix_timestamp(value)
                    .ok()
                    .and_then(|time| time.format(&Rfc3339).ok())
                    .ok_or(ArtifactError::Integrity)
            };
            attempts.push(JobAttemptSummary {
                number,
                attempt_id: row.try_get("attempt_id")?,
                state: row.try_get("state")?,
                offered_at: stamp(row.try_get("offered")?)?,
                prestart_outcome: row.try_get("prestart_outcome")?,
                retry_not_before: row
                    .try_get::<Option<i64>, _>("retry_from")?
                    .map(stamp)
                    .transpose()?,
            });
        }
        authority::finish(tx, actor).await?;
        Ok(JobAttemptHistory {
            job_id: job.as_str().to_owned(),
            attempts,
        })
    }
}

impl ArtifactStore {
    pub(super) async fn execution_capacity(
        &self,
        actor: &ArtifactActor,
        owner: orange_domain::identity::OwnerId<'_>,
        job: orange_domain::identity::JobId<'_>,
    ) -> Result<orange_protocol::job_events::JobExecutionCapacity, ArtifactError> {
        use orange_protocol::job_events::{
            CapacityConstraint, DispatchCapacityState as State, JobExecutionCapacity,
        };
        let mut tx = self.inner.pool.begin().await?;
        inputs::lock_submitted_job(&mut tx, actor, owner, job).await?;
        let row=sqlx::query("SELECT j.execution_state,j.settlement_state,u.occupied AS user_occupied,u.slot_limit,
            p.occupied AS payer_occupied,CASE WHEN EXISTS(SELECT FROM organizations WHERE organization_id=j.owner_id)
                THEN least(p.concurrency_limit,10) ELSE p.concurrency_limit END AS payer_limit,
            (SELECT state FROM worker_execution_attempts a WHERE a.job_id=j.job_id AND a.state IN ('offered','started','unknown')) AS allocation
            FROM jobs j JOIN worker_dispatch_subjects u ON u.user_id=j.submitting_user_id JOIN worker_dispatch_owners p ON p.owner_id=j.owner_id
            WHERE j.job_id=$1 AND j.owner_id=$2 AND j.submitting_user_id=$3")
            .bind(job.as_str()).bind(owner.as_str()).bind(&actor.user).fetch_one(&mut *tx).await?;
        let user_occupied = row.try_get::<i64, _>("user_occupied")?;
        let user_limit = u8::try_from(row.try_get::<i16, _>("slot_limit")?)
            .map_err(|_| ArtifactError::Integrity)?;
        let payer_limit = u16::try_from(row.try_get::<i32, _>("payer_limit")?)
            .map_err(|_| ArtifactError::Integrity)?;
        let allocation = match row.try_get::<Option<&str>, _>("allocation")? {
            Some("offered") => State::Offered,
            Some("started") => State::Started,
            Some("unknown") => State::Unknown,
            Some(_) => return Err(ArtifactError::Integrity),
            None if row.try_get::<&str, _>("execution_state")? == "queued"
                && row.try_get::<&str, _>("settlement_state")? == "pending" =>
            {
                State::Pending
            }
            None => State::Inactive,
        };
        let mut blocked_by = Vec::new();
        if allocation == State::Pending {
            if user_occupied >= i64::from(user_limit) {
                blocked_by.push(CapacityConstraint::User);
            }
            if row.try_get::<i64, _>("payer_occupied")? >= i64::from(payer_limit) {
                blocked_by.push(CapacityConstraint::Payer);
            }
        }
        authority::finish(tx, actor).await?;
        Ok(JobExecutionCapacity {
            job_id: job.as_str().to_owned(),
            allocation,
            user_occupied: user_occupied.to_string(),
            user_limit,
            payer_limit,
            blocked_by,
        })
    }
}
