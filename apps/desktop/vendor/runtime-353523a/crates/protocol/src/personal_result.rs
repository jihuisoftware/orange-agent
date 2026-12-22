//! A committed answer is plain, untrusted display text. No tool, usage,
//! storage, credential or input fields may cross this boundary.
use crate::{canonical::parse_tool_arguments, model::ResponseCandidate, request_digest, valid_id};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const MAX_BYTES: usize = 1024 * 1024;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PersonalTextResult {
    pub user_id: String,
    pub owner_id: String,
    pub invocation_id: String,
    pub job_id: String,
    pub commit_id: String,
    pub text: String,
    pub text_sha256: String,
}

pub fn result_id(id: &str) -> bool {
    valid_id(id) && !matches!(id, "." | "..")
}

impl PersonalTextResult {
    /// Only project a worker response whose canonical digest matches the
    /// immutable commit. The caller separately verifies object bytes and ACL.
    pub fn project(
        user: &str,
        owner: &str,
        invocation: &str,
        job: &str,
        commit: &str,
        response_digest: &str,
        bytes: &[u8],
    ) -> Option<Self> {
        if bytes.len() > MAX_BYTES {
            return None;
        }
        let value = parse_tool_arguments(std::str::from_utf8(bytes).ok()?).ok()?;
        let c: ResponseCandidate = serde_json::from_value(value).ok()?;
        if !result_id(&c.response_id)
            || c.finish_reason != "stop"
            || !c.tool_calls.is_empty()
            || request_digest("worker.cpu.candidate.v1", &c).ok()? != response_digest
        {
            return None;
        }
        let output = Self {
            user_id: user.into(),
            owner_id: owner.into(),
            invocation_id: invocation.into(),
            job_id: job.into(),
            commit_id: commit.into(),
            text_sha256: hex::encode(Sha256::digest(c.text.as_bytes())),
            text: c.text,
        };
        output
            .matches(user, owner, invocation, job)
            .then_some(output)
    }

    pub fn matches(&self, user: &str, owner: &str, invocation: &str, job: &str) -> bool {
        self.user_id == user
            && self.owner_id == owner
            && self.invocation_id == invocation
            && self.job_id == job
            && [user, owner, invocation, job, &self.commit_id]
                .into_iter()
                .all(result_id)
            && self.text.len() <= MAX_BYTES
            && hex::encode(Sha256::digest(self.text.as_bytes())) == self.text_sha256
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};
    fn sample() -> Value {
        json!({"response_id":"r", "text":"<script>回答\n🟠</script>", "tool_calls":[],
            "native_usage":{"input_tokens":10,"output_tokens":7}, "finish_reason":"stop"})
    }
    fn project(input: &Value) -> Option<PersonalTextResult> {
        let digest = request_digest("worker.cpu.candidate.v1", input).expect("digest");
        PersonalTextResult::project(
            "u",
            "o",
            "i",
            "j",
            "c",
            &digest,
            &serde_json::to_vec(input).expect("encode"),
        )
    }
    #[test]
    fn binds_exact_text_and_personal_context() {
        let mut r = project(&sample()).expect("accepted answer");
        assert_eq!(r.text, sample()["text"]);
        assert!(r.matches("u", "o", "i", "j"));
        for (u, o, i, j) in [
            ("v", "o", "i", "j"),
            ("u", "p", "i", "j"),
            ("u", "o", "x", "j"),
            ("u", "o", "i", "y"),
        ] {
            assert!(!r.matches(u, o, i, j));
        }
        let mut wire = serde_json::to_value(&r).expect("serialize");
        assert_eq!(wire.as_object().expect("object").len(), 7);
        for k in ["response_id", "native_usage", "tool_calls", "finish_reason"] {
            assert!(wire.get(k).is_none());
        }
        wire["url"] = json!("unexpected");
        assert!(serde_json::from_value::<PersonalTextResult>(wire).is_err());
        r.text.push(' ');
        assert!(!r.matches("u", "o", "i", "j"));
    }
    #[test]
    fn rejects_inconsistent_or_active_payloads() {
        for (k, v) in [
            ("response_id", json!("..")),
            ("finish_reason", json!("tool_calls")),
            (
                "tool_calls",
                json!([{"id":"a","name":"run","arguments":{}}]),
            ),
            ("prompt", json!("private")),
        ] {
            let mut c = sample();
            c[k] = v;
            assert!(project(&c).is_none());
        }
        let v = sample();
        let digest = request_digest("worker.cpu.candidate.v1", &v).expect("digest");
        let duplicate = v.to_string().replacen('{', "{\"text\":\"another\",", 1);
        for bytes in [duplicate.as_bytes(), &[255], &vec![b' '; MAX_BYTES + 1]] {
            assert!(PersonalTextResult::project("u", "o", "i", "j", "c", &digest, bytes).is_none());
        }
        let bytes = serde_json::to_vec(&v).expect("bytes");
        assert!(
            PersonalTextResult::project("u", "o", "i", "j", "c", &"0".repeat(64), &bytes).is_none()
        );
        assert!(PersonalTextResult::project("u", "o", ".", "j", "c", &digest, &bytes).is_none());
    }
}
