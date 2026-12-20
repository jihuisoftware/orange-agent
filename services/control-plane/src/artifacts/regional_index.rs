//! Optional public directory replicas. No private grants, principals, routes,
//! credentials, budgets or live capacity are materialized in these databases.
use super::{ArtifactActor, ArtifactError, ArtifactStore, PgPool, Tx, authority};
use ArtifactError::{NotReady, Unavailable};
use futures_util::future::{join_all, try_join_all};
use std::{collections::BTreeMap, time::Duration};
use tokio::time::timeout;

pub(super) struct Indexes(BTreeMap<String, PgPool>);

#[cfg(unix)]
impl Indexes {
    fn load(path: &std::path::Path) -> Result<Self, ArtifactError> {
        use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};
        #[derive(serde::Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Endpoint {
            region: String,
            address: std::net::IpAddr,
            port: u16,
            database: String,
            username: String,
            password: String,
        }
        let file = crate::connector_file::read_private_limited(path, 16384)
            .map_err(|_| ArtifactError::Invalid)?;
        let endpoints: Vec<Endpoint> =
            serde_json::from_slice(&file).map_err(|_| ArtifactError::Invalid)?;
        let mut pools = BTreeMap::new();
        if endpoints.len() != 4 {
            return Err(ArtifactError::Invalid);
        }
        for e in endpoints {
            if !matches!(e.region.as_str(), "cn" | "hk" | "jp" | "us")
                || pools.contains_key(&e.region)
                || !e.address.is_loopback()
                || e.port == 0
                || !e
                    .database
                    .starts_with(&format!("orange_index_{}_", e.region))
                || e.database.len() > 63
                || !e
                    .database
                    .bytes()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
                || e.username.is_empty()
                || e.password.is_empty()
                || e.username.contains('\0')
                || e.password.contains('\0')
            {
                return Err(ArtifactError::Invalid);
            }
            let options = PgConnectOptions::new_without_pgpass()
                .host(&e.address.to_string())
                .port(e.port)
                .database(&e.database)
                .username(&e.username)
                .password(&e.password)
                .ssl_mode(PgSslMode::Disable)
                .options([
                    ("statement_timeout", "1500"),
                    ("lock_timeout", "750"),
                    ("search_path", "pg_catalog"),
                ]);
            let pool = PgPoolOptions::new()
                .max_connections(6)
                .acquire_timeout(Duration::from_secs(1))
                .connect_lazy_with(options);
            pools.insert(e.region, pool);
        }
        Ok(Self(pools))
    }
}

type Head = (String, i64, String);
type Page = (String, i64, String, Vec<String>);
pub(super) struct Pages(BTreeMap<String, Page>);

impl ArtifactStore {
    pub fn configure_regional_indexes(&self, path: &std::path::Path) -> Result<(), ArtifactError> {
        #[cfg(unix)]
        {
            if self.inner.meter.is_none() {
                return Err(ArtifactError::PricingUnavailable);
            }
            self.inner
                .regional
                .set(Indexes::load(path)?)
                .map_err(|_| ArtifactError::Conflict)
        }
        #[cfg(not(unix))]
        {
            let _ = path;
            Err(Unavailable)
        }
    }

    /// Each shard commits independently. A stalled peer must not starve the rest.
    pub async fn refresh_regional_indexes(&self) -> Result<(), ArtifactError> {
        let indexes = self.inner.regional.get().ok_or(Unavailable)?;
        let work = indexes.0.iter().map(|(region, db)| {
            timeout(
                Duration::from_secs(4),
                refresh(&self.inner.pool, db, region),
            )
        });
        for result in join_all(work).await {
            result.map_err(|_| Unavailable)??;
        }
        Ok(())
    }

    pub(super) async fn public_pages(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        regions: &[String],
        limit: i64,
    ) -> Result<Option<Pages>, ArtifactError> {
        let Some(indexes) = self.inner.regional.get() else {
            return Ok(None);
        };
        // Never keep a session/authorization lock while waiting for a replica.
        let mut tx = self.inner.pool.begin().await?;
        authority::scope(&mut tx, actor, owner, false).await?;
        authority::finish(tx, actor).await?;
        let meter = self
            .inner
            .meter
            .as_ref()
            .ok_or(ArtifactError::PricingUnavailable)?;
        let digest = &meter.descriptor().model_sha256;
        let reads = regions.iter().map(|region| async move {
            let db = indexes.0.get(region).ok_or(Unavailable)?;
            let page: Page = sqlx::query_as(
                "SELECT stream::text,revision,tip::text,ARRAY(
                    SELECT origin::text FROM orange_index.postings
                    WHERE (model IS NULL OR model=$2) AND (ceiling IS NULL OR ceiling>=$3)
                    ORDER BY origin LIMIT 4097)
                 FROM orange_index.cursor_state WHERE region=$1 AND refreshed_at BETWEEN
                    statement_timestamp()-interval '45 seconds' AND statement_timestamp()",
            )
            .bind(region)
            .bind(digest)
            .bind(limit)
            .fetch_optional(db)
            .await
            .map_err(|_| Unavailable)?
            .ok_or(NotReady)?;
            if page.3.len() > 4096 {
                return Err(Unavailable);
            }
            Ok::<_, ArtifactError>((region.clone(), page))
        });
        let pages = timeout(Duration::from_secs(2), try_join_all(reads))
            .await
            .map_err(|_| Unavailable)??;
        Ok(Some(Pages(pages.into_iter().collect())))
    }
}

impl Pages {
    /// Lock the authoritative heads until the live offer query finishes.
    pub(super) async fn verify(
        mut self,
        tx: &mut Tx<'_>,
        regions: &[String],
    ) -> Result<Vec<String>, ArtifactError> {
        let heads: Vec<(String, String, i64, String)> = sqlx::query_as(
            "SELECT region_id,stream::text,revision,tip::text FROM personal_public_heads
             WHERE region_id=ANY($1::text[]) ORDER BY region_id FOR SHARE NOWAIT",
        )
        .bind(regions)
        .fetch_all(&mut **tx)
        .await
        .map_err(|_| Unavailable)?;
        if heads.len() != regions.len() {
            return Err(NotReady);
        }
        let mut ids = Vec::new();
        for (region, stream, revision, tip) in heads {
            let (s, r, t, mut page) = self.0.remove(&region).ok_or(NotReady)?;
            if s != stream || r != revision || t != tip {
                return Err(NotReady);
            }
            ids.append(&mut page);
        }
        Ok(ids)
    }
}

async fn cursor(db: &PgPool, region: &str, stream: &str) -> Result<Head, ArtifactError> {
    let mut tx = db.begin().await?;
    let installed: bool =
        sqlx::query_scalar("SELECT to_regclass('orange_index.cursor_state') IS NOT NULL")
            .fetch_one(&mut *tx)
            .await?;
    if !installed {
        sqlx::query("SELECT pg_advisory_xact_lock(181530149)")
            .execute(&mut *tx)
            .await?;
        let empty: bool = sqlx::query_scalar(
            "SELECT starts_with(current_database(),'orange_index_'||$1||'_') AND NOT EXISTS(
             SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
             WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema')",
        )
        .bind(region)
        .fetch_one(&mut *tx)
        .await?;
        if !empty {
            return Err(Unavailable);
        }
        for stmt in [
            "CREATE SCHEMA orange_index",
            "CREATE TABLE orange_index.cursor_state (
                singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton), region text NOT NULL,
                stream uuid NOT NULL, revision bigint NOT NULL CHECK(revision>=0), tip uuid NOT NULL,
                refreshed_at timestamptz)",
            "CREATE TABLE orange_index.postings (origin uuid PRIMARY KEY, model text, ceiling bigint, ends timestamptz NOT NULL)",
            "CREATE INDEX posting_capacity ON orange_index.postings(model,ceiling)"
        ] {
            sqlx::query(stmt).execute(&mut *tx).await?;
        }
        sqlx::query(
            "INSERT INTO orange_index.cursor_state(region,stream,revision,tip)
            VALUES ($1,$2::text::uuid,0,$2::text::uuid)",
        )
        .bind(region)
        .bind(stream)
        .execute(&mut *tx)
        .await?;
    }
    let head: Head = sqlx::query_as(
        "SELECT stream::text,revision,tip::text FROM orange_index.cursor_state WHERE region=$1",
    )
    .bind(region)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(NotReady)?;
    if head.0 != stream {
        return Err(NotReady);
    }
    tx.commit().await?;
    Ok(head)
}

async fn refresh(primary: &PgPool, db: &PgPool, region: &str) -> Result<(), ArtifactError> {
    let stream: String =
        sqlx::query_scalar("SELECT stream::text FROM personal_public_heads WHERE region_id=$1")
            .bind(region)
            .fetch_one(primary)
            .await?;
    let (_, revision, tip) = cursor(db, region, &stream).await?;
    // One MVCC snapshot. Reject an old writer backup or a forked history.
    // Collapse multiple changes for the same posting to its current state.
    let (next,last,count,delta):(i64,String,i64,serde_json::Value)=sqlx::query_as(
        "WITH batch AS (
            SELECT revision,tip,listing_id FROM personal_public_events
             WHERE region_id=$1 AND revision>$3 ORDER BY revision LIMIT 256
         ), changes AS (
            SELECT l.listing_id AS origin,r.model_sha256 AS model,p.output_limit AS ceiling,l.ends,
                   l.stopped IS NULL AND n.region_id=$1 AND n.owner_id=l.provider AND n.environment='dev'
                   AND l.ends>statement_timestamp() AS visible
              FROM personal_listings l JOIN nodes n USING(node_id)
              LEFT JOIN text_prices p ON p.price_version=l.price_pin
              LEFT JOIN reviewed_execution_profiles r ON r.execution_profile_id=p.execution_profile_id
             WHERE l.listing_id IN (SELECT listing_id FROM batch)
         )
         SELECT least(h.revision,$3::bigint+256),coalesce((SELECT tip FROM batch ORDER BY revision DESC LIMIT 1),$4::text::uuid)::text,
                (SELECT count(*) FROM batch),coalesce((SELECT jsonb_agg(changes) FROM changes),'[]'::jsonb)
         FROM personal_public_heads h WHERE region_id=$1 AND stream=$2::text::uuid AND revision>=$3 AND
           ($4::text::uuid=CASE WHEN $3=0 THEN h.stream ELSE
             (SELECT tip FROM personal_public_events WHERE region_id=$1 AND revision=$3) END)")
         .bind(region).bind(&stream).bind(revision).bind(&tip).fetch_optional(primary).await?.ok_or(NotReady)?;
    if next - revision != count {
        return Err(NotReady);
    }
    // CAS and delta are atomic. Never rewind after a slow or timed-out refresh.
    let mut tx = db.begin().await?;
    let updated=sqlx::query("UPDATE orange_index.cursor_state SET revision=$5,tip=$6::text::uuid,refreshed_at=clock_timestamp()
        WHERE region=$1 AND stream=$2::text::uuid AND revision=$3 AND tip=$4::text::uuid")
        .bind(region).bind(&stream).bind(revision).bind(&tip).bind(next).bind(last).execute(&mut *tx).await?;
    if updated.rows_affected() != 1 {
        return Err(NotReady);
    }
    sqlx::query("DELETE FROM orange_index.postings WHERE ends<=statement_timestamp() OR origin IN (
           SELECT origin FROM jsonb_to_recordset($1) AS d(origin uuid,visible boolean) WHERE NOT visible)")
        .bind(&delta).execute(&mut *tx).await?;
    sqlx::query("INSERT INTO orange_index.postings SELECT origin,model,ceiling,ends
          FROM jsonb_to_recordset($1) AS d(origin uuid,model text,ceiling bigint,ends timestamptz,visible boolean)
          WHERE visible ON CONFLICT(origin) DO UPDATE SET model=excluded.model,ceiling=excluded.ceiling,ends=excluded.ends")
        .bind(delta).execute(&mut *tx).await?;
    tx.commit().await?;
    Ok(())
}
