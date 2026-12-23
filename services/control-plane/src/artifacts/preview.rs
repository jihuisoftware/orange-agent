//! Ephemeral previews belong to the existing single output writer. Nothing
//! here writes an object, a durable event, a charge or a completion receipt.
use super::ArtifactStore;
use crate::worker::{DeviceSession, SessionError, WorkerSessionStore, execution, sessions};
use orange_protocol::{
    execution::acknowledge_digest,
    grpc::worker,
    personal_stream::{PREVIEW_LIMIT, Preview},
    valid_id,
};
use sqlx::Row;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

const TTL: Duration = Duration::from_secs(5);
const MAX_ATTEMPTS: usize = 128;
#[derive(Default)]
pub(super) struct Buffer {
    entries: Mutex<HashMap<String, Entry>>,
}
struct Entry {
    session: String,
    sequence: u64,
    text: String,
    updated: Instant,
}
impl Buffer {
    pub(super) fn get(&self, attempt: &str, session: &str) -> Option<Preview> {
        let entries = self.entries.lock().ok()?;
        let entry = entries.get(attempt)?;
        (entry.session == session && entry.updated.elapsed() < TTL).then(|| Preview {
            sequence: entry.sequence.to_string(),
            text: entry.text.clone(),
        })
    }
    fn put(
        self: &Arc<Self>,
        attempt: &str,
        session: &str,
        sequence: u64,
        text: String,
    ) -> Result<(), SessionError> {
        if sequence == 0
            || text.is_empty()
            || sequence > text.len() as u64
            || text.len() > PREVIEW_LIMIT
        {
            return Err(SessionError::Invalid);
        }
        let mut entries = self.entries.lock().map_err(|_| SessionError::Stale)?;
        if let Some(old) = entries.get_mut(attempt) {
            if session != old.session {
                return Err(SessionError::Stale);
            }
            if sequence == old.sequence && text == old.text {
                return Ok(());
            }
            if sequence <= old.sequence
                || text.len() <= old.text.len()
                || !text.starts_with(&old.text)
            {
                return Err(SessionError::Stale);
            }
            if old.updated.elapsed() < Duration::from_millis(75) {
                return Err(SessionError::Invalid);
            }
            old.text = text;
            old.sequence = sequence;
            old.updated = Instant::now();
            return Ok(());
        }
        if entries.len() >= MAX_ATTEMPTS || sequence != 1 {
            return Err(SessionError::Stale);
        }
        entries.insert(
            attempt.into(),
            Entry {
                session: session.into(),
                sequence,
                text,
                updated: Instant::now(),
            },
        );
        // A single expirer per attempt. It never owns the store or a text copy.
        let weak = Arc::downgrade(self);
        let id = attempt.to_owned();
        tokio::spawn(async move {
            let mut delay = TTL;
            loop {
                tokio::time::sleep(delay).await;
                let Some(buffer) = weak.upgrade() else {
                    return;
                };
                let Ok(mut entries) = buffer.entries.lock() else {
                    return;
                };
                let Some(entry) = entries.get(&id) else {
                    return;
                };
                delay = TTL.saturating_sub(entry.updated.elapsed());
                if delay.is_zero() {
                    entries.remove(&id);
                    return;
                }
            }
        });
        Ok(())
    }
}

impl ArtifactStore {
    pub(crate) async fn publish_preview(
        &self,
        sessions: &WorkerSessionStore,
        s: &DeviceSession,
        frame: worker::TextPreviewRequest,
    ) -> Result<worker::TextPreviewAck, SessionError> {
        let probe = frame.sequence == 0;
        if frame.version != 1
            || frame.session_id != s.session_id
            || s.output_version != 1
            || s.renewal_version != 1
            || !valid_id(&frame.supervisor_instance_id)
            || probe != frame.text.is_empty()
            || frame.text.len() > PREVIEW_LIMIT
            || frame.sequence > frame.text.len() as u64
        {
            return Err(SessionError::Invalid);
        }
        let ack = frame.accepted.as_ref().ok_or(SessionError::Invalid)?;
        let lease = ack.lease.as_ref().ok_or(SessionError::Invalid)?;
        if ack.result != worker::AckResult::Accepted as i32
            || ack.transient_capacity
            || lease.connection_epoch != s.connection_epoch as u64
        {
            return Err(SessionError::Invalid);
        }
        let mut tx = self.inner.pool.begin().await?;
        // A preview is disposable. Never hold the provider and session rows
        // for a whole RPC while waiting behind a job update.
        sqlx::query("SET LOCAL lock_timeout='60ms'")
            .execute(&mut *tx)
            .await?;
        sessions.authorize_in(&mut tx, s).await?;
        let row=sqlx::query("SELECT a.* FROM worker_execution_attempts a
            JOIN jobs j ON j.job_id=a.job_id
            JOIN personal_text_approvals p ON p.job_id=j.job_id AND p.quote_id=j.quote_id
            JOIN users u ON u.user_id=j.submitting_user_id AND u.personal_owner_id=j.owner_id AND u.active
            JOIN nodes n ON n.node_id=a.node_id AND n.policy_generation=a.policy_generation AND n.state='online'
            WHERE a.command_id=$1 AND a.job_id=$2 AND a.node_id=$3 AND a.session_id=$4
            AND a.connection_epoch=$5 AND a.attempt_id=$6 AND a.state='started'
            AND a.lease_expires_at>clock_timestamp() AND j.execution_state='running'
            AND (a.supervisor_instance_id=$7 OR ($8 AND a.supervisor_instance_id IS NULL))")
            .persistent(false).bind(&ack.command_id).bind(&lease.job_id).bind(&s.node_id).bind(&s.session_id)
            .bind(s.connection_epoch).bind(&lease.attempt_id).bind(&frame.supervisor_instance_id).bind(probe)
            .fetch_optional(&mut *tx).await?.ok_or(SessionError::Stale)?;
        let assignment = execution::decode(&row)?;
        if row
            .try_get::<Option<String>, _>("ack_digest")?
            .ok_or(SessionError::Stale)?
            != acknowledge_digest(ack, &assignment).ok_or(SessionError::Invalid)?
            || execution::job_authority(&mut tx, &lease.job_id).await? != "running"
        {
            return Err(SessionError::Stale);
        }
        execution::eligible_plan(&mut tx, &lease.job_id, s).await?;
        let input = super::inputs::check_input_in(&mut tx, &lease.job_id)
            .await
            .map_err(|_| SessionError::Stale)?
            .ok_or(SessionError::Stale)?;
        if assignment.input_artifacts.as_slice() != [input]
            || assignment.transcription_input.is_some()
        {
            return Err(SessionError::Stale);
        }
        sqlx::query("SELECT 1 FROM worker_execution_attempts a JOIN nodes n USING(node_id)
            WHERE a.attempt_id=$1 AND a.session_id=$2 AND a.state='started' AND a.lease_expires_at>clock_timestamp()
            AND n.policy_generation=a.policy_generation AND n.state='online' FOR SHARE OF a,n")
            .bind(&lease.attempt_id).bind(&s.session_id).fetch_optional(&mut *tx).await?.ok_or(SessionError::Stale)?;
        sessions::finish(tx, s).await?;
        if !probe {
            self.inner.previews.put(
                &lease.attempt_id,
                &s.session_id,
                frame.sequence,
                frame.text,
            )?;
        }
        Ok(worker::TextPreviewAck {
            version: 1,
            attempt_id: lease.attempt_id.clone(),
            sequence: frame.sequence,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn full_prefix_is_attempt_scoped_monotonic_and_expires() {
        let buffer = Arc::new(Buffer::default());
        assert!(buffer.put("a", "s", 2, "ab".into()).is_err());
        buffer.put("a", "s", 1, "橙".into()).expect("first");
        assert!(buffer.get("a", "new").is_none() && buffer.get("b", "s").is_none());
        buffer.put("a", "s", 1, "橙".into()).expect("duplicate");
        assert!(buffer.put("a", "s", 1, "changed".into()).is_err());
        assert!(buffer.put("a", "s", 2, "橙X".into()).is_err());
        {
            let mut entries = buffer.entries.lock().expect("buffer");
            entries.get_mut("a").expect("row").updated -= Duration::from_millis(100);
        }
        assert!(buffer.put("a", "s", 2, "other".into()).is_err());
        buffer.put("a", "s", 2, "橙子".into()).expect("extended");
        assert_eq!(buffer.get("a", "s").expect("latest").text, "橙子");
        assert!(buffer.put("a", "s", 1, "橙".into()).is_err());
        assert!(
            buffer
                .put("b", "s", 1, "b".repeat(PREVIEW_LIMIT + 1))
                .is_err()
        );
        buffer
            .entries
            .lock()
            .expect("entries")
            .get_mut("a")
            .expect("entry")
            .updated -= TTL;
        assert!(buffer.get("a", "s").is_none());
    }
}
