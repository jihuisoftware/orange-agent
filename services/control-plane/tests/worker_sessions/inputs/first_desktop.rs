//! Native bridge on a new private profile. The test replaces only the OIDC
//! handoff. Neither a session token nor a model result crosses the file barrier.
use super::*;
use std::{path::PathBuf, process::Child};

pub(super) struct Desktop {
    dir: tempfile::TempDir,
    process: Child,
    traffic: std::sync::Arc<recovery::Traffic>,
    service: tokio::task::JoinHandle<std::io::Result<()>>,
}
impl Desktop {
    pub(super) async fn start(c: &Case, desktop: std::ffi::OsString, payments: Router) -> Self {
        use std::os::unix::fs::PermissionsExt;
        let pool = c.f.d.store.pool();
        let database: String = sqlx::query_scalar("SELECT current_database()")
            .fetch_one(pool)
            .await
            .expect("database");
        assert!(database.starts_with("orange_trial_"));
        let dir = tempfile::Builder::new()
            .prefix("oa-dialogue-")
            .tempdir_in("/private/tmp")
            .expect("private directory");
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .expect("owner access");
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("loopback");
        let port = listener.local_addr().expect("address").port();
        let api = orange_control_plane::auth::routes::router(c.f.identity.clone()).merge(
            orange_control_plane::artifacts::http::router(
                c.f.identity.clone(),
                c.f.objects.clone(),
            ),
        );
        let traffic = std::sync::Arc::new(recovery::Traffic::default());
        let api = traffic.wrap(api.merge(payments));
        let market = orange_control_plane::payments::vouchers::market(pool)
            .await
            .unwrap();
        let api = if market.is_some() {
            api.layer(axum::middleware::from_fn(move |req, next| {
                orange_control_plane::payments::vouchers::check_unit(market, req, next)
            }))
        } else {
            api
        };
        let service = tokio::spawn(async move { axum::serve(listener, api).await });
        let script = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../server/scripts/review_desktop.py");
        let mut child =
            std::process::Command::new(std::env::var_os("ORANGE_TEST_PYTHON").expect("python"));
        child.env_clear();
        for field in [
            "PATH",
            "HOME",
            "USER",
            "TMPDIR",
            "LANG",
            "DEVELOPER_DIR",
            "ORANGE_TEST_SETTLE_PURCHASE",
            "ORANGE_CODEX_BIN",
            "ORANGE_CODEX_BUILD_SHA256",
        ] {
            if let Some(value) = std::env::var_os(field) {
                child.env(field, value);
            }
        }
        let process = child
            .arg("-B")
            .arg(script)
            .arg(dir.path())
            .arg(port.to_string())
            .arg(desktop)
            .arg(std::env::var_os("ORANGE_FIRST_BRIDGE").expect("paired library"))
            .arg(match market {
                None => "first-order",
                Some(orange_control_plane::payments::vouchers::Market::Independent) => {
                    "independent"
                }
                Some(_) => "voucher",
            })
            .spawn()
            .expect("driver");

        Self {
            dir,
            process,
            traffic,
            service,
        }
    }
    pub(super) async fn wait_for(&mut self, name: &str) -> PathBuf {
        let path = self.dir.path().join(name);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(300);
        while !path.exists() {
            assert!(
                self.process.try_wait().expect("driver status").is_none(),
                "desktop exited before {name}"
            );
            assert!(
                tokio::time::Instant::now() < deadline,
                "desktop timeout before {name}"
            );
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
        path
    }
    pub(super) fn signal(&self, name: &str) {
        std::fs::File::create_new(self.dir.path().join(name)).expect("desktop signal");
    }

    async fn pair(&mut self, c: &Case, role: &str, scope: &str) {
        let path = self.wait_for(&format!("{role}.json")).await;
        let dir = &self.dir;
        let pool = c.f.d.store.pool();
        let (user, owner) = if matches!(role, "owner" | "statement") {
            (&c.f.d.user, &c.f.d.owner)
        } else {
            (&c.f.user, &c.f.owner)
        };
        let data: Value =
            serde_json::from_slice(&std::fs::read(&path).expect("challenge")).expect("json");
        let id = data["grant"].as_str().expect("id");
        let verifier = data["verifier"].as_str().expect("digest");
        let proof = Uuid::new_v4().simple().to_string();
        let session = Uuid::new_v4().to_string();
        sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
          SELECT $1,$2,$3,$4,t,t+1800,t+3600 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x")
            .bind(hash_secret(&random_secret())).bind(&session).bind(user).bind(random_secret()).execute(pool).await.expect("private session");
        sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope,proof_hash)
            VALUES ($1::text::uuid,$2,$3,$4,$5,floor(extract(epoch FROM clock_timestamp()))::bigint+180,false,$7,$6)")
            .bind(id).bind(session).bind(user).bind(owner).bind(verifier).bind(hash_secret(&proof)).bind(scope).execute(pool).await.expect("test pairing pending");
        let temp = dir.path().join("pending");
        std::fs::write(&temp, proof).expect("fixture proof");
        std::fs::rename(temp, dir.path().join(format!("{role}.proof")))
            .expect("publish test proof");
    }
    pub(super) async fn submit_card(&mut self, c: &Case, code: &str) -> (String, Value) {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let pending = self.dir.path().join("code.tmp");
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&pending)
            .unwrap()
            .write_all(code.as_bytes())
            .unwrap();
        std::fs::rename(pending, self.dir.path().join("test-card")).unwrap();
        self.pair(c, "checkout", "checkout:test").await;
        self.pair(c, "order", "text:order").await;
        let untouched: bool = sqlx::query_scalar(
            "SELECT purchased=10000000 AND reserved_purchased=0 AND NOT EXISTS(SELECT FROM jobs WHERE owner_id=$1)
             AND (SELECT count(*) FROM test_purchase_lots WHERE owner_id=$1)=1
             FROM wallets WHERE owner_id=$1")
            .bind(&c.f.owner).fetch_one(c.f.d.store.pool()).await.unwrap();
        assert!(untouched);
        self.signal("verified-credit");
        self.read_submission(c).await
    }

    pub(super) async fn read_card(mut self, c: &Case) {
        self.signal("settled");
        self.pair(c, "result", "text:result").await;
        self.pair(c, "history", "wallet:activity").await;
        self.wait_for("verified-wallet").await;
        self.wait_for_exit().await;
        let closed:bool=sqlx::query_scalar(
            "SELECT count(DISTINCT desktop_scope)=4 AND count(*)=4 FROM personal_job_grants WHERE revoked
             AND owner_id=$1 AND desktop_scope IN ('checkout:test','text:order','text:result','wallet:activity')")
            .bind(&c.f.owner).fetch_one(c.f.d.store.pool()).await.unwrap();
        assert!(closed);
        let fee_bps = super::expected_fee();
        println!(
            "USD_DESKTOP tls=true card_replays=1 budget=true fee_bps={fee_bps} jobs=1 recovered=true read=true refund_verified=true grants_closed=4"
        );
    }

    pub(super) async fn submit(
        &mut self,
        c: &Case,
        remote: &merchant::Provider,
        gateway: Option<&Running>,
    ) -> (String, String, Value) {
        self.pair(c, "owner", "supply:sharing").await;
        self.pair(c, "checkout", "checkout:test").await;
        let opened = self.wait_for("opened.json").await;
        let order: String = serde_json::from_slice(&std::fs::read(opened).expect("open order"))
            .expect("test purchase id");
        let facts = || async {
            sqlx::query_as::<_, (String, i64, i64)>(
                "SELECT o.state,w.purchased,
                (SELECT count(*) FROM test_purchase_lots WHERE order_id=o.order_id)
                FROM test_checkout_orders o JOIN wallets w USING(owner_id)
                WHERE o.owner_id=$1 AND o.order_id=$2",
            )
            .bind(&c.f.owner)
            .bind(&order)
            .fetch_one(c.f.d.store.pool())
            .await
            .expect("purchase lot")
        };
        assert_eq!(facts().await, ("open".into(), 0, 0));
        // Test the fail-closed response to a merchant claiming live mode.
        remote.mode.store(5, Ordering::SeqCst);
        std::fs::File::create_new(self.dir.path().join("wrong-mode")).expect("wrong mode");
        self.wait_for("rejected.json").await;
        assert_eq!(facts().await, ("open".into(), 0, 0));
        remote.mode.store(0, Ordering::SeqCst);
        std::fs::File::create_new(self.dir.path().join("sandbox")).expect("sandbox");
        self.wait_for("order.json").await;
        assert_eq!(facts().await, ("credited".into(), 9000, 1));
        let untouched: bool = sqlx::query_scalar(
            "SELECT NOT EXISTS(SELECT FROM jobs WHERE owner_id=$1)
            AND reserved_gift+reserved_earned+reserved_purchased=0 FROM wallets WHERE owner_id=$1",
        )
        .bind(&c.f.owner)
        .fetch_one(c.f.d.store.pool())
        .await
        .expect("no automatic purchase");
        assert!(untouched);
        let mut alternative = if let Some(gateway) = gateway {
            Some(recovery::Alternative::start(c, gateway).await)
        } else {
            None
        };
        self.pair(c, "order", "text:order").await;
        if let Some(other) = &mut alternative {
            self.wait_for("selection.json").await;
            other.reprice().await;
            self.signal("price-changed");
            self.wait_for("stale.json").await;
            self.traffic.before_retry();
            let clean:bool=sqlx::query_scalar("SELECT reserved_purchased=0 AND purchased=9000 AND NOT EXISTS(SELECT FROM jobs WHERE owner_id=$1) FROM wallets WHERE owner_id=$1")
                .bind(&c.f.owner).fetch_one(c.f.d.store.pool()).await.expect("no stale reservation");
            assert!(clean);
            self.signal("retry-match");
            self.pair(c, "reconnect", "text:order").await;
        }
        let (key, job) = self.read_submission(c).await;
        if let Some(other) = alternative {
            other.finish(c, job["job_id"].as_str().unwrap()).await;
        }
        (order, key, job)
    }
    async fn read_submission(&mut self, c: &Case) -> (String, Value) {
        let path = self.wait_for("submitted.json").await;
        let data: Value = serde_json::from_slice(&std::fs::read(path).expect("job reference"))
            .expect("references");
        let id = data["job"].as_str().expect("desktop job");
        let key = data["invocation"].as_str().expect("desktop invocation");
        let correct: bool = sqlx::query_scalar(
            "SELECT held_gift=0 AND held_earned=0 AND held_purchased=reserved AND reserved>0
             AND (SELECT count(*) FROM jobs WHERE owner_id=$2)=1
             FROM jobs WHERE job_id=$1 AND owner_id=$2 AND invocation_id=$3",
        )
        .bind(id)
        .bind(&c.f.owner)
        .bind(key)
        .fetch_one(c.f.d.store.pool())
        .await
        .expect("approved purchase hold");
        assert!(correct);
        (key.to_owned(), json!({"job_id":id}))
    }
    async fn wait_for_exit(&mut self) {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(90);
        loop {
            if let Some(status) = self.process.try_wait().expect("Flutter driver status") {
                assert!(status.success());
                return;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "desktop result read timeout"
            );
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    async fn check_cancelled(c: &Case) {
        let refund: bool = sqlx::query_scalar(
            "SELECT r.state='cancelled' AND r.held_units=1800 AND r.provider_refund_id IS NULL
            AND w.reserved_purchased=0 AND w.purchased=l.available AND l.refund_held=0
            AND l.original_units=l.spent+l.available AND l.spent>0
            FROM test_refund_orders r JOIN test_purchase_lots l USING(order_id,owner_id)
            JOIN wallets w ON w.owner_id=r.owner_id WHERE r.owner_id=$1",
        )
        .bind(&c.f.owner)
        .fetch_one(c.f.d.store.pool())
        .await
        .expect("original purchase restored");
        assert!(refund);
    }
    pub(super) async fn read_back(mut self, c: &Case, income: Option<Settlement<'_>>) {
        std::fs::File::create_new(self.dir.path().join("settled")).expect("committed signal");
        self.pair(c, "result", "text:result").await;
        self.pair(c, "refund", "refund:test").await;
        if let Some(ref purchase) = income {
            let (job, units) = (purchase.job, purchase.units);
            self.pair(c, "statement", "supply:statement").await;
            let path = self.wait_for("pending.json").await;
            let observed: String =
                serde_json::from_slice(&std::fs::read(path).expect("pending")).expect("amount");
            assert_eq!(observed, units.to_string());
            income::mature(c, job, units).await;
            std::fs::File::create_new(self.dir.path().join("review-ready")).expect("review signal");
            self.wait_for("reviewed.json").await;
            income::release(c, purchase, &mut self).await;
            std::fs::File::create_new(self.dir.path().join("income-ready")).expect("income signal");
            self.wait_for("credited-income.json").await;
            Self::check_cancelled(c).await;
            dispute::reopen(c, purchase).await;
            self.pair(c, "appeal", "checkout:test").await;
            self.pair(c, "remaining", "refund:test").await;
            self.wait_for("refund-paused.json").await;
            dispute::recover(c, purchase).await;
            self.signal("refund-resumed");
            let path = self.wait_for("return-held.json").await;
            let id: String =
                serde_json::from_slice(&std::fs::read(path).expect("refund reference"))
                    .expect("refund id");
            refund::dispatch(c, purchase, &id).await;
            std::fs::File::create_new(self.dir.path().join("return-unknown"))
                .expect("lost response");
            self.wait_for("unknown-read.json").await;
            refund::reconcile(c, purchase, &id).await;
            std::fs::File::create_new(self.dir.path().join("return-complete"))
                .expect("statement sealed");
        }
        self.wait_for_exit().await;
        let revoked: i64 = sqlx::query_scalar(
            "SELECT count(*) FROM personal_job_grants WHERE owner_id=$1 AND revoked
            AND desktop_scope IN('text:order','text:result','checkout:test','refund:test')",
        )
        .bind(&c.f.owner)
        .fetch_one(c.f.d.store.pool())
        .await
        .expect("closed test grants");
        assert_eq!(revoked, if income.is_some() { 7 } else { 4 });
        let owner_closed:bool=sqlx::query_scalar("SELECT EXISTS(SELECT FROM personal_job_grants WHERE owner_id=$1 AND revoked AND desktop_scope='supply:sharing')").bind(&c.f.d.owner).fetch_one(c.f.d.store.pool()).await.expect("owner disconnected");
        assert!(owner_closed);
        if let Some(Settlement { units, .. }) = income {
            let closed:bool=sqlx::query_scalar("SELECT count(*)=1 AND bool_and(revoked) FROM personal_job_grants WHERE owner_id=$1 AND desktop_scope='supply:statement'").bind(&c.f.d.owner).fetch_one(c.f.d.store.pool()).await.expect("statement disconnected");
            assert!(closed);
            self.traffic.verified();
            println!(
                "PERSONAL_INCOME desktop=true public=true states=pending,review,on_hold,review,available released={units} postings=1 withdrawable=false grants_closed=9"
            );
            return;
        }
        Self::check_cancelled(c).await;
        println!(
            "PERSONAL_DESKTOP tls=true bindings=real oidc=fixture purchase_only=true original_read=true checkout=desktop owner_listing=closed refund_hold_released=1800 grants_closed=5"
        );
    }
}
impl Drop for Desktop {
    fn drop(&mut self) {
        self.service.abort();
        if matches!(self.process.try_wait(), Ok(None)) {
            let _ = self.process.kill();
            let _ = self.process.wait();
        }
    }
}
