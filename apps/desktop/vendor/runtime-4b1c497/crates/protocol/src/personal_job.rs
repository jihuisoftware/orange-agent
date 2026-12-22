//! Read-only recovery for a submitted personal Job. A bookmark never grants access.
//! Callers supply a verified server binding and current personal session on each
//! read. Do not persist cookies, return cached amounts, or submit on a read error.
use crate::{JobView, request_digest, valid_digest, valid_id};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy)]
pub struct PersonalSession<'a> {
    pub service_sha256: &'a str,
    pub user_id: &'a str,
    pub personal_owner_id: &'a str,
    /// Process-local nonce. Replace on logout, revocation or reconnect.
    pub generation: u64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JobBookmark {
    service_sha256: String,
    user_id: String,
    owner_id: String,
    job_id: String,
    root_budget_id: String,
    invocation_id: String,
    last: Option<Observed>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Observed {
    version: String,
    digest: String,
}

pub struct StatusRead {
    generation: u64,
    binding: String,
    path: String,
}

impl StatusRead {
    pub fn path(&self) -> &str {
        &self.path
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum RecoveryError {
    InvalidBookmark,
    SessionChanged,
    DifferentJob,
    InvalidStatus,
    OlderStatus,
    ConflictingStatus,
}

fn revision(value: &str) -> Option<i64> {
    let n = value.parse::<i64>().ok()?;
    (n > 0 && n.to_string() == value).then_some(n)
}

fn id(value: &str) -> bool {
    valid_id(value) && !matches!(value, "." | "..")
}

impl JobBookmark {
    pub fn submitted(session: PersonalSession<'_>, job: &JobView) -> Result<Self, RecoveryError> {
        let value = Self {
            service_sha256: session.service_sha256.into(),
            user_id: session.user_id.into(),
            owner_id: session.personal_owner_id.into(),
            job_id: job.job_id.clone(),
            root_budget_id: job.root_budget_id.clone(),
            invocation_id: job.invocation_id.clone(),
            last: None,
        };
        value.read(session)?;
        Ok(value)
    }

    /// Only a relative path for GET on the authenticated service. A bookmark
    /// cannot contain a hostname, a redirect target or an authorization header.
    pub fn read(&self, session: PersonalSession<'_>) -> Result<StatusRead, RecoveryError> {
        if !valid_digest(&self.service_sha256)
            || [
                &self.user_id,
                &self.owner_id,
                &self.job_id,
                &self.root_budget_id,
                &self.invocation_id,
            ]
            .into_iter()
            .any(|v| !id(v))
            || self
                .last
                .as_ref()
                .is_some_and(|o| revision(&o.version).is_none() || !valid_digest(&o.digest))
        {
            return Err(RecoveryError::InvalidBookmark);
        }
        if session.generation == 0
            || session.service_sha256 != self.service_sha256
            || session.user_id != self.user_id
            || session.personal_owner_id != self.owner_id
        {
            return Err(RecoveryError::SessionChanged);
        }
        let binding = request_digest(
            "personal-job-recovery-v1",
            &(
                &self.service_sha256,
                &self.user_id,
                &self.owner_id,
                &self.job_id,
                &self.root_budget_id,
                &self.invocation_id,
            ),
        )
        .map_err(|_| RecoveryError::InvalidBookmark)?;
        Ok(StatusRead {
            generation: session.generation,
            binding,
            path: format!("/api/v1/owners/{}/jobs/{}", self.owner_id, self.job_id),
        })
    }

    /// Invoke only on a fresh authorized 200 response. Never pass an error body
    /// or a stale locally stored value. Persist the bookmark after success.
    pub fn accept(
        &mut self,
        session: PersonalSession<'_>,
        request: StatusRead,
        version: &str,
        status: JobView,
    ) -> Result<JobView, RecoveryError> {
        let current = self.read(session)?;
        if current.generation != request.generation || current.binding != request.binding {
            return Err(RecoveryError::SessionChanged);
        }
        if status.job_id != self.job_id
            || status.root_budget_id != self.root_budget_id
            || status.invocation_id != self.invocation_id
        {
            return Err(RecoveryError::DifferentJob);
        }
        let next = revision(version).ok_or(RecoveryError::InvalidStatus)?;
        if !matches!(
            status.execution_state.as_str(),
            "queued" | "running" | "cancelling" | "succeeded" | "failed" | "cancelled"
        ) || !matches!(
            status.settlement_state.as_str(),
            "pending" | "settled" | "reversed"
        ) || (status.settlement_state == "settled" && status.charge.is_none())
        {
            return Err(RecoveryError::InvalidStatus);
        }
        let digest = request_digest("personal-job-status-v1", &status)
            .map_err(|_| RecoveryError::InvalidStatus)?;
        if let Some(previous) = &self.last {
            let old = revision(&previous.version).ok_or(RecoveryError::InvalidBookmark)?;
            if old > next {
                return Err(RecoveryError::OlderStatus);
            }
            if old == next && previous.digest != digest {
                return Err(RecoveryError::ConflictingStatus);
            }
        }
        self.last = Some(Observed {
            version: version.into(),
            digest,
        });
        Ok(status)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const SERVICE: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    fn session() -> PersonalSession<'static> {
        PersonalSession {
            service_sha256: SERVICE,
            user_id: "buyer",
            personal_owner_id: "account",
            generation: 1,
        }
    }
    fn job() -> JobView {
        serde_json::from_str(r#"{"job_id":"job-1","root_budget_id":"b","invocation_id":"i","execution_state":"running","settlement_state":"pending","reserved":"87","charge":null}"#).unwrap()
    }
    #[test]
    fn restart_keeps_only_identity_and_revision() {
        let mut b = JobBookmark::submitted(session(), &job()).unwrap();
        let request = b.read(session()).unwrap();
        assert_eq!(request.path(), "/api/v1/owners/account/jobs/job-1");
        b.accept(session(), request, "3", job()).unwrap();
        let bytes = serde_json::to_string(&b).unwrap();
        for key in [
            "cookie",
            "token",
            "charge",
            "reserved",
            "generation",
            "execution_state",
        ] {
            assert!(!bytes.contains(key));
        }
        let mut recovered: JobBookmark = serde_json::from_str(&bytes).unwrap();
        let new = PersonalSession {
            generation: 2,
            ..session()
        };
        recovered
            .accept(new, recovered.read(new).unwrap(), "3", job())
            .unwrap();
        assert_eq!(bytes, serde_json::to_string(&recovered).unwrap());
        let mut settled = job();
        settled.execution_state = "succeeded".into();
        settled.settlement_state = "settled".into();
        settled.charge = Some("42".to_string().try_into().unwrap());
        recovered
            .accept(new, recovered.read(new).unwrap(), "4", settled)
            .unwrap();
        assert!(matches!(
            recovered.accept(new, recovered.read(new).unwrap(), "3", job()),
            Err(RecoveryError::OlderStatus)
        ));
    }
    #[test]
    fn reject_context_change_and_late_reply() {
        let mut b = JobBookmark::submitted(session(), &job()).unwrap();
        for s in [
            PersonalSession {
                user_id: "other",
                ..session()
            },
            PersonalSession {
                personal_owner_id: "other",
                ..session()
            },
            PersonalSession {
                service_sha256: "other",
                ..session()
            },
            PersonalSession {
                generation: 0,
                ..session()
            },
        ] {
            assert!(matches!(b.read(s), Err(RecoveryError::SessionChanged)));
        }
        let old = b.read(session()).unwrap();
        assert!(matches!(
            b.accept(
                PersonalSession {
                    generation: 2,
                    ..session()
                },
                old,
                "8",
                job()
            ),
            Err(RecoveryError::SessionChanged)
        ));
        assert!(b.last.is_none());
    }
    #[test]
    fn untrusted_records_never_select_a_route() {
        for value in [
            "",
            "..",
            ".",
            "a/b",
            "%2e%2e",
            "a?key=1",
            "https://other",
            "a#b",
        ] {
            let mut bad = job();
            bad.job_id = value.into();
            assert!(JobBookmark::submitted(session(), &bad).is_err());
        }
        let b = JobBookmark::submitted(session(), &job()).unwrap();
        let mut doc = serde_json::to_value(b).unwrap();
        doc["action"] = "resubmit".into();
        assert!(serde_json::from_value::<JobBookmark>(doc).is_err());
    }
    #[test]
    fn reject_ambiguous_and_mismatched_replies_without_advancing() {
        let mut b = JobBookmark::submitted(session(), &job()).unwrap();
        b.accept(session(), b.read(session()).unwrap(), "5", job())
            .unwrap();
        let before = serde_json::to_vec(&b).unwrap();
        for version in ["+1", "01", "0", "-1", "", " 5", "9223372036854775808"] {
            assert!(matches!(
                b.accept(session(), b.read(session()).unwrap(), version, job()),
                Err(RecoveryError::InvalidStatus)
            ));
        }
        for key in [
            "job_id",
            "root_budget_id",
            "invocation_id",
            "execution_state",
            "settlement_state",
        ] {
            let mut reply = serde_json::to_value(job()).unwrap();
            reply[key] = "other".into();
            assert!(
                b.accept(
                    session(),
                    b.read(session()).unwrap(),
                    "6",
                    serde_json::from_value(reply).unwrap()
                )
                .is_err()
            );
        }
        let mut bad = job();
        bad.execution_state = "failed".into();
        assert!(matches!(
            b.accept(session(), b.read(session()).unwrap(), "5", bad),
            Err(RecoveryError::ConflictingStatus)
        ));
        assert_eq!(before, serde_json::to_vec(&b).unwrap());
    }
}
