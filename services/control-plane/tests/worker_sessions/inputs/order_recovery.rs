//! Extra regional candidate and an interrupted response after a real commit.
//! Never send the draft to the replacement provider or retry the submit.
use super::*;
use axum::{
    middleware::{self, Next},
    response::Response,
};
use std::sync::{Arc, atomic::AtomicUsize};

#[derive(Default)]
pub(super) struct Traffic {
    checks: AtomicUsize,
    reviews: AtomicUsize,
    submits: AtomicUsize,
    reads: AtomicUsize,
}
impl Traffic {
    pub(super) fn wrap(self: &Arc<Self>, api: Router) -> Router {
        if !settling() {
            return api;
        }
        let traffic = self.clone();
        api.layer(middleware::from_fn(
            move |req: axum::extract::Request, next: Next| {
                let traffic = traffic.clone();
                async move {
                    let path = req.uri().path();
                    let submit = path == "/api/v1/automation/text-order/submit";
                    if path == "/network/v1/offers/check"
                        && req.headers().contains_key("authorization")
                    {
                        traffic.checks.fetch_add(1, Ordering::SeqCst);
                    }
                    if path == "/network/v1/offers/review" {
                        traffic.reviews.fetch_add(1, Ordering::SeqCst);
                    }
                    if path.starts_with("/api/v1/automation/text-order/orders/")
                        && req.method() == "GET"
                    {
                        traffic.reads.fetch_add(1, Ordering::SeqCst);
                    }
                    if submit {
                        traffic.submits.fetch_add(1, Ordering::SeqCst);
                    }
                    let response = next.run(req).await;
                    if submit && response.status().is_success() {
                        // Fail the response stream, after the transaction, before
                        // any receipt bytes can reach the desktop.
                        return Response::new(Body::from_stream(futures_util::stream::once(
                            async {
                                Err::<axum::body::Bytes, _>(std::io::Error::from(
                                    std::io::ErrorKind::ConnectionReset,
                                ))
                            },
                        )));
                    }
                    response
                }
            },
        ))
    }
    pub(super) fn before_retry(&self) {
        assert_eq!(self.checks.load(Ordering::SeqCst), 1);
        assert_eq!(self.reviews.load(Ordering::SeqCst), 0);
        assert_eq!(self.submits.load(Ordering::SeqCst), 0);
    }
    pub(super) fn verified(&self) {
        assert_eq!(self.checks.load(Ordering::SeqCst), 2);
        assert_eq!(self.reviews.load(Ordering::SeqCst), 1);
        assert_eq!(self.submits.load(Ordering::SeqCst), 1);
        assert_eq!(self.reads.load(Ordering::SeqCst), 2);
        println!(
            "PERSONAL_REMATCH regions=us,hk,jp cheapest=us repriced=us stale_reviews=0 reselected=jp checks=2 reviews=1 submits=1 lost_response=true reopened=true reads=2"
        );
    }
}

pub(super) struct Alternative {
    node: String,
    owner: String,
    listing: String,
    connection: ControlConnection,
    journal: NodeJournal,
    _execution: ExecutionJournal,
}

impl Alternative {
    pub(super) async fn start(c: &Case, gateway: &Running) -> Self {
        let pool = c.f.d.store.pool();
        let d = device("client-ab").await;
        sqlx::query("UPDATE nodes SET region_id='us' WHERE node_id=$1")
            .bind(&d.node)
            .execute(pool)
            .await
            .expect("US region");
        sqlx::query("INSERT INTO wallets(owner_id) VALUES($1) ON CONFLICT DO NOTHING")
            .bind(&d.owner)
            .execute(pool)
            .await
            .expect("second provider");
        let (connection, journal, execution) = idle_for_device(&d, gateway).await;
        let count=sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
            SELECT rate,$1,execution_profile_id,meter_profile_digest,ip,op,output_limit,fee_bps
            FROM text_prices CROSS JOIN (VALUES ('regional-low',500,1000),('regional-high',3500,8000)) AS rates(rate,ip,op)
            WHERE price_version=$2").bind(&d.node).bind(&c.price).execute(pool).await.expect("two approved regional rates");
        assert_eq!(count.rows_affected(), 2);
        let listing = Self::list(&d.owner, &d.node, "regional-low");
        Self {
            node: d.node,
            owner: d.owner,
            listing,
            connection,
            journal,
            _execution: execution,
        }
    }
    fn list(owner: &str, node: &str, rate: &str) -> String {
        operator(&[
            "list-node",
            "--provider",
            owner,
            "--node",
            node,
            "--hours",
            "1",
            "--max-jobs",
            "1",
            "--max-credits",
            "900",
            "--price-version",
            rate,
        ])["listing_id"]
            .as_str()
            .expect("US listing")
            .to_owned()
    }
    pub(super) async fn reprice(&mut self) {
        operator(&["unlist", &self.listing]);
        self.listing = Self::list(&self.owner, &self.node, "regional-high");
        assert!(
            self.connection
                .heartbeat_node_control("priced-test", &mut self.journal)
                .await
                .expect("second session heartbeat")
                .is_empty()
        );
    }
    pub(super) async fn finish(self, c: &Case, job: &str) {
        let pinned:bool=sqlx::query_scalar("SELECT p.target_node_id=$2 AND n.region_id='jp'
            AND NOT EXISTS(SELECT FROM personal_listings WHERE node_id=$3 AND used_jobs>0)
            FROM jobs j JOIN quote_execution_plans p USING(quote_id) JOIN nodes n ON n.node_id=p.target_node_id WHERE j.job_id=$1")
            .bind(job).bind(&c.f.d.node).bind(&self.node).fetch_one(c.f.d.store.pool()).await.expect("same selected worker");
        assert!(pinned);
        self.connection.close();
    }
}
