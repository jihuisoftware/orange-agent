//! Two real local GET clients with different lifetimes. All sessions are private
//! development fixtures in the disposable personal-account database.
use orange_control_plane::auth::{hash_secret, random_secret, users::USER_COOKIE};
use orange_protocol::{
    JobView,
    personal_job::{JobBookmark, PersonalSession},
};
use sqlx::PgPool;
use std::{net::SocketAddr, time::Duration};
use uuid::Uuid;

async fn session(pool: &PgPool, user: &str) -> String {
    let token = random_secret();
    sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
      VALUES($1,$2,$3,$4,0,floor(extract(epoch FROM clock_timestamp()))::bigint+300,
      floor(extract(epoch FROM clock_timestamp()))::bigint+300)")
      .bind(hash_secret(&token)).bind(Uuid::new_v4().to_string()).bind(user).bind(random_secret())
      .execute(pool).await.expect("personal recovery fixture");
    token
}

async fn fetch(origin: SocketAddr, path: &str, token: &str) -> reqwest::Response {
    assert!(origin.ip().is_loopback());
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .no_proxy()
        .timeout(Duration::from_secs(8))
        .build()
        .unwrap()
        .get(format!("http://{origin}{path}"))
        .header("Cookie", format!("{USER_COOKIE}={token}"))
        .send()
        .await
        .unwrap()
}

async fn totals(pool: &PgPool, owner: &str, budget: &str) -> (i64, i64, i64) {
    sqlx::query_as("SELECT count(DISTINCT j.job_id),count(s.job_id),coalesce(sum(s.charge),0)::bigint
       FROM jobs j LEFT JOIN job_settlements s USING(job_id) WHERE j.owner_id=$1 AND j.root_budget_id=$2")
        .bind(owner).bind(budget).fetch_one(pool).await.unwrap()
}

pub(super) async fn verify(
    pool: &PgPool,
    origin: SocketAddr,
    user: &str,
    owner: &str,
    other_user: &str,
    submitted: &JobView,
    settled: &JobView,
) {
    assert_ne!(user, other_user);
    let original = totals(pool, owner, &submitted.root_budget_id).await;
    assert_eq!(original, (1, 1, settled.charge.unwrap().0.units()));
    let binding = hash_secret(&origin.to_string());
    let mut active = PersonalSession {
        service_sha256: &binding,
        user_id: user,
        personal_owner_id: owner,
        generation: 1,
    };
    let bookmark = JobBookmark::submitted(active, submitted).unwrap();
    let mut bytes = serde_json::to_vec(&bookmark).unwrap();
    drop(bookmark);
    let outsider = session(pool, other_user).await;
    for generation in [2, 3] {
        let mut restored: JobBookmark = serde_json::from_slice(&bytes).unwrap();
        let token = session(pool, user).await;
        active.generation = generation;
        let request = restored.read(active).unwrap();
        let path = request.path().to_owned();
        let response = fetch(origin, &path, &token).await;
        assert_eq!(response.status(), 200);
        let versions: Vec<_> = response
            .headers()
            .get_all("x-orange-job-version")
            .iter()
            .collect();
        assert_eq!(versions.len(), 1);
        let revision = versions[0].to_str().unwrap().to_owned();
        let status = restored
            .accept(active, request, &revision, response.json().await.unwrap())
            .unwrap();
        assert_eq!(
            serde_json::to_value(status).unwrap(),
            serde_json::to_value(settled).unwrap()
        );
        let next = serde_json::to_vec(&restored).unwrap();
        if generation == 3 {
            assert_eq!(bytes, next);
        }
        bytes = next;
        let revoked = sqlx::query(
            "UPDATE user_sessions SET revoked=TRUE WHERE token_hash=$1 AND NOT revoked",
        )
        .bind(hash_secret(&token))
        .execute(pool)
        .await
        .unwrap();
        assert_eq!(revoked.rows_affected(), 1);
        for (credential, expected) in [(&token, 401u16), (&outsider, 403u16)] {
            let denied = fetch(origin, &path, credential).await;
            assert_eq!(denied.status().as_u16(), expected);
            assert!(denied.headers().get("x-orange-job-version").is_none());
            let body: serde_json::Value = denied.json().await.unwrap();
            assert!(body.get("job_id").is_none() && body.get("charge").is_none());
        }
    }
    assert_eq!(
        totals(pool, owner, &submitted.root_budget_id).await,
        original
    );
    println!(
        "PERSONAL_JOB_RESTORED reads=2 denied_revoked=2 denied_foreign=2 jobs=1 settlements=1"
    );
}
