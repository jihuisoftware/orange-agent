//! Local listener probes. Admission remains subject to the authoritative business transaction.
use axum::{
    Router,
    extract::State,
    http::{StatusCode, header},
    response::{IntoResponse, Response},
    routing::get,
};
use sqlx::PgPool;
use std::{sync::Arc, time::Duration};
use tokio::sync::{Mutex, OnceCell};

#[derive(Clone)]
struct Probe {
    pool: PgPool,
    observation: Arc<Mutex<Arc<OnceCell<bool>>>>,
}

fn response(ready: bool) -> Response {
    if ready {
        (
            StatusCode::NO_CONTENT,
            [(header::CACHE_CONTROL, "no-store")],
        )
            .into_response()
    } else {
        (
            StatusCode::SERVICE_UNAVAILABLE,
            [
                (header::CACHE_CONTROL, "no-store"),
                (header::RETRY_AFTER, "1"),
            ],
        )
            .into_response()
    }
}

async fn ready(State(probe): State<Probe>) -> Response {
    let observation = {
        let mut active = probe.observation.lock().await;
        if active.initialized() {
            *active = Arc::new(OnceCell::new());
        }
        active.clone()
    };
    let writable = observation.get_or_init(|| async {
        let query = sqlx::query_scalar::<_, bool>(
            "SELECT NOT pg_catalog.pg_is_in_recovery() AND pg_catalog.current_setting('transaction_read_only') = 'off'",
        ).fetch_one(&probe.pool);
        matches!(tokio::time::timeout(Duration::from_secs(2),query).await, Ok(Ok(true)))
    }).await;
    response(*writable)
}

pub fn router(pool: PgPool) -> Router {
    Router::new()
        .route("/livez", get(|| async { response(true) }))
        .route("/readyz", get(ready))
        .with_state(Probe {
            pool,
            observation: Arc::new(Mutex::new(Arc::new(OnceCell::new()))),
        })
}
