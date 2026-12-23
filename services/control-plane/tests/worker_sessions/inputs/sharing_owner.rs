//! Three personal principals. The owner uses a dedicated grant. Neither
//! order credentials nor an unrelated sharing grant authorize writes.
use super::*;

pub(in super::super) async fn api(
    app: &Router,
    token: &str,
    key: Option<&str>,
    input: &Value,
    status: u16,
) -> Value {
    let mut r = Request::builder()
        .uri("/network/v1/supply")
        .header("authorization", format!("Bearer {token}"));
    if let Some(key) = key {
        r = r
            .method("POST")
            .header("content-type", "application/json")
            .header("idempotency-key", key);
    }
    let response = app
        .clone()
        .oneshot(r.body(Body::from(input.to_string())).expect("request"))
        .await
        .expect("handler");
    let actual = response.status().as_u16();
    let v: Value =
        serde_json::from_slice(&to_bytes(response.into_body(), 65536).await.expect("body"))
            .expect("JSON");
    assert_eq!(actual, status, "{v}");
    v
}

pub(super) struct Owner {
    app: Router,
    token: String,
    grant_key: String,
    grant: Value,
    reference: Value,
}
impl Owner {
    pub(super) async fn authorize(c: &Case, order: &str, ordinary: &str) -> Self {
        let app = orange_control_plane::auth::routes::router(c.f.identity.clone());
        let (_, token) = grant(c, "supply:sharing", "ox1", &c.f.d.user, false).await;
        let (_, buyer) = grant(c, "supply:sharing", "ox1", &c.f.user, false).await;
        let (_, settings) = grant(c, "supply:settings", "ow1", &c.f.d.user, false).await;
        let peak = super::super::rate_bands::upper_rate(c).await;
        let page = api(&app, &token, None, &Value::Null, 200).await;
        assert_eq!(page["sources"], json!([]));
        assert_eq!(
            api(&app, &buyer, None, &Value::Null, 200).await["rates"],
            json!([])
        );
        let rates = page["rates"].as_array().expect("approved rates");
        let rate = rates
            .iter()
            .find(|r| r["price_version"] == c.price)
            .expect("base");
        let upper = rates
            .iter()
            .find(|r| r["price_version"] == peak)
            .expect("peak");
        assert_eq!(upper["rate_group"], rate["rate_group"]);
        assert_eq!(rate["node_id"], c.f.d.node);
        let base = json!({"user_id":c.f.d.user,"owner_id":c.f.d.owner,"node_id":c.f.d.node,"confirmed":true});
        let terms = json!({"rate":rate,"peak_rate":upper,"max_jobs":1,
            "max_credits":"1000","approve_free":false,"ends_unix":page["observed_unix"].as_i64().expect("now")+3600});
        let mut grant = base.clone();
        grant["operation"] = json!({"action":"grant","buyer":c.f.owner,"terms":terms});
        let key = Uuid::new_v4().to_string();
        for wrong in [order, &settings] {
            api(&app, wrong, Some(&key), &grant, 401).await;
        }
        api(&app, &buyer, Some(&key), &grant, 403).await;
        let mut changed = grant.clone();
        changed["confirmed"] = json!(false);
        api(&app, &token, Some(&key), &changed, 403).await;
        changed = grant.clone();
        changed["operation"]["terms"]["rate"]["basis"] = json!("a".repeat(64));
        api(&app, &token, Some(&key), &changed, 409).await;
        let (a, b) = tokio::join!(
            api(&app, &token, Some(&key), &grant, 200),
            api(&app, &token, Some(&key), &grant, 200)
        );
        assert_eq!(a, b);
        let mut publish = base.clone();
        publish["operation"] = json!({"action":"publish","terms":terms});
        api(&app, &token, Some(&key), &publish, 409).await;
        let listing = api(
            &app,
            &token,
            Some(&Uuid::new_v4().to_string()),
            &publish,
            200,
        )
        .await;
        assert_eq!(
            api(&app, &token, None, &Value::Null, 200).await["sources"]
                .as_array()
                .expect("owner inventory")
                .len(),
            2
        );
        let query = json!({"scope":{"friends":true,"public":true},"model_version":c.f.request.model_version,
            "region":"jp","maximum":"990","input_units":11,"output_limit":32,"preference":"balanced"});
        let lookup = async |bearer: &str| {
            let (code, view) = call(c, bearer, "offers/search", Some("search"), &query).await;
            assert_eq!(code, 200);
            view["candidates"]
                .as_array()
                .expect("candidates")
                .iter()
                .map(|item| item["source"].clone())
                .collect::<Vec<_>>()
        };
        assert_eq!(
            lookup(order).await,
            [json!("friend_grant"), json!("public_listing")]
        );
        assert_eq!(lookup(ordinary).await, [json!("public_listing")]);
        let mut unlist = base;
        unlist["operation"] = json!({"action":"unlist","source_id":listing["source_id"]});
        api(
            &app,
            &token,
            Some(&Uuid::new_v4().to_string()),
            &unlist,
            200,
        )
        .await;
        assert!(lookup(ordinary).await.is_empty());
        assert_eq!(lookup(order).await, [json!("friend_grant")]);
        Self {
            app,
            token,
            grant_key: key,
            grant,
            reference: a,
        }
    }
    pub(super) async fn withdraw(self) {
        let mut close = self.grant.clone();
        close["operation"] = json!({"action":"withdraw","source_id":self.reference["source_id"]});
        api(
            &self.app,
            &self.token,
            Some(&Uuid::new_v4().to_string()),
            &close,
            200,
        )
        .await;
        let duplicate = api(
            &self.app,
            &self.token,
            Some(&self.grant_key),
            &self.grant,
            200,
        )
        .await;
        assert_eq!(duplicate, self.reference);
        assert_eq!(
            api(&self.app, &self.token, None, &Value::Null, 200).await["sources"],
            json!([])
        );
        println!(
            "PERSONAL_SHARING principals=3 grant=independent listing=independent stale=denied duplicate=original revived=false"
        );
    }
}
