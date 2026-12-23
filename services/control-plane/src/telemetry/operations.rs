//! A bounded, read-only snapshot of the local control database. No subject identifiers are labels.
use axum::{
    Router,
    extract::State,
    http::{HeaderMap, StatusCode, header, uri::Authority},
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
    title: String,
    unit: String,
    metric: String,
    help: String,
}
#[derive(Deserialize)]
struct Dictionary {
    gauges: Vec<Gauge>,
}

static DICTIONARY: LazyLock<Dictionary> = LazyLock::new(|| {
    serde_json::from_str(include_str!(
        "../../../../server/contracts/registry/platform-operations-metrics.v1.json"
    ))
    .expect("fixed operations metric dictionary")
});

type Observer = (PgPool, Arc<Semaphore>);
type Samples = Vec<(&'static Gauge, Option<i64>)>;

pub(super) fn router(pool: PgPool) -> Router {
    Router::new()
        .route("/metrics/operations", get(scrape))
        .route("/operations", get(dashboard))
        .route("/operations/style.css", get(stylesheet))
        .with_state((pool, Arc::new(Semaphore::new(1))))
}

async fn snapshot(pool: &PgPool) -> Result<Samples, sqlx::Error> {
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
    DICTIONARY
        .gauges
        .iter()
        .map(|gauge| {
            let value = row.try_get::<Option<i64>, _>(gauge.column.as_str())?;
            Ok((gauge, value.map(|n| n.max(0))))
        })
        .collect()
}

async fn sample((pool, slots): &Observer) -> Option<Samples> {
    let _slot = slots.try_acquire().ok()?;
    tokio::time::timeout(Duration::from_secs(2), snapshot(pool))
        .await
        .ok()?
        .ok()
}

fn unavailable() -> Response {
    (
        StatusCode::SERVICE_UNAVAILABLE,
        [
            (header::CACHE_CONTROL, "no-store"),
            (header::RETRY_AFTER, "1"),
        ],
    )
        .into_response()
}

async fn scrape(State(observer): State<Observer>) -> Response {
    let Some(samples) = sample(&observer).await else {
        return unavailable();
    };
    let mut output = String::new();
    for (gauge, value) in samples {
        if let Some(value) = value {
            writeln!(
                output,
                "# HELP {} {}\n# TYPE {} gauge\n{} {}",
                gauge.metric, gauge.help, gauge.metric, gauge.metric, value
            )
            .expect("write metric into string");
        }
    }
    (
        [
            (
                header::CONTENT_TYPE,
                "text/plain; version=0.0.4; charset=utf-8",
            ),
            (header::CACHE_CONTROL, "no-store"),
        ],
        output,
    )
        .into_response()
}

fn loopback_host(headers: &HeaderMap) -> bool {
    let Some(host) = headers
        .get(header::HOST)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<Authority>().ok())
    else {
        return false;
    };
    if host.as_str().contains('@') {
        return false;
    }
    let name = host.host();
    name.eq_ignore_ascii_case("localhost")
        || name
            .trim_start_matches('[')
            .trim_end_matches(']')
            .parse::<std::net::IpAddr>()
            .is_ok_and(|ip| ip.is_loopback())
}

fn html_text(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

async fn dashboard(State(observer): State<Observer>, headers: HeaderMap) -> Response {
    if !loopback_host(&headers) {
        return StatusCode::MISDIRECTED_REQUEST.into_response();
    }
    let Some(samples) = sample(&observer).await else {
        return unavailable();
    };
    let mut html = String::from(include_str!("dashboard.html"));
    for (gauge, value) in samples {
        // Labels and units come only from the embedded release dictionary. Values are parsed integers.
        let display = value.map_or_else(|| "No pending items".to_owned(), |n| n.to_string());
        writeln!(
            html,
            "<tr><th scope=\"row\">{}</th><td>{}</td><td>{}</td></tr>",
            html_text(&gauge.title),
            display,
            html_text(&gauge.unit)
        )
        .expect("write dashboard into string");
    }
    html.push_str("</tbody></table></main></body></html>");
    const POLICY: &str = "default-src 'none'; style-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
    let headers = [
        (header::CONTENT_TYPE, "text/html; charset=utf-8"),
        (header::CACHE_CONTROL, "no-store"),
        (header::CONTENT_SECURITY_POLICY, POLICY),
        (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
        (header::REFERRER_POLICY, "no-referrer"),
    ];
    (headers, html).into_response()
}

async fn stylesheet() -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, "text/css; charset=utf-8"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
        ],
        include_str!("dashboard.css"),
    )
}
