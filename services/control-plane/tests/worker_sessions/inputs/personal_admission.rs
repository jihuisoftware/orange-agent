//! The private identity and pending desktop approval are fixtures. All subsequent
//! authorization, state, dispatch, heartbeat and cleanup are from live services.
use orange_control_plane::auth::{hash_secret, random_secret};
use reqwest::Client;
use serde_json::{Value, json};
use sqlx::PgPool;
use std::{net::SocketAddr, time::Duration};
use uuid::Uuid;

pub(super) struct Provider {
    client: Client,
    base: String,
    key: String,
    node: String,
}

impl Provider {
    async fn status(&self) -> Value {
        let page: Value = self
            .client
            .get(format!("{}/supply", self.base))
            .bearer_auth(&self.key)
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(page["scope"], "supply:manage");
        assert_eq!(page["data"].as_array().unwrap().len(), 1);
        let item = &page["data"][0];
        assert_eq!(item["node_id"], self.node);
        item.clone()
    }

    async fn change(&self, device: &Value, action: &str, expected: &str) {
        let receipt: Value = self.client.put(format!("{}/supply/{}",self.base,self.node))
            .bearer_auth(&self.key).header("Idempotency-Key",Uuid::new_v4().to_string())
            .json(&json!({"action":action,"expected_revision":device["revision"],"node_version":device["node_version"]}))
            .send().await.unwrap().error_for_status().unwrap().json().await.unwrap();
        assert_eq!(receipt["revision"], expected);
        assert_eq!(receipt["action"], action);
    }

    async fn wait_for(&self, field: &str) -> Value {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(24);
        loop {
            let current = self.status().await;
            if current[field] == true {
                return current;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "expected {field}, actual {current}"
            );
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
    }

    pub(super) async fn pause(
        pool: &PgPool,
        origin: SocketAddr,
        user: &str,
        owner: &str,
        node: &str,
    ) -> Self {
        assert!(origin.ip().is_loopback());
        let session = Uuid::new_v4().to_string();
        let grant = Uuid::new_v4().to_string();
        let proof = Uuid::new_v4().simple().to_string();
        let key = format!("oc1.{grant}.{}", hash_secret(&random_secret()));
        sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
            VALUES($1,$2,$3,$4,0,floor(extract(epoch FROM clock_timestamp()))::bigint+300,
            floor(extract(epoch FROM clock_timestamp()))::bigint+300)")
            .bind(hash_secret(&random_secret())).bind(&session).bind(user).bind(random_secret())
            .execute(pool).await.unwrap();
        sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,proof_hash,expires_unix,desktop_scope)
            VALUES($1::text::uuid,$2,$3,$4,$5,$6,floor(extract(epoch FROM clock_timestamp()))::bigint+180,'supply:manage')")
            .bind(&grant).bind(&session).bind(user).bind(owner).bind(hash_secret(&key)).bind(hash_secret(&proof))
            .execute(pool).await.unwrap();
        let client = Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(8))
            .build()
            .unwrap();
        let base = format!("http://{origin}/api/v1/automation");
        client
            .post(format!("{base}/supply-control-pairing"))
            .bearer_auth(&key)
            .json(&json!({"scope":"supply:manage","proof":proof}))
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap();
        let provider = Self {
            client,
            base,
            key,
            node: node.to_owned(),
        };
        let initial = provider.wait_for("ready").await;
        assert_eq!(initial["connection"], "live");
        assert_eq!(initial["occupancy"], "idle");
        provider.change(&initial, "pause", "1").await;
        provider
    }

    pub(super) async fn resume(&self, pool: &PgPool, job: &str) {
        let paused = self.status().await;
        assert_eq!(paused["mode"], "paused");
        assert_eq!(paused["ready"], false);
        tokio::time::sleep(Duration::from_secs(2)).await;
        let refreshed = self.wait_for("can_resume").await;
        assert_eq!(refreshed["mode"], "paused");
        assert_eq!(refreshed["node_version"], paused["node_version"]);
        let counts: (i64, i64, String) = sqlx::query_as(
            "SELECT
             (SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1),
             (SELECT count(*) FROM job_settlements WHERE job_id=$1),
             execution_state FROM jobs WHERE job_id=$1",
        )
        .bind(job)
        .fetch_one(pool)
        .await
        .unwrap();
        assert_eq!(counts, (0, 0, "queued".to_owned()));
        self.change(&refreshed, "resume", "2").await;
        assert_eq!(self.status().await["mode"], "enabled");
    }

    pub(super) async fn finish(self, pool: &PgPool, job: &str) {
        let final_view = self.wait_for("ready").await;
        assert_eq!(final_view["occupancy"], "idle");
        let counts:(i64,i64,i64) = sqlx::query_as("SELECT
          (SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1),
          (SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1 AND node_id=$2 AND state='closed'),
          (SELECT count(*) FROM job_settlements WHERE job_id=$1)")
            .bind(job).bind(&self.node).fetch_one(pool).await.unwrap();
        assert_eq!(counts, (1, 1, 1));
        let revoke = self
            .client
            .delete(format!("{}/supply-control-pairing", self.base))
            .bearer_auth(&self.key)
            .send()
            .await
            .unwrap();
        assert_eq!(revoke.status(), 204);
        assert_eq!(
            self.client
                .get(format!("{}/supply", self.base))
                .bearer_auth(&self.key)
                .send()
                .await
                .unwrap()
                .status(),
            401
        );
        println!(
            "PERSONAL_SUPPLY paused_attempts=0 paused_charges=0 fresh_heartbeat=1 closed=1 settlements=1 revoked=1"
        );
    }
}

#[test]
fn supply_contract_denies_extra_fields_and_noncanonical_intent() {
    let api: Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/openapi/personal-supply.v1.json"
    ))
    .unwrap();
    let mut operations = std::collections::BTreeSet::new();
    for path in api["paths"].as_object().unwrap().values() {
        for operation in path.as_object().unwrap().values() {
            assert!(operations.insert(operation["operationId"].as_str().unwrap()));
        }
    }
    assert_eq!(operations.len(), 20);
    let schema = |name: &str| {
        let wrapper = json!({
            "$schema":"https://json-schema.org/draft/2020-12/schema",
            "$ref":format!("#/components/schemas/{name}"),
            "components": api["components"]
        });
        jsonschema::validator_for(&wrapper).expect("local OpenAPI schema")
    };
    for name in api["components"]["schemas"].as_object().unwrap().keys() {
        let _ = schema(name);
    }
    let statement = schema("SupplyStatement");
    let mut snapshot = json!({"user_id":"person","owner_id":"supplier","scope":"supply:statement",
        "category":"all","withdrawable":false,"available":"9007199254740993","reserved":"1","pending":"98","next_cursor":null,
        "data":[{"reference":Uuid::new_v4().to_string(),"category":"unsuccessful","state":"failed","modality":"text",
                 "recorded_unix":"1700000000","units":"0","eligible_unix":null,"released_unix":null}]});
    assert!(statement.is_valid(&snapshot));
    for (field, value) in [
        ("withdrawable", json!(true)),
        ("available", json!(1)),
        ("pending", json!("01")),
        ("scope", json!("supply:read")),
    ] {
        let mut altered = snapshot.clone();
        altered[field] = value;
        assert!(!statement.is_valid(&altered));
    }
    snapshot["data"][0]["units"] = json!("98");
    assert!(!statement.is_valid(&snapshot));
    snapshot["data"][0]["category"] = json!("delivered");
    snapshot["data"][0]["state"] = json!("pending");
    snapshot["data"][0]["eligible_unix"] = json!("1700086400");
    assert!(statement.is_valid(&snapshot));
    snapshot["data"][0]["job_id"] = json!("private");
    assert!(!statement.is_valid(&snapshot));
    let change = schema("SupplyChange");
    let mut request = json!({"action":"pause","expected_revision":"0","node_version":"1"});
    assert!(change.is_valid(&request));
    for (field, invalid) in [
        ("action", json!("shutdown")),
        ("expected_revision", json!("00")),
        ("node_version", json!("0")),
        ("expected_revision", json!(1)),
        ("owner", json!("other")),
    ] {
        let mut altered = request.clone();
        altered[field] = invalid;
        assert!(!change.is_valid(&altered));
    }
    request["action"] = json!("resume");
    assert!(change.is_valid(&request));
    request["interrupt_token"] = json!("a".repeat(64));
    assert!(!change.is_valid(&request));
    request["action"] = json!("interrupt");
    assert!(change.is_valid(&request));
    request["interrupt_token"] = Value::Null;
    assert!(!change.is_valid(&request));
    request.as_object_mut().unwrap().remove("interrupt_token");
    assert!(!change.is_valid(&request));
    let approval = json!({"scope":"supply:read","proof":"0".repeat(32)});
    assert!(schema("SupplyReadConfirmation").is_valid(&approval));
    assert!(!schema("SupplyControlConfirmation").is_valid(&approval));
    let settings = schema("SettingUpdate");
    let mut window = json!({"action":"window","node_version":"1","expected_revision":"0","days":1,
                "zone":"America/New_York","start_minute":1320,"end_minute":120});
    assert!(settings.is_valid(&window));
    window["days"] = json!(0);
    assert!(!settings.is_valid(&window));
    let mut rate = json!({"action":"rate","node_version":"1","expected_revision":"0","price_version":"price",
                "profile":"reviewed","minimum":{"modality":"transcription","per_minute":"100"}});
    assert!(settings.is_valid(&rate));
    rate["minimum"]["output_per_1000"] = json!("0");
    assert!(!settings.is_valid(&rate));
    let page = schema("SupplyPage");
    let mut snapshot = json!({"scope":"supply:read","owner_id":"example","user_id":"user","next_cursor":null,"data":[
        {"node_id":"device","region":"us","revision":"1","node_version":"8","node_state":"online",
        "connection":"live","occupancy":"unknown","mode":"draining","ready":false,"can_resume":false}
    ]});
    assert!(page.is_valid(&snapshot));
    snapshot["data"][0]["job_id"] = json!("private");
    assert!(!page.is_valid(&snapshot));
}
