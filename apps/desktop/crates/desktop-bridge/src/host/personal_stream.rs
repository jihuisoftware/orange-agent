//! Separate durable cursor, in-memory attempt watermark and connection UUID.
//! Only content digests survive between reads. No text goes into SQLite.
use super::{account, failure, personal_jobs, personal_order, personal_result};
use crate::{
    actor,
    api::{
        host::BridgeError,
        personal_order::OrderReceipt,
        personal_result::{TextAnswer, TextResultKey},
        personal_stream::LiveTextFrame,
    },
};
use orange_protocol::{
    personal_result::result_id,
    personal_stream::{Observation, PREVIEW_LIMIT, positive},
    request_digest,
};
use reqwest::header;
use sha2::{Digest, Sha256};
use uuid::Uuid;
type Result<T> = std::result::Result<T, BridgeError>;
fn invalid() -> BridgeError {
    failure("STREAM_RESPONSE_INVALID")
}
fn stale() -> BridgeError {
    failure("STREAM_SESSION_CHANGED")
}

#[derive(Default)]
pub(super) struct State {
    generation: Option<Uuid>,
    ticket: Option<Uuid>,
    key: Option<TextResultKey>,
    last: Option<Watermark>,
}
struct Watermark {
    stream: String,
    seq: i64,
    revision: i64,
    job_digest: String,
    terminal: Option<String>,
    attempt: Option<(String, u16)>,
    prefix: Option<(i64, usize, [u8; 32])>,
    commit: Option<(String, String)>,
}
impl State {
    fn start(&mut self, key: &TextResultKey) -> Result<(Uuid, Uuid)> {
        if ![&key.user_id, &key.owner_id, &key.invocation_id, &key.job_id]
            .into_iter()
            .all(|s| result_id(s))
        {
            return Err(invalid());
        }
        if self.key.as_ref().is_some_and(|k| {
            k.job_id != key.job_id
                || k.invocation_id != key.invocation_id
                || k.user_id != key.user_id
                || k.owner_id != key.owner_id
        }) {
            return Err(stale());
        }
        self.key = Some(key.clone());
        let ticket = Uuid::new_v4();
        self.ticket = Some(ticket);
        Ok((*self.generation.get_or_insert_with(Uuid::new_v4), ticket))
    }

    fn watermark(
        &self,
        ticket: Uuid,
        value: &Observation,
        budget: &str,
        maximum: i64,
        committed: Option<&TextAnswer>,
    ) -> Result<(Watermark, bool)> {
        if self.ticket != Some(ticket) {
            return Err(stale());
        }
        let key = self.key.as_ref().ok_or_else(stale)?;
        if !value.valid()
            || self.generation.ok_or_else(stale)?.to_string() != value.connection_generation
            || value.user_id != key.user_id
            || value.owner_id != key.owner_id
            || value.job.job_id != key.job_id
            || value.job.invocation_id != key.invocation_id
            || value.job.root_budget_id != budget
            || value.job.reserved.0.units() != maximum
        {
            return Err(invalid());
        }
        let job = &value.job;
        let mut next = Watermark {
            stream: value.stream_id.clone(),
            seq: positive(&value.seq).ok_or_else(invalid)?,
            revision: positive(&value.job_version).ok_or_else(invalid)?,
            job_digest: request_digest("personal-stream-job.v1", job).map_err(|_| invalid())?,
            terminal: matches!(
                job.execution_state.as_str(),
                "succeeded" | "cancelled" | "failed"
            )
            .then(|| job.execution_state.clone()),
            attempt: value.attempt.as_ref().map(|a| (a.id.clone(), a.number)),
            prefix: None,
            commit: committed
                .map(|a| (a.commit_id.clone(), a.text_sha256.clone()))
                .or_else(|| self.last.as_ref().and_then(|last| last.commit.clone())),
        };
        let mut reset = next.attempt.as_ref().is_some_and(|(_, n)| *n > 1);
        if let Some(old) = &self.last {
            if old.stream != next.stream
                || next.seq < old.seq
                || next.revision < old.revision
                || (old.revision == next.revision && next.job_digest != old.job_digest)
                || (old.terminal.is_some() && old.terminal != next.terminal)
                || (old.commit.is_some() && old.commit != next.commit)
            {
                return Err(invalid());
            }
            if let Some((id, number)) = &old.attempt {
                let (new_id, new_number) = next.attempt.as_ref().ok_or_else(invalid)?;
                if new_number < number || (new_id == id) != (new_number == number) {
                    return Err(invalid());
                }
                reset = new_number > number;
                if reset && next.seq == old.seq {
                    return Err(invalid());
                }
                if !reset {
                    next.prefix = old.prefix;
                }
            }
        }
        if let Some(p) = &value.temporary {
            let sequence = positive(&p.sequence).ok_or_else(invalid)?;
            if let Some((prior, bytes, digest)) = next.prefix {
                let prefix = p.text.get(..bytes).ok_or_else(invalid)?;
                if sequence < prior
                    || (sequence == prior) != (bytes == p.text.len())
                    || <[u8; 32]>::from(Sha256::digest(prefix.as_bytes())) != digest
                {
                    return Err(invalid());
                }
            }
            next.prefix = Some((
                sequence,
                p.text.len(),
                Sha256::digest(p.text.as_bytes()).into(),
            ));
        }
        Ok((next, reset))
    }

    // Once an authenticated read reports success, even an interrupted body read
    // must fence older previews. Only identifiers and hashes live in this state.
    fn expect_commit(
        &mut self,
        ticket: Uuid,
        value: &Observation,
        budget: &str,
        maximum: i64,
    ) -> Result<()> {
        if value.job.execution_state != "succeeded" {
            return Err(invalid());
        }
        let (next, _) = self.watermark(ticket, value, budget, maximum, None)?;
        self.last = Some(next);
        Ok(())
    }

    fn accept(
        &mut self,
        ticket: Uuid,
        value: Observation,
        budget: &str,
        maximum: i64,
        committed: Option<TextAnswer>,
    ) -> Result<LiveTextFrame> {
        if (value.job.execution_state == "succeeded") != committed.is_some() {
            return Err(invalid());
        }
        let (next, reset) = self.watermark(ticket, &value, budget, maximum, committed.as_ref())?;
        self.ticket = None;
        let job = value.job;
        self.last = Some(next);
        Ok(LiveTextFrame {
            receipt: OrderReceipt {
                invocation_id: job.invocation_id,
                job_id: job.job_id,
                reserved: job.reserved.0.to_string(),
                charge: job.charge.map(|m| m.0.to_string()),
                execution: job.execution_state,
                settlement: job.settlement_state,
            },
            stream_id: value.stream_id,
            event_seq: value.seq,
            version: value.job_version,
            connection_generation: value.connection_generation,
            attempt_number: value.attempt.as_ref().map(|a| a.number),
            attempt_id: value.attempt.map(|a| a.id),
            attempt_reset: reset,
            preview_seq: value.temporary.as_ref().map(|p| p.sequence.clone()),
            temporary: value.temporary.map(|p| p.text),
            committed,
        })
    }
}

#[derive(Clone, Copy)]
enum Read {
    Status,
    Commit,
}

impl Read {
    fn transient(self, status: u16) -> Option<BridgeError> {
        match (self, status) {
            (Self::Status, 502..=504) => Some(failure("STREAM_STATUS_BUSY")),
            (Self::Commit, 502..=504) => Some(failure("STREAM_COMMIT_BUSY")),
            _ => None,
        }
    }
}

async fn read_once(request: reqwest::RequestBuilder, stage: Read, limit: usize) -> Result<Vec<u8>> {
    let response = request
        .timeout(std::time::Duration::from_secs(2))
        .send()
        .await
        .map_err(|e| {
            if e.is_timeout() {
                failure(match stage {
                    Read::Status => "STREAM_STATUS_TIMEOUT",
                    Read::Commit => "STREAM_COMMIT_TIMEOUT",
                })
            } else {
                failure("STREAM_UNAVAILABLE")
            }
        })?;
    if let Some(error) = stage.transient(response.status().as_u16()) {
        return Err(error);
    }
    personal_result::checked_body(response, limit).await
}

pub(crate) async fn observe(
    handle: String,
    reference: String,
    key: TextResultKey,
) -> Result<LiveTextFrame> {
    let (h, r, k) = (handle.clone(), reference.clone(), key.clone());
    let (client, auth, generation, ticket) = actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&h)?;
        let (client, auth, service) = personal_jobs::stream_session(host, &r)?;
        personal_order::order_limits(&host.root, &service, &k)?;
        let (generation, ticket) = host.stream_state.start(&k)?;
        Ok((client, auth, generation, ticket))
    })
    .await?;
    let mut url = account::profile()?.0;
    let route = format!(
        "/api/v1/automation/text-stream/orders/{}/jobs/{}",
        key.invocation_id, key.job_id
    );
    url.set_path(&route);
    // Flutter owns the bounded recovery window, so each call issues at most
    // one GET per phase. Never repeat an order, an upload or a pairing here.
    let req = client
        .get(url.clone())
        .header(header::AUTHORIZATION, auth.clone())
        .header(header::ACCEPT, "application/json")
        .header("x-orange-connection-generation", generation.to_string());
    let bytes = read_once(req, Read::Status, PREVIEW_LIMIT * 6 + 8192).await?;
    let value: Observation = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
    let (value, committed) = if value.job.execution_state == "succeeded" {
        let (h, r, k) = (handle.clone(), reference.clone(), key.clone());
        let (value, client, auth) = actor::call(handle.clone(), move |registry, _| {
            let host = registry.current(&h)?;
            let (current, auth, service) = personal_jobs::stream_session(host, &r)?;
            let (budget, limit) = personal_order::order_limits(&host.root, &service, &k)?;
            host.stream_state
                .expect_commit(ticket, &value, &budget, limit)?;
            Ok((value, current, auth))
        })
        .await?;
        url.set_path(&format!("{route}/committed"));
        let req = client
            .get(url)
            .header(header::AUTHORIZATION, auth)
            .header(header::ACCEPT, "application/json");
        let bytes = read_once(req, Read::Commit, personal_result::MAX_WIRE).await?;
        (value, Some(personal_result::decode(&key, &bytes)?))
    } else {
        (value, None)
    };
    actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let (_, _, service) = personal_jobs::stream_session(host, &reference)?;
        let (budget, limit) = personal_order::order_limits(&host.root, &service, &key)?;
        host.stream_state
            .accept(ticket, value, &budget, limit, committed)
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
            owner_id: "p".into(),
            job_id: "job".into(),
            invocation_id: "inv".into(),
        }
    }
    fn frame(g: Uuid, number: u16, seq: i64, n: i64, text: &str) -> Observation {
        serde_json::from_value(json!({
            "user_id":"alice","owner_id":"p","connection_generation":g.to_string(),
            "stream_id":"stream","seq":seq.to_string(),"job_version":"2",
            "job":{"job_id":"job","root_budget_id":"budget","invocation_id":"inv",
                "execution_state":"running","settlement_state":"pending","reserved":"300","charge":null},
            "attempt":{"id":format!("attempt-{number}"),"number":number,"state":"started"},
            "temporary":{"sequence":n.to_string(),"text":text}
        })).expect("wire")
    }
    fn apply(state: &mut State, token: Uuid, wire: Observation) -> Result<LiveTextFrame> {
        state.accept(token, wire, "budget", 300, None)
    }
    #[test]
    fn duplicates_and_coalesced_prefixes_never_append_twice() {
        let mut s = State::default();
        for (n, text) in [(1, "橙"), (1, "橙"), (4, "橙子🍊")] {
            let (g, t) = s.start(&key()).expect("begin");
            let current = apply(&mut s, t, frame(g, 1, 7, n, text)).expect("current");
            assert_eq!(current.temporary.as_deref(), Some(text));
            assert!(!current.attempt_reset);
        }
        for (event, n, text) in [
            (6, 5, "橙子🍊!"),
            (7, 3, "橙"),
            (7, 4, "different"),
            (7, 5, "橙子🍎"),
            (7, 5, "橙子🍊"),
        ] {
            let (g, t) = s.start(&key()).expect("begin");
            assert!(apply(&mut s, t, frame(g, 1, event, n, text)).is_err());
        }
    }
    #[test]
    fn reset_replaces_the_attempt_and_rejects_late_frames() {
        let mut s = State::default();
        let (g, t) = s.start(&key()).expect("read");
        apply(&mut s, t, frame(g, 1, 2, 2, "old")).expect("first");
        let (_, stale) = s.start(&key()).expect("old ticket");
        let (_, next) = s.start(&key()).expect("fresh");
        assert!(apply(&mut s, stale, frame(g, 1, 2, 3, "older")).is_err());
        let current = apply(&mut s, next, frame(g, 2, 3, 1, "new")).expect("replacement");
        assert!(current.attempt_reset);
        assert_eq!(current.temporary.as_deref(), Some("new"));
        let (_, late) = s.start(&key()).expect("late");
        assert!(apply(&mut s, late, frame(g, 1, 4, 4, "older")).is_err());
        let (_, lost) = s.start(&key()).expect("disconnected");
        let mut reconnected = State::default();
        let (new, t) = reconnected.start(&key()).expect("new connection");
        assert_ne!(g, new);
        assert!(apply(&mut reconnected, lost, frame(g, 2, 3, 1, "new")).is_err());
        assert!(apply(&mut reconnected, t, frame(g, 2, 3, 1, "new")).is_err());
    }
    #[test]
    fn cancellation_and_committed_empty_response_are_not_previews() {
        let mut s = State::default();
        let (g, t) = s.start(&key()).expect("begin");
        let mut w = frame(g, 1, 5, 1, "temporary");
        apply(&mut s, t, w.clone()).expect("temporary");
        let (_, t) = s.start(&key()).expect("next");
        w.job.execution_state = "cancelling".into();
        w.job_version = "3".into();
        w.seq = "6".into();
        assert!(apply(&mut s, t, w.clone()).is_err());
        w.temporary = None;
        let (_, t) = s.start(&key()).expect("no preview");
        assert!(
            apply(&mut s, t, w)
                .expect("cancel pending")
                .temporary
                .is_none()
        );
        let mut s = State::default();
        let (g, t) = s.start(&key()).expect("fresh");
        let mut done = frame(g, 1, 6, 1, "x");
        done.job.execution_state = "succeeded".into();
        done.temporary = None;
        assert!(apply(&mut s, t, done.clone()).is_err());
        let (_, t) = s.start(&key()).expect("final");
        let answer = TextAnswer {
            commit_id: "commit".into(),
            text: String::new(),
            text_sha256: hex::encode(Sha256::digest(b"")),
        };
        let current = s
            .accept(t, done, "budget", 300, Some(answer))
            .expect("committed");
        assert!(current.temporary.is_none() && current.committed.expect("body").text.is_empty());
        let (_, t) = s.start(&key()).expect("late");
        assert!(apply(&mut s, t, frame(g, 1, 8, 2, "late")).is_err());
    }
    #[test]
    fn a_missing_body_cannot_reopen_previews_or_rewrite_a_verified_commit() {
        let mut s = State::default();
        let (g, t) = s.start(&key()).expect("read");
        apply(&mut s, t, frame(g, 1, 5, 1, "draft")).expect("prefix");
        let (_, t) = s.start(&key()).expect("succeeded");
        let mut done = frame(g, 1, 6, 1, "draft");
        done.temporary = None;
        done.job.execution_state = "succeeded".into();
        done.job_version = "3".into();
        assert!(s.expect_commit(t, &done, "other", 300).is_err());
        let mut foreign = done.clone();
        foreign.job.job_id = "elsewhere".into();
        assert!(s.expect_commit(t, &foreign, "budget", 300).is_err());
        s.expect_commit(t, &done, "budget", 300)
            .expect("body read pending");
        let (_, new) = s.start(&key()).expect("retry after 503");
        assert!(s.expect_commit(t, &done, "budget", 300).is_err());
        let mut late = frame(g, 1, 7, 2, "draft copy");
        late.job_version = "4".into();
        assert!(apply(&mut s, new, late).is_err());
        let (_, new) = s.start(&key()).expect("fresh read");
        let answer = TextAnswer {
            commit_id: "published".into(),
            text: "verified".into(),
            text_sha256: hex::encode(Sha256::digest(b"verified")),
        };
        s.expect_commit(new, &done, "budget", 300)
            .expect("new observation");
        assert!(
            s.accept(t, done.clone(), "budget", 300, Some(answer.clone()))
                .is_err()
        );
        s.accept(new, done.clone(), "budget", 300, Some(answer.clone()))
            .expect("verified");
        let (_, next) = s.start(&key()).expect("check again");
        s.expect_commit(next, &done, "budget", 300)
            .expect("same job");
        let other = TextAnswer {
            commit_id: "changed".into(),
            ..answer
        };
        assert!(s.accept(next, done, "budget", 300, Some(other)).is_err());
    }
    #[test]
    fn only_transient_read_statuses_offer_recovery() {
        for phase in [Read::Status, Read::Commit] {
            for status in 100..=599 {
                let issue = phase.transient(status);
                assert_eq!(issue.is_some(), matches!(status, 502..=504));
                if let Some(error) = issue {
                    assert_eq!(
                        error.code,
                        match phase {
                            Read::Status => "STREAM_STATUS_BUSY",
                            Read::Commit => "STREAM_COMMIT_BUSY",
                        }
                    );
                }
            }
        }
    }
    #[test]
    fn identity_and_budget_mismatch_never_become_visible() {
        let mut s = State::default();
        let (g, t) = s.start(&key()).expect("read");
        let mut unrelated = frame(g, 1, 2, 1, "x");
        unrelated.user_id = "bob".into();
        assert!(apply(&mut s, t, unrelated).is_err());
        let (_, t) = s.start(&key()).expect("next");
        assert!(
            s.accept(t, frame(g, 1, 2, 1, "x"), "other", 300, None)
                .is_err()
        );
        let (_, t) = s.start(&key()).expect("next");
        assert!(
            s.accept(t, frame(g, 1, 2, 1, "x"), "budget", 299, None)
                .is_err()
        );
        let (_, t) = s.start(&key()).expect("next");
        assert!(
            s.accept(t, frame(g, 1, 2, 1, "x"), "budget", 301, None)
                .is_err()
        );
        let mut k = key();
        k.invocation_id = "another".into();
        assert!(s.start(&k).is_err());
    }
}
