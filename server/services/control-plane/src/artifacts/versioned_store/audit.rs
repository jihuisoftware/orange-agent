//! Offline inspection of one registered versioned root. Use a read-only
//! provider identity and never authorize or sign a URL for the operator.
use super::*;

impl ArtifactStore {
    pub async fn audit_personal_s3(
        pool: PgPool,
        config: &Path,
    ) -> Result<(String, i64), ArtifactError> {
        let mut tx = pool.begin().await?;
        sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .execute(&mut *tx)
            .await?;
        let permitted:bool=sqlx::query_scalar(
            "SELECT current_database() ~ '^orange_trial_[a-z0-9_]{1,48}$'
              AND EXISTS(SELECT FROM pg_database WHERE datname=current_database() AND pg_get_userbyid(datdba)=current_user)
              AND EXISTS(SELECT FROM personal_trial WHERE paused)
              AND public.personal_move_blocker() IS NULL
              AND NOT EXISTS(SELECT FROM artifact_transfers WHERE state IN ('writing','purging'))")
            .fetch_one(&mut *tx).await?;
        if !permitted {
            return Err(ArtifactError::Forbidden);
        }
        let roots: Vec<String> = sqlx::query_scalar(
            "SELECT root_id FROM artifact_capacity JOIN artifact_s3_bindings USING(root_id)
             WHERE provider_version IS NOT NULL",
        )
        .fetch_all(&mut *tx)
        .await?;
        let backend = VersionedStore::open(pool, config, false, Some(&roots)).await?;
        let exclusive: bool =
            sqlx::query_scalar("SELECT pg_try_advisory_xact_lock(hashtextextended($1,88))")
                .bind(&backend.root_id)
                .fetch_one(&mut *tx)
                .await?;
        if !exclusive {
            return Err(ArtifactError::Busy);
        }
        let expected: i64 = sqlx::query_scalar(
            "SELECT count(*) FROM artifacts WHERE root_id=$1 AND state='available'",
        )
        .bind(&backend.root_id)
        .fetch_one(&mut *tx)
        .await?;
        let mut checked = 0_i64;
        let mut after = String::new();
        while checked < expected {
            let batch=sqlx::query(
                "SELECT a.artifact_id,a.sha256,a.size_bytes,t.published_key,v.provider_version
                 FROM artifacts a JOIN artifact_transfers t
                   ON t.transfer_id=a.published_transfer_id AND t.artifact_id=a.artifact_id
                 JOIN artifact_s3_versions v ON v.root_id=a.root_id AND v.storage_key=t.published_key
                 WHERE a.root_id=$1 AND a.state='available' AND a.artifact_id COLLATE \"C\">$2
                   AND t.state='attached' AND NOT t.published_deleted
                   AND NOT EXISTS(SELECT FROM artifact_tombstones d WHERE d.artifact_id=a.artifact_id)
                   AND NOT EXISTS(SELECT FROM artifact_restore_suppressions s
                           WHERE s.artifact_id=a.artifact_id OR s.version_id=a.version_id)
                 ORDER BY a.artifact_id COLLATE \"C\" LIMIT 128")
                .bind(&backend.root_id).bind(&after).fetch_all(&mut *tx).await?;
            if batch.is_empty() {
                return Err(ArtifactError::Integrity);
            }
            for row in batch {
                after = row.try_get("artifact_id")?;
                let key: &str = row.try_get("published_key")?;
                let version: &str = row.try_get("provider_version")?;
                let size = u64::try_from(row.try_get::<i64, _>("size_bytes")?)
                    .map_err(|_| ArtifactError::Integrity)?;
                if !safe_version(version)
                    || size > 104857600
                    || backend.checked_version(key, size).await? != version
                {
                    return Err(ArtifactError::Integrity);
                }
                let reader = backend.op.reader_with(key).version(version).await?;
                let mut hash = Sha256::new();
                let mut offset = 0;
                while offset < size {
                    let end = (offset + 1024 * 1024).min(size);
                    let bytes = reader.read(offset..end).await?;
                    if bytes.len() as u64 != end - offset {
                        return Err(ArtifactError::Integrity);
                    }
                    for part in bytes {
                        hash.update(&part);
                    }
                    offset = end;
                }
                if hex::encode(hash.finalize()) != row.try_get::<&str, _>("sha256")? {
                    return Err(ArtifactError::Integrity);
                }
                checked += 1;
            }
        }
        if checked != expected {
            return Err(ArtifactError::Integrity);
        }
        backend.marker.verify(&backend.op).await?;
        tx.commit().await?;
        Ok((backend.root_id, checked))
    }
}
