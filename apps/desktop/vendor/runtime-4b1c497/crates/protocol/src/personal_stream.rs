//! Transient output is never a committed response. Each observation carries
//! the latest prefix and a durable event watermark, not a concatenation hint.
use crate::{JobView, personal_result::result_id};
use serde::{Deserialize, Serialize};

pub const PREVIEW_LIMIT: usize = 32 * 1024;

#[derive(Serialize, Deserialize, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Preview {
    pub sequence: String,
    pub text: String,
}
#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct Attempt {
    pub id: String,
    pub number: u16,
    pub state: String,
}
#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct Observation {
    pub user_id: String,
    pub owner_id: String,
    pub connection_generation: String,
    pub stream_id: String,
    pub seq: String,
    pub job_version: String,
    pub job: JobView,
    pub attempt: Option<Attempt>,
    pub temporary: Option<Preview>,
}

pub fn positive(value: &str) -> Option<i64> {
    let n = value.parse::<i64>().ok()?;
    (n > 0 && n.to_string() == value).then_some(n)
}

impl Observation {
    pub fn valid(&self) -> bool {
        let j = &self.job;
        if ![
            &self.user_id,
            &self.owner_id,
            &j.invocation_id,
            &j.job_id,
            &j.root_budget_id,
            &self.stream_id,
            &self.connection_generation,
        ]
        .into_iter()
        .all(|s| result_id(s))
            || positive(&self.seq).is_none()
            || positive(&self.job_version).is_none()
            || !matches!(
                j.execution_state.as_str(),
                "queued" | "running" | "cancelling" | "succeeded" | "failed" | "cancelled"
            )
            || !matches!(
                j.settlement_state.as_str(),
                "settled" | "reversed" | "pending"
            )
            || (j.settlement_state == "settled" && j.charge.is_none())
            || j.charge.is_some_and(|m| m.0.units() > j.reserved.0.units())
            || (matches!(
                j.execution_state.as_str(),
                "queued" | "running" | "cancelling"
            ) && (j.charge.is_some() || j.settlement_state != "pending"))
        {
            return false;
        }
        if let Some(a) = &self.attempt
            && (!result_id(&a.id)
                || !(1..=3).contains(&a.number)
                || !matches!(
                    a.state.as_str(),
                    "offered" | "started" | "closed" | "unknown" | "rejected"
                ))
        {
            return false;
        }
        self.temporary.as_ref().is_none_or(|p| {
            j.execution_state == "running"
                && self.attempt.as_ref().is_some_and(|a| a.state == "started")
                && !p.text.is_empty()
                && p.text.len() <= PREVIEW_LIMIT
                && positive(&p.sequence).is_some_and(|n| n <= PREVIEW_LIMIT as i64)
        })
    }
}
