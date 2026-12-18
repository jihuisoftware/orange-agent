//! One paired session is used for one local order. A POST consumes the
//! reviewed action before any I/O. A lost reply can only be reconciled by GET.
use super::{Host, account, failure, personal_jobs, personal_order};
use crate::{
    actor,
    api::{
        host::BridgeError, personal_cancel::CancellationReview, personal_order::OrderReceipt,
        personal_result::TextResultKey,
    },
};
use orange_protocol::{JobView, personal_result::result_id, request_digest};
use reqwest::{Client, header};
use serde::Deserialize;
use std::time::{Duration, Instant};
use uuid::Uuid;

type Result<T> = std::result::Result<T, BridgeError>;
fn changed() -> BridgeError {
    failure("CANCEL_SESSION_CHANGED")
}
fn invalid() -> BridgeError {
    failure("CANCEL_RESPONSE_INVALID")
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Snapshot {
    user_id: String,
    owner_id: String,
    version: String,
    job: JobView,
}

#[derive(Default)]
pub(super) struct State {
    key: Option<TextResultKey>,
    generation: Option<Uuid>,
    last: Option<(i64, String)>,
    terminal: Option<String>,
    action: Option<(String, String, Instant)>,
    sent: bool,
}
fn path(key: &TextResultKey) -> Result<String> {
    if ![&key.user_id, &key.owner_id, &key.invocation_id, &key.job_id]
        .into_iter()
        .all(|s| result_id(s))
    {
        return Err(invalid());
    }
    Ok(format!(
        "/api/v1/automation/text-cancel/orders/{}/jobs/{}",
        key.invocation_id, key.job_id
    ))
}
fn same(a: &TextResultKey, b: &TextResultKey) -> bool {
    a.user_id == b.user_id
        && a.owner_id == b.owner_id
        && a.invocation_id == b.invocation_id
        && a.job_id == b.job_id
}
impl State {
    fn start(&mut self, key: &TextResultKey) -> Result<Uuid> {
        path(key)?;
        if self.key.as_ref().is_some_and(|prior| !same(prior, key)) {
            return Err(changed());
        }
        self.action = None;
        self.key = Some(key.clone());
        let token = Uuid::new_v4();
        self.generation = Some(token);
        Ok(token)
    }
    fn consume(
        &mut self,
        confirmation: &str,
        confirmed: bool,
    ) -> Result<(TextResultKey, Uuid, String)> {
        let (nonce, version, created) = self.action.take().ok_or_else(changed)?;
        if self.sent
            || !confirmed
            || confirmation != nonce
            || created.elapsed() >= Duration::from_secs(60)
        {
            return Err(failure("CANCEL_REVIEW_EXPIRED"));
        }
        let key = self.key.clone().ok_or_else(changed)?;
        let token = self.start(&key)?;
        self.sent = true;
        Ok((key, token, version))
    }
    fn accept(
        &mut self,
        token: Uuid,
        wire: Snapshot,
        budget: &str,
        maximum: i64,
    ) -> Result<CancellationReview> {
        if self.generation != Some(token) {
            return Err(changed());
        }
        self.generation = None;
        let key = self.key.as_ref().ok_or_else(changed)?;
        let job = wire.job;
        let version = wire.version.parse::<i64>().map_err(|_| invalid())?;
        let active = matches!(
            job.execution_state.as_str(),
            "queued" | "running" | "cancelling"
        );
        let settled = job.settlement_state == "settled";
        if version <= 0
            || version.to_string() != wire.version
            || wire.user_id != key.user_id
            || wire.owner_id != key.owner_id
            || job.job_id != key.job_id
            || job.invocation_id != key.invocation_id
            || job.root_budget_id != budget
            || !result_id(budget)
            || job.reserved.0.units() != maximum
            || self
                .terminal
                .as_ref()
                .is_some_and(|state| state != &job.execution_state)
            || job
                .charge
                .is_some_and(|amount| amount.0.units() > job.reserved.0.units())
            || !matches!(
                job.settlement_state.as_str(),
                "settled" | "pending" | "reversed"
            )
            || (!active
                && !matches!(
                    job.execution_state.as_str(),
                    "succeeded" | "failed" | "cancelled"
                ))
            || (active && (job.settlement_state != "pending" || job.charge.is_some()))
            || (settled && job.charge.is_none())
        {
            return Err(invalid());
        }
        let digest = request_digest("desktop.cancel.status.v1", &job).map_err(|_| invalid())?;
        if self
            .last
            .as_ref()
            .is_some_and(|(prior, hash)| version < *prior || (version == *prior && digest != *hash))
        {
            return Err(invalid());
        }
        self.last = Some((version, digest));
        if !active {
            self.terminal = Some(job.execution_state.clone());
        }
        if !self.sent && matches!(job.execution_state.as_str(), "queued" | "running") {
            self.action = Some((
                Uuid::new_v4().to_string(),
                wire.version.clone(),
                Instant::now(),
            ));
        }
        Ok(CancellationReview {
            version: wire.version,
            confirmation: self.action.as_ref().map(|a| a.0.clone()),
            receipt: OrderReceipt {
                invocation_id: job.invocation_id,
                job_id: job.job_id,
                reserved: job.reserved.0.to_string(),
                charge: job.charge.map(|m| m.0.to_string()),
                execution: job.execution_state,
                settlement: job.settlement_state,
            },
        })
    }
}

struct Access {
    client: Client,
    auth: header::HeaderValue,
    key: TextResultKey,
    token: Uuid,
}
fn access(host: &mut Host, reference: &str, key: TextResultKey, token: Uuid) -> Result<Access> {
    let (client, auth, service) = personal_jobs::cancel_session(host, reference)?;
    personal_order::order_limits(&host.root, &service, &key)?;
    Ok(Access {
        client,
        auth,
        key,
        token,
    })
}

pub(crate) async fn review(
    handle: String,
    reference: String,
    key: TextResultKey,
) -> Result<CancellationReview> {
    let (h, r) = (handle.clone(), reference.clone());
    let a = actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&h)?;
        personal_jobs::cancel_session(host, &r)?;
        let token = host.cancel_state.start(&key)?;
        access(host, &r, key, token)
    })
    .await?;
    send(handle, reference, a, None).await
}
pub(crate) async fn request(
    handle: String,
    reference: String,
    confirmation: String,
    confirmed: bool,
) -> Result<CancellationReview> {
    let (h, r) = (handle.clone(), reference.clone());
    let (a, version) = actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&h)?;
        personal_jobs::cancel_session(host, &r)?;
        let (key, token, version) = host.cancel_state.consume(&confirmation, confirmed)?;
        Ok((access(host, &r, key, token)?, version))
    })
    .await?;
    send(handle, reference, a, Some(version)).await
}

async fn send(
    handle: String,
    reference: String,
    a: Access,
    version: Option<String>,
) -> Result<CancellationReview> {
    let mut url = account::profile()?.0;
    let route = path(&a.key)?;
    let req = if let Some(version) = version {
        url.set_path(&format!("{route}/cancel"));
        a.client.post(url).header("idempotency-key",Uuid::new_v4().to_string())
            .header("x-orange-expected-job-version",version)
            .header(header::CONTENT_TYPE,"application/json")
            .body(serde_json::json!({"user_id":a.key.user_id,"owner_id":a.key.owner_id,"consent":"cancel_personal_text_v1"}).to_string())
    } else {
        url.set_path(&route);
        a.client.get(url)
    };
    let mut res = req
        .header(header::AUTHORIZATION, a.auth)
        .header(header::ACCEPT, "application/json")
        .send()
        .await
        .map_err(|_| failure("CANCEL_UNCONFIRMED"))?;
    match res.status().as_u16() {
        200 => (),
        401 | 403 => return Err(failure("ACCOUNT_KEY_INACTIVE")),
        404 => return Err(failure("CANCEL_NOT_VISIBLE")),
        412 => return Err(failure("CANCEL_STALE")),
        _ => return Err(failure("CANCEL_UNCONFIRMED")),
    }
    const LIMIT: usize = 16384;
    if res.content_length().is_some_and(|v| v > LIMIT as u64)
        || res
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.split(';').next())
            != Some("application/json")
        || !res
            .headers()
            .get_all(header::CACHE_CONTROL)
            .iter()
            .filter_map(|v| v.to_str().ok())
            .flat_map(|s| s.split(','))
            .any(|s| s.trim().eq_ignore_ascii_case("no-store"))
    {
        return Err(invalid());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = res
        .chunk()
        .await
        .map_err(|_| failure("CANCEL_UNCONFIRMED"))?
    {
        if chunk.len() > LIMIT - bytes.len() {
            return Err(invalid());
        }
        bytes.extend_from_slice(&chunk);
    }
    let body: Snapshot = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
    actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let (_, _, service) = personal_jobs::cancel_session(host, &reference)?;
        let (budget, maximum) = personal_order::order_limits(&host.root, &service, &a.key)?;
        host.cancel_state.accept(a.token, body, &budget, maximum)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn key() -> TextResultKey {
        TextResultKey {
            user_id: "alice".into(),
            owner_id: "personal".into(),
            invocation_id: "original".into(),
            job_id: "job".into(),
        }
    }
    fn snapshot(version: &str, phase: &str) -> Snapshot {
        serde_json::from_value(json!({
            "user_id":"alice","owner_id":"personal","version":version,
            "job":{"job_id":"job","root_budget_id":"root","invocation_id":"original",
                   "execution_state":phase,"settlement_state":"pending","reserved":"260","charge":null}
        })).expect("wire")
    }

    #[test]
    fn consent_is_one_use_even_if_the_reply_is_lost() {
        let mut state = State::default();
        let ticket = state.start(&key()).expect("select");
        let first = state
            .accept(ticket, snapshot("7", "queued"), "root", 260)
            .expect("review");
        let code = first.confirmation.expect("confirmation");
        assert!(state.consume(&code, false).is_err());
        assert!(state.consume(&code, true).is_err());
        let ticket = state.start(&key()).expect("refresh");
        let fresh = state
            .accept(ticket, snapshot("8", "running"), "root", 260)
            .expect("running");
        let code = fresh.confirmation.expect("new decision");
        let (_, post, version) = state.consume(&code, true).expect("one post");
        assert_eq!(version, "8");
        assert!(state.consume(&code, true).is_err());
        let read = state.start(&key()).expect("reconcile");
        assert!(
            state
                .accept(post, snapshot("9", "cancelling"), "root", 260)
                .is_err()
        );
        let view = state
            .accept(read, snapshot("8", "running"), "root", 260)
            .expect("unchanged");
        assert!(view.confirmation.is_none());
        let mut other = key();
        other.job_id = "x".into();
        assert!(state.start(&other).is_err());
    }

    #[test]
    fn stale_or_changed_results_cannot_replace_a_newer_review() {
        let mut state = State::default();
        let first = state.start(&key()).expect("first");
        let next = state.start(&key()).expect("next");
        assert!(
            state
                .accept(first, snapshot("2", "queued"), "root", 260)
                .is_err()
        );
        let pending = state
            .accept(next, snapshot("3", "cancelling"), "root", 260)
            .expect("pending");
        assert!(pending.confirmation.is_none());
        for bad in [
            snapshot("3", "running"),
            snapshot("2", "queued"),
            snapshot("04", "queued"),
            snapshot("4", "unknown"),
        ] {
            let t = state.start(&key()).expect("same");
            assert!(state.accept(t, bad, "root", 260).is_err());
            assert!(state.action.is_none());
        }
        let mut success = snapshot("5", "succeeded");
        success.job.charge = Some(serde_json::from_value(json!("121")).expect("amount"));
        success.job.settlement_state = "settled".into();
        let t = state.start(&key()).expect("terminal");
        let result = state
            .accept(t, success, "root", 260)
            .expect("actual charge");
        assert_eq!(result.receipt.charge.as_deref(), Some("121"));
        assert!(result.confirmation.is_none());
        let t = state.start(&key()).expect("same order");
        assert!(
            state
                .accept(t, snapshot("6", "running"), "root", 260)
                .is_err()
        );
        assert!(state.action.is_none());
    }

    #[test]
    fn wrong_identity_budget_amount_and_expired_decision_cannot_cancel() {
        let mut state = State::default();
        for field in [
            "user_id",
            "owner_id",
            "job_id",
            "root_budget_id",
            "invocation_id",
            "charge",
            "reserved",
            "smaller_hold",
        ] {
            let mut bad = snapshot("1", "queued");
            match field {
                "user_id" => bad.user_id = "bob".into(),
                "owner_id" => bad.owner_id = "someone".into(),
                "job_id" => bad.job.job_id = "other".into(),
                "root_budget_id" => bad.job.root_budget_id = "other".into(),
                "invocation_id" => bad.job.invocation_id = "other".into(),
                "charge" => {
                    bad.job.charge = Some(serde_json::from_value(json!("1")).expect("amount"))
                }
                "smaller_hold" => {
                    bad.job.reserved = serde_json::from_value(json!("259")).expect("amount")
                }
                _ => bad.job.reserved = serde_json::from_value(json!("261")).expect("amount"),
            }
            let t = state.start(&key()).expect("select");
            assert!(state.accept(t, bad, "root", 260).is_err());
        }
        let t = state.start(&key()).expect("select");
        let valid = state
            .accept(t, snapshot("1", "queued"), "root", 260)
            .expect("valid");
        state.action.as_mut().expect("one action").2 -= Duration::from_secs(61);
        assert!(
            state
                .consume(&valid.confirmation.expect("review"), true)
                .is_err()
        );
        for id in ["..", "a/b", "x?a", "%2f", ""] {
            let mut invalid = key();
            invalid.invocation_id = id.into();
            assert!(path(&invalid).is_err());
        }
    }
}
