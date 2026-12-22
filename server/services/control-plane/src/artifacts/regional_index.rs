//! Optional public directory replicas. No private grants, principals, routes,
//! credentials, budgets or live capacity are materialized in these databases.
use super::{ArtifactActor, ArtifactError, ArtifactStore, PgPool, Tx, authority};
use crate::telemetry::MetricsEndpoint;
use ArtifactError::{NotReady, Unavailable};
use futures_util::future::{join_all, try_join_all};
use opentelemetry::{
    KeyValue,
    metrics::{Counter, Gauge, Meter},
};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::{
    sync::{OnceCell, watch},
    time::timeout,
};

pub(super) struct Indexes(BTreeMap<String, Shard>);

struct SyncStats {
    ready: Gauge<u64>,
    last_sync: Gauge<u64>,
    remaining: Gauge<u64>,
    failures: Counter<u64>,
    wait_timeouts: Counter<u64>,
    shared_reads: Counter<u64>,
    read_failures: Counter<u64>,
    pool_timeouts: Counter<u64>,
    read_deadlines: Counter<u64>,
    labels: [KeyValue; 1],
}

impl SyncStats {
    // Only the four validated configuration keys can appear as labels.
    fn new(meter: &Meter, region: &str) -> Self {
        let stats = Self {
            ready: meter
                .u64_gauge("orange.personal.index.ready")
                .with_description("Last refresh reached the observed writer head")
                .build(),
            last_sync: meter
                .u64_gauge("orange.personal.index.last.sync.seconds")
                .with_description("Unix timestamp of the last committed index refresh")
                .build(),
            remaining: meter
                .u64_gauge("orange.personal.index.remaining")
                .with_description(
                    "Events behind the observed writer head at the last successful commit",
                )
                .build(),
            failures: meter
                .u64_counter("orange.personal.index.failures")
                .with_description("Failed or timed out refreshes")
                .build(),
            wait_timeouts: meter
                .u64_counter("orange.personal.index.wait.timeouts")
                .with_description("Searches whose wait for a committed revision timed out")
                .build(),
            shared_reads: meter
                .u64_counter("orange.personal.index.shared.reads")
                .build(),
            read_failures: meter
                .u64_counter("orange.personal.index.read.failures")
                .build(),
            pool_timeouts: meter
                .u64_counter("orange.personal.index.pool.timeouts")
                .build(),
            read_deadlines: meter
                .u64_counter("orange.personal.index.read.deadlines")
                .build(),
            labels: [KeyValue::new("region", region.to_owned())],
        };
        stats.ready.record(0, &stats.labels);
        stats
    }

    fn committed(&self, next: i64, head: i64) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default();
        self.last_sync.record(now.as_secs(), &self.labels);
        self.remaining.record((head - next) as u64, &self.labels);
        self.ready.record(u64::from(next == head), &self.labels);
    }
}

// Keep at most one joinable in-flight statement per region. The weak
// reference cannot retain a result and completed reads are never reused.
// Buyer-specific filtering, pricing and authorization always happen separately.
type Read = OnceCell<Result<Option<Page>, ()>>;
struct InFlight {
    revision: i64,
    model: String,
    limit: i64,
    read: Weak<Read>,
}

#[derive(Default)]
struct Reads(Mutex<Option<InFlight>>);

impl Reads {
    fn join(
        &self,
        revision: i64,
        model: &str,
        limit: i64,
    ) -> Result<(Arc<Read>, bool), ArtifactError> {
        let mut slot = self.0.lock().map_err(|_| Unavailable)?;
        if let Some(current) = slot.as_ref()
            && current.revision == revision
            && current.model == model
            && current.limit == limit
            && let Some(read) = current.read.upgrade()
            && !read.initialized()
        {
            return Ok((read, true));
        }
        let read = Arc::new(OnceCell::new());
        *slot = Some(InFlight {
            revision,
            model: model.to_owned(),
            limit,
            read: Arc::downgrade(&read),
        });
        Ok((read, false))
    }
}

struct Shard {
    reads: Reads,
    stats: Option<SyncStats>,
    db: PgPool,
    // These are hints only. Every search still reads the shard and validates
    // its stream, revision and branch tip under the authoritative head locks.
    wanted: watch::Sender<i64>,
    applied: watch::Sender<Option<i64>>,
}

impl Shard {
    async fn read(
        &self,
        region: &str,
        revision: i64,
        digest: &str,
        limit: i64,
        now: f64,
    ) -> Result<Page, ArtifactError> {
        let (cell, shared) = self.reads.join(revision, digest, limit)?;
        if shared && let Some(stats) = &self.stats {
            stats.shared_reads.add(1, &stats.labels);
        }
        // A cancelled initializer may be replaced by another waiting reader.
        // Only this anonymous SELECT can be retried by OnceCell.
        const READ_SQL:&str="SELECT stream::text,revision,tip::text,ARRAY(
                    SELECT origin::text FROM orange_index.postings
                    WHERE ends>to_timestamp($4) AND (model IS NULL OR model=$2) AND (ceiling IS NULL OR ceiling>=$3)
                    ORDER BY origin LIMIT 4097)
                 FROM orange_index.cursor_state WHERE region=$1 AND refreshed_at BETWEEN
                    statement_timestamp()-interval '45 seconds' AND statement_timestamp()";
        let page = cell
            .get_or_init(|| async {
                sqlx::query_as(READ_SQL)
                    .bind(region)
                    .bind(digest)
                    .bind(limit)
                    .bind(now)
                    .fetch_optional(&self.db)
                    .await
                    .map_err(|error| {
                        if let Some(stats) = &self.stats {
                            if matches!(error, sqlx::Error::PoolTimedOut) {
                                stats.pool_timeouts.add(1, &stats.labels);
                            } else {
                                stats.read_failures.add(1, &stats.labels);
                            }
                        }
                    })
            })
            .await;
        match page {
            Ok(Some(row)) if row.3.len() <= 4096 => Ok(row.clone()),
            Ok(None) => Err(NotReady),
            _ => Err(Unavailable),
        }
    }

    async fn wait_for_revision(&self, revision: i64) {
        // No synchronizer (e.g. an offline inspection) means no waiting.
        if self.wanted.receiver_count() == 0 {
            return;
        }
        let mut seen = self.applied.subscribe();
        if *seen.borrow() >= Some(revision) {
            return;
        }
        // Coalesce concurrent readers. No search owns a synchronization task,
        // holds a primary transaction while waiting, or writes to a replica.
        self.wanted.send_if_modified(|last| {
            if revision <= *last {
                return false;
            }
            *last = revision;
            true
        });
        if timeout(
            Duration::from_millis(650),
            seen.wait_for(|r| *r >= Some(revision)),
        )
        .await
        .is_err()
            && let Some(stats) = &self.stats
        {
            stats.wait_timeouts.add(1, &stats.labels);
        }
    }

    async fn follow(&self, primary: &PgPool, region: &str, mut stop: watch::Receiver<bool>) {
        let mut wake = self.wanted.subscribe();
        let mut clock = tokio::time::interval(Duration::from_secs(3));
        clock.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut failed = false;
        loop {
            tokio::select! {
                biased;
                _ = stop.changed() => break,
                _ = clock.tick() => {},
                _ = wake.changed(), if !failed => {},
            }
            if *stop.borrow() {
                break;
            }
            wake.borrow_and_update();
            // Each region progresses independently. Drain a bounded burst
            // without waiting for another heartbeat between 256-event batches.
            for _ in 0..16 {
                if *stop.borrow() {
                    return;
                }
                match timeout(Duration::from_secs(4), refresh(primary, &self.db, region)).await {
                    Ok(Ok((next, head))) => {
                        if let Some(stats) = &self.stats {
                            stats.committed(next, head);
                        }
                        self.applied.send_replace(Some(next));
                        if failed {
                            eprintln!("Regional index {region} resumed synchronization");
                        }
                        failed = false;
                        if next == head {
                            break;
                        }
                        tokio::task::yield_now().await;
                    }
                    _ => {
                        if let Some(stats) = &self.stats {
                            stats.ready.record(0, &stats.labels);
                            stats.failures.add(1, &stats.labels);
                        }
                        self.applied.send_replace(None);
                        if !failed {
                            eprintln!(
                                "Regional index {region} refresh failed; retrying on heartbeat"
                            );
                        }
                        failed = true;
                        break;
                    }
                }
            }
        }
        self.applied.send_replace(None);
    }
}

#[cfg(unix)]
impl Indexes {
    fn load(
        path: &std::path::Path,
        metrics: Option<&MetricsEndpoint>,
    ) -> Result<Self, ArtifactError> {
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
        let meter = metrics.map(MetricsEndpoint::personal_index_meter);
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
            let stats = meter.as_ref().map(|meter| SyncStats::new(meter, &e.region));
            pools.insert(
                e.region,
                Shard {
                    reads: Reads::default(),
                    stats,
                    db: pool,
                    wanted: watch::channel(-1).0,
                    applied: watch::channel(None).0,
                },
            );
        }
        Ok(Self(pools))
    }
}

type Head = (String, i64, String);
type Page = (String, i64, String, Vec<String>);
pub(super) struct Pages(BTreeMap<String, Page>);

impl ArtifactStore {
    pub fn configure_regional_indexes(
        &self,
        path: &std::path::Path,
        metrics: Option<&MetricsEndpoint>,
    ) -> Result<(), ArtifactError> {
        #[cfg(unix)]
        {
            if self.inner.meter.is_none() {
                return Err(ArtifactError::PricingUnavailable);
            }
            self.inner
                .regional
                .set(Indexes::load(path, metrics)?)
                .map_err(|_| ArtifactError::Conflict)
        }
        #[cfg(not(unix))]
        {
            let _ = (path, metrics);
            Err(Unavailable)
        }
    }

    pub async fn maintain_regional_indexes(&self, stop: watch::Receiver<bool>) {
        if let Some(indexes) = self.inner.regional.get() {
            join_all(
                indexes
                    .0
                    .iter()
                    .map(|(region, shard)| shard.follow(&self.inner.pool, region, stop.clone())),
            )
            .await;
        }
    }

    /// Each shard commits independently. A stalled peer must not starve the rest.
    pub async fn refresh_regional_indexes(&self) -> Result<(), ArtifactError> {
        let indexes = self.inner.regional.get().ok_or(Unavailable)?;
        let work = indexes.0.iter().map(|(region, db)| {
            timeout(
                Duration::from_secs(4),
                refresh(&self.inner.pool, &db.db, region),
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
        let targets: Vec<(String, i64, f64)> = sqlx::query_as(
            "SELECT region_id,revision,extract(epoch FROM statement_timestamp())::float8
               FROM personal_public_heads WHERE region_id=ANY($1::text[])",
        )
        .bind(regions)
        .fetch_all(&mut *tx)
        .await?;
        authority::finish(tx, actor).await?;
        if targets.len() != regions.len() {
            return Err(NotReady);
        }
        let meter = self
            .inner
            .meter
            .as_ref()
            .ok_or(ArtifactError::PricingUnavailable)?;
        let digest = &meter.descriptor().model_sha256;
        let reads = targets.iter().map(|(region, revision, now)| async move {
            let shard = indexes.0.get(region).ok_or(Unavailable)?;
            let page = timeout(Duration::from_secs(2), async {
                shard.wait_for_revision(*revision).await;
                shard.read(region, *revision, digest, limit, *now).await
            })
            .await
            .map_err(|_| {
                if let Some(stats) = &shard.stats {
                    stats.read_deadlines.add(1, &stats.labels);
                }
                Unavailable
            })??;
            Ok::<_, ArtifactError>((region.clone(), page))
        });
        let pages = try_join_all(reads).await?;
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

async fn refresh(primary: &PgPool, db: &PgPool, region: &str) -> Result<(i64, i64), ArtifactError> {
    let stream: String =
        sqlx::query_scalar("SELECT stream::text FROM personal_public_heads WHERE region_id=$1")
            .bind(region)
            .fetch_one(primary)
            .await?;
    let (_, revision, tip) = cursor(db, region, &stream).await?;
    // One MVCC snapshot. Reject an old writer backup or a forked history.
    // Collapse multiple changes for the same posting to its current state.
    let (head,now,next,last,count,delta):(i64,f64,i64,String,i64,serde_json::Value)=sqlx::query_as(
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
         SELECT h.revision,extract(epoch FROM statement_timestamp())::float8,least(h.revision,$3::bigint+256),coalesce((SELECT tip FROM batch ORDER BY revision DESC LIMIT 1),$4::text::uuid)::text,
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
    // Expiration is defined on the writer, not on a replica's wall clock.
    sqlx::query("DELETE FROM orange_index.postings WHERE ends<=to_timestamp($2) OR origin IN (
           SELECT origin FROM jsonb_to_recordset($1) AS d(origin uuid,visible boolean) WHERE NOT visible)")
        .bind(&delta).bind(now).execute(&mut *tx).await?;
    sqlx::query("INSERT INTO orange_index.postings SELECT origin,model,ceiling,ends
          FROM jsonb_to_recordset($1) AS d(origin uuid,model text,ceiling bigint,ends timestamptz,visible boolean)
          WHERE visible ON CONFLICT(origin) DO UPDATE SET model=excluded.model,ceiling=excluded.ceiling,ends=excluded.ends")
        .bind(delta).execute(&mut *tx).await?;
    tx.commit().await?;
    Ok((next, head))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_concurrent_identical_public_reads_can_join() {
        let reads = Reads::default();
        let (a, shared) = reads.join(2, "model", 32).unwrap();
        assert!(!shared);
        let (b, shared) = reads.join(2, "model", 32).unwrap();
        assert!(shared && Arc::ptr_eq(&a, &b));
        a.set(Ok(None)).unwrap();
        assert!(!reads.join(2, "model", 32).unwrap().1);
        for (revision, model, limit) in [(3, "model", 32), (2, "other", 32), (2, "model", 64)] {
            let (first, _) = reads.join(2, "model", 32).unwrap();
            let (second, shared) = reads.join(revision, model, limit).unwrap();
            assert!(!shared && !Arc::ptr_eq(&first, &second));
            drop(second);
            assert!(!reads.join(revision, model, limit).unwrap().1);
        }
    }
}
