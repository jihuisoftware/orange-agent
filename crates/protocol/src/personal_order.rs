//! A personal purchase approves a specific input, placement and **source split**.
//! Review is only a snapshot. The server rechecks every fact at reservation.
use crate::{
    InvocationPurpose, Money, SubmitJob,
    pricing::{TextPlacement, TextQuoteView},
    valid_digest, valid_id,
};
use orange_domain::text_price;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Sources {
    pub gift: Money,
    pub earned: Money,
    pub purchased: Money,
}
impl Sources {
    pub fn hold(self, maximum: Money) -> Option<Self> {
        let gift = self.gift.0.min(maximum.0);
        let rest = maximum.0.checked_sub(gift).ok()?;
        let earned = self.earned.0.min(rest);
        let purchased = rest.checked_sub(earned).ok()?;
        (purchased <= self.purchased.0).then_some(Self {
            gift: Money(gift),
            earned: Money(earned),
            purchased: Money(purchased),
        })
    }
    pub fn units(self) -> [i64; 3] {
        [
            self.gift.0.units(),
            self.earned.0.units(),
            self.purchased.0.units(),
        ]
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Terms {
    pub user_id: String,
    pub owner_id: String,
    pub input_version_id: String,
    pub input_sha256: String,
    pub quote: TextQuoteView,
    pub placement: TextPlacement,
    pub node_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selection: Option<crate::personal_sharing::Selection>,
    pub input_price: Money,
    pub output_price: Money,
    pub fee_bps: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Review {
    pub terms: Terms,
    pub observed_unix: String,
    pub budget_remaining: Money,
    pub available: Sources,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Consent {
    RemoteTextAndPersonalHoldV1,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Approval {
    pub terms: Terms,
    pub hold: Sources,
    pub consent: Consent,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReviewError {
    Invalid,
    Expired,
    Budget,
    Balance,
    DifferentAccount,
}

fn number(value: &str) -> Result<u64, ReviewError> {
    value
        .parse::<u64>()
        .ok()
        .filter(|v| v.to_string() == value && *v <= i64::MAX as u64)
        .ok_or(ReviewError::Invalid)
}
impl Terms {
    pub fn validate(&self) -> Result<(), ReviewError> {
        let q = &self.quote;
        if ![
            &self.user_id,
            &self.owner_id,
            &self.input_version_id,
            &self.node_id,
            &self.placement.model_version,
            &q.root_budget_id,
            &q.invocation_id,
            &q.quote_id,
            &q.price_version,
        ]
        .into_iter()
        .all(|s| valid_id(s) && !matches!(s.as_str(), "." | ".."))
            || ![
                &self.input_sha256,
                &q.request_projection_digest,
                &q.meter_profile_digest,
            ]
            .into_iter()
            .all(|s| valid_digest(s))
            || self
                .selection
                .as_ref()
                .is_some_and(|s| !s.valid() || self.node_id != s.alias())
            || !self.placement.valid()
            || self.fee_bps > 10000
            || number(&q.expires_at_unix)? == 0
            || !(1..=4096).contains(&number(&q.output_limit)?)
            || q.max_amount.0 > self.placement.max_amount.0
            || text_price(
                number(&q.input_units)?,
                number(&q.output_limit)?,
                self.input_price.0,
                self.output_price.0,
            )
            .ok()
                != Some(q.max_amount.0)
        {
            return Err(ReviewError::Invalid);
        }
        Ok(())
    }
}
impl Review {
    /// Use elapsed time since *starting* the review request, including transit.
    /// Both server timestamps are floored, so discard the uncertain second.
    pub fn remaining(
        &self,
        elapsed: std::time::Duration,
    ) -> Result<std::time::Duration, ReviewError> {
        let ttl = number(&self.terms.quote.expires_at_unix)?
            .checked_sub(number(&self.observed_unix)?)
            .ok_or(ReviewError::Expired)?;
        if ttl > 60 {
            return Err(ReviewError::Invalid);
        }
        std::time::Duration::from_secs(ttl.saturating_sub(1))
            .checked_sub(elapsed)
            .filter(|d| !d.is_zero())
            .ok_or(ReviewError::Expired)
    }
    pub fn preview(
        &self,
        user: &str,
        owner: &str,
        elapsed: std::time::Duration,
    ) -> Result<Sources, ReviewError> {
        self.terms.validate()?;
        if self.terms.user_id != user || self.terms.owner_id != owner {
            return Err(ReviewError::DifferentAccount);
        }
        self.remaining(elapsed)?;
        let max = self.terms.quote.max_amount;
        if self.budget_remaining.0 < max.0 {
            return Err(ReviewError::Budget);
        }
        self.available.hold(max).ok_or(ReviewError::Balance)
    }
}
impl Approval {
    pub fn submission(&self) -> Result<SubmitJob, ReviewError> {
        self.terms.validate()?;
        let q = &self.terms.quote;
        if self.hold.hold(q.max_amount) != Some(self.hold) {
            return Err(ReviewError::Invalid);
        }
        Ok(SubmitJob {
            quote_id: q.quote_id.clone(),
            root_budget_id: q.root_budget_id.clone(),
            invocation_id: q.invocation_id.clone(),
            request_projection_digest: q.request_projection_digest.clone(),
            purpose: InvocationPurpose::Primary,
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UploadConsent {
    UploadSingleMessageForQuoteV1,
}

/// This DTO deliberately has no arbitrary file references, tools or history.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Prepare {
    pub user_id: String,
    pub owner_id: String,
    pub invocation_id: String,
    pub root_budget_id: String,
    pub price_version: String,
    pub placement: TextPlacement,
    pub output_limit: u32,
    pub prompt: String,
    pub consent: UploadConsent,
}
impl Prepare {
    pub fn input(&self) -> Result<Vec<u8>, ReviewError> {
        if self.prompt.trim().is_empty()
            || self.prompt.len() > 65536
            || !self.placement.valid()
            || ![
                &self.user_id,
                &self.owner_id,
                &self.invocation_id,
                &self.root_budget_id,
                &self.price_version,
                &self.placement.model_version,
            ]
            .into_iter()
            .all(|v| valid_id(v) && !matches!(v.as_str(), "." | ".."))
        {
            return Err(ReviewError::Invalid);
        }
        let request = crate::model::GenerateRequest {
            invocation_id: self.invocation_id.clone(),
            model_version: self.placement.model_version.clone(),
            messages: vec![crate::model::Message::plain(
                crate::model::Role::User,
                self.prompt.clone(),
            )],
            tools: vec![],
            max_output_tokens: self.output_limit,
        };
        request.validate().map_err(|_| ReviewError::Invalid)?;
        let bytes = serde_json::to_vec(&request).map_err(|_| ReviewError::Invalid)?;
        if bytes.len() > crate::pricing::MAX_QUOTE_REQUEST_BYTES {
            return Err(ReviewError::Invalid);
        }
        Ok(bytes)
    }
    pub fn matches(&self, terms: &Terms) -> Result<(), ReviewError> {
        use sha2::{Digest, Sha256};
        terms.validate()?;
        let q = &terms.quote;
        if self.user_id != terms.user_id || self.owner_id != terms.owner_id {
            return Err(ReviewError::DifferentAccount);
        }
        if self.invocation_id != q.invocation_id
            || self.root_budget_id != q.root_budget_id
            || self.price_version != q.price_version
            || self.placement != terms.placement
            || self.output_limit.to_string() != q.output_limit
            || hex::encode(Sha256::digest(self.input()?)) != terms.input_sha256
        {
            return Err(ReviewError::Invalid);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn money(n: i64) -> Money {
        Money(orange_domain::Credits::new(n).expect("valid credit fixture"))
    }
    fn sources(g: i64, e: i64, p: i64) -> Sources {
        Sources {
            gift: money(g),
            earned: money(e),
            purchased: money(p),
        }
    }
    fn sample() -> Review {
        Review {
            terms: Terms {
                selection: None,
                user_id: "user".into(),
                owner_id: "owner".into(),
                input_version_id: "v1".into(),
                input_sha256: "a".repeat(64),
                quote: TextQuoteView {
                    quote_id: "q".into(),
                    root_budget_id: "b".into(),
                    invocation_id: "i".into(),
                    request_projection_digest: "b".repeat(64),
                    price_version: "p".into(),
                    meter_profile_digest: "c".repeat(64),
                    input_units: "1".into(),
                    output_limit: "101".into(),
                    max_amount: money(12),
                    expires_at_unix: "160".into(),
                },
                placement: TextPlacement {
                    region_id: "jp".into(),
                    model_version: "qwen".into(),
                    max_amount: money(20),
                },
                node_id: "node".into(),
                input_price: money(1),
                output_price: money(100),
                fee_bps: 2000,
            },
            observed_unix: "100".into(),
            budget_remaining: money(12),
            available: sources(3, 5, 9),
        }
    }
    #[test]
    fn hold_priority_cannot_overflow_or_fall_back_to_unavailable_funds() {
        for g in 0..=6 {
            for e in 0..=6 {
                for p in 0..=6 {
                    for n in 0..=19 {
                        let split = sources(g, e, p).hold(money(n));
                        if n > g + e + p {
                            assert_eq!(split, None);
                        } else {
                            let [a, b, c] = split.expect("covered split").units();
                            assert_eq!(a + b + c, n);
                            assert!(a <= g && b <= e && c <= p);
                            assert!(b == 0 || a == g);
                            assert!(c == 0 || (a == g && b == e));
                        }
                    }
                }
            }
        }
        assert_eq!(
            sources(i64::MAX, 1, i64::MAX).hold(money(i64::MAX)),
            Some(sources(i64::MAX, 0, 0))
        );
    }
    #[test]
    fn account_budget_balance_and_floor_uncertainty_block_confirmation() {
        let mut r = sample();
        let preview = |s: &Review| s.preview("user", "owner", Duration::ZERO);
        assert_eq!(preview(&r), Ok(sources(3, 5, 4)));
        for (u, o) in [("other", "owner"), ("user", "other")] {
            assert_eq!(
                r.preview(u, o, Duration::ZERO),
                Err(ReviewError::DifferentAccount)
            );
        }
        assert_eq!(
            r.remaining(Duration::from_millis(58999)),
            Ok(Duration::from_millis(1))
        );
        assert_eq!(
            r.remaining(Duration::from_secs(59)),
            Err(ReviewError::Expired)
        );
        r.budget_remaining = money(11);
        assert_eq!(preview(&r), Err(ReviewError::Budget));
        r.budget_remaining = money(12);
        r.available = sources(3, 5, 3);
        assert_eq!(preview(&r), Err(ReviewError::Balance));
    }
    #[test]
    fn exact_amount_and_consent_required() {
        let mut a = Approval {
            terms: sample().terms,
            hold: sources(3, 5, 4),
            consent: Consent::RemoteTextAndPersonalHoldV1,
        };
        assert_eq!(
            a.submission().expect("valid submission").purpose,
            InvocationPurpose::Primary
        );
        for invalid in [
            sources(3, 5, 3),
            sources(3, 5, 5),
            sources(i64::MAX, i64::MAX, 0),
        ] {
            a.hold = invalid;
            assert!(a.submission().is_err());
        }
        a.hold = sources(3, 5, 4);
        let original = serde_json::to_value(&a).expect("approval JSON");
        for (path, bad) in [
            ("/terms/quote/output_limit", "0101"),
            ("/terms/quote/input_units", "-1"),
            ("/terms/quote/max_amount", "11"),
            ("/terms/placement/max_amount", "10"),
            ("/terms/input_sha256", "bad"),
            ("/terms/quote/quote_id", ".."),
            ("/terms/placement/region_id", "unknown"),
            ("/terms/output_price", "9223372036854775807"),
            ("/consent", "yes"),
        ] {
            let mut body = original.clone();
            *body.pointer_mut(path).expect("existing field") = bad.into();
            assert!(
                !serde_json::from_value::<Approval>(body).is_ok_and(|a| a.submission().is_ok()),
                "{path}"
            );
        }
        let mut body = original;
        body["hold"]["pending_earned"] = "8".into();
        assert!(serde_json::from_value::<Approval>(body).is_err());
    }
}
