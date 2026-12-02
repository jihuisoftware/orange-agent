//! A bounded, read-only snapshot of the local control database. No subject identifiers are labels.
use axum::{
    Router,
    extract::State,
    http::{StatusCode, header},
    response::{IntoResponse, Response},
    routing::get,
};
use serde::Deserialize;
use sqlx::{PgPool, Row};
use std::{
    fmt::Write,
    sync::{Arc, LazyLock},
    time::Duration,
};
use tokio::sync::Semaphore;

#[derive(Deserialize)]
struct Gauge {
    column: String,
    metric: String,
    help: String,
}
#[derive(Deserialize)]
struct Dictionary {
    gauges: Vec<Gauge>,
}

static DICTIONARY: LazyLock<Dictionary> = LazyLock::new(|| {
    serde_json::from_str(include_str!(
        "../../../../contracts/registry/platform-operations-metrics.v1.json"
    ))
    .expect("fixed operations metric dictionary")
});

pub(super) fn router(pool: PgPool) -> Router {
    Router::new()
        .route("/metrics/operations", get(scrape))
        .with_state((pool, Arc::new(Semaphore::new(1))))
}

async fn snapshot(pool: &PgPool) -> Result<String, sqlx::Error> {
    let mut tx = pool.begin().await?;
    sqlx::query("SET TRANSACTION READ ONLY")
        .execute(&mut *tx)
        .await?;
    sqlx::query("SET LOCAL statement_timeout='1500ms'")
        .execute(&mut *tx)
        .await?;
    let row = sqlx::query(include_str!("operations.sql"))
        .fetch_one(&mut *tx)
        .await?;
    tx.commit().await?;
    let mut output = String::new();
    for gauge in &DICTIONARY.gauges {
        if let Some(value) = row.try_get::<Option<i64>, _>(gauge.column.as_str())? {
            writeln!(
                output,
                "# HELP {} {}\n# TYPE {} gauge\n{} {}",
                gauge.metric,
                gauge.help,
                gauge.metric,
                gauge.metric,
                value.max(0)
            )
            .expect("writing to a string cannot fail");
        }
    }
    Ok(output)
}

async fn scrape(State((pool, slots)): State<(PgPool, Arc<Semaphore>)>) -> Response {
    if let Ok(_slot) = slots.try_acquire()
        && let Ok(Ok(text)) = tokio::time::timeout(Duration::from_secs(2), snapshot(&pool)).await
    {
        return (
            [
                (
                    header::CONTENT_TYPE,
                    "text/plain; version=0.0.4; charset=utf-8",
                ),
                (header::CACHE_CONTROL, "no-store"),
            ],
            text,
        )
            .into_response();
    }
    (
        StatusCode::SERVICE_UNAVAILABLE,
        [
            (header::CACHE_CONTROL, "no-store"),
            (header::RETRY_AFTER, "1"),
        ],
    )
        .into_response()
}
