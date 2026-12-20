//! Personal shared text service. Private device pairing is deliberately not a
//! possible source of an offer. Only an authenticated personal principal may
//! consume one; an agent can further narrow that user's selection.
use crate::{Money, request_digest, valid_digest, valid_id};
use orange_domain::{Credits, text_price};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Source {
    FriendGrant,
    PublicListing,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Scope {
    pub friends: bool,
    pub public: bool,
}
impl Scope {
    pub fn restrict(self, delegated: Self) -> Self {
        Self {
            friends: self.friends && delegated.friends,
            public: self.public && delegated.public,
        }
    }
    pub fn allows(self, source: Source) -> bool {
        match source {
            Source::FriendGrant => self.friends,
            Source::PublicListing => self.public,
        }
    }
}

/// A search never accepts a prompt, actor, file, capability or a machine address.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Search {
    pub scope: Scope,
    pub region: String,
    pub model_version: String,
    pub input_units: u32,
    pub output_limit: u32,
    pub maximum: Money,
    pub preference: Preference,
}
impl Search {
    pub fn valid(&self) -> bool {
        matches!(self.region.as_str(), "cn" | "hk" | "jp" | "us")
            && valid_id(&self.model_version)
            && !matches!(self.model_version.as_str(), "." | "..")
            && (1..=4096).contains(&self.output_limit)
            && (1..=32768).contains(&self.input_units)
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Preference {
    Balanced,
    Speed,
    Cost,
}

/// Short-lived projection returned only to one requesting account. Actual
/// node IDs, provider-owner IDs, relationship IDs and IPs stay server-side.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Candidate {
    pub offer_id: String,
    pub provider_alias: String,
    pub source: Source,
    pub model_version: String,
    pub model_sha256: String,
    pub region: String,
    pub price_key: String,
    pub estimated_maximum: Money,
    pub estimated_ms: Option<u32>,
    pub valid_until: i64,
}

/// Identifies one exact, short-lived search result. Only this opaque
/// reference appears in the review and subsequent signed-off terms.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Selection {
    pub offer_id: String,
    pub provider_alias: String,
    pub source: Source,
    pub valid_until: i64,
}
impl Selection {
    pub fn valid(&self) -> bool {
        valid_digest(&self.offer_id) && valid_digest(&self.provider_alias) && self.valid_until > 0
    }
    pub fn alias(&self) -> String {
        format!("offer.{}", self.offer_id)
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SelectedReview {
    pub user_id: String,
    pub owner_id: String,
    pub invocation_id: String,
    pub root_budget_id: String,
    pub search: Search,
    pub selection: Selection,
    pub prompt: String,
    pub consent: crate::personal_order::UploadConsent,
}

/// Discovery is strictly advisory. An offer is not an approved order.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Directory {
    pub candidates: Vec<Candidate>,
    pub observed_unix: i64,
    pub more: bool,
}

/// Snapshot assembled by a trusted store. It must never be deserialized
/// from a client. Visibility of an offer is not a capacity reservation.
#[derive(Clone, Debug)]
pub struct Policy {
    pub provider: String,
    pub node: String,
    pub model_version: String,
    pub model_sha256: String,
    pub region: String,
    pub enabled: bool,
    pub policy_epoch: i64,
    pub source: Source,
    pub source_id: String,
    pub source_revision: i64,
    pub subject: Option<String>,
    pub start: i64,
    pub end: i64,
    pub stopped: bool,
    pub jobs_left: u32,
    pub credits_left: Money,
    pub fee_bps: u16,
    pub price_version: String,
    pub meter_digest: String,
    pub input_price: Money,
    pub output_price: Money,
    pub output_limit: u32,
    pub context_tokens: u32,
    pub approved_free: bool,
}

/// Immutable consent fields. Volatile occupancy, latency and remaining quotas
/// are checked separately so an unrelated completion does not rewrite consent.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Placement {
    pub buyer: String,
    pub provider: String,
    pub node: String,
    pub region: String,
    pub model_version: String,
    pub model_sha256: String,
    pub policy_epoch: i64,
    pub source: Source,
    pub source_id: String,
    pub source_revision: i64,
    pub fee_bps: u16,
    pub price_version: String,
    pub meter_digest: String,
    pub input_price: Money,
    pub output_price: Money,
    pub output_limit: u32,
    pub context_tokens: u32,
    pub end: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ineligible {
    Invalid,
    Denied,
    Stale,
    Quota,
    Budget,
    Unavailable,
}

impl Policy {
    fn grant(&self, buyer: &str, scope: Scope, at: i64) -> Result<Placement, Ineligible> {
        use Ineligible::*;
        if ![
            buyer,
            &self.provider,
            &self.node,
            &self.source_id,
            &self.model_version,
            &self.price_version,
        ]
        .iter()
        .all(|id| valid_id(id) && !matches!(*id, "." | ".."))
            || !valid_digest(&self.model_sha256)
            || !valid_digest(&self.meter_digest)
            || self.fee_bps > 10000
            || self.policy_epoch < 1
            || self.source_revision < 1
            || self.start < 0
            || self.start >= self.end
            || !(1..=4096).contains(&self.output_limit)
            || !matches!(self.region.as_str(), "cn" | "hk" | "jp" | "us")
            || self.approved_free
                != (self.input_price.0 == Credits::ZERO && self.output_price.0 == Credits::ZERO)
        {
            return Err(Invalid);
        }
        if buyer == self.provider
            || !scope.allows(self.source)
            || !match self.source {
                Source::FriendGrant => self.subject.as_deref() == Some(buyer),
                Source::PublicListing => self.subject.is_none(),
            }
        {
            return Err(Denied);
        }
        if !self.enabled || self.stopped || !(self.start..self.end).contains(&at) {
            return Err(Stale);
        }
        Ok(Placement {
            buyer: buyer.into(),
            provider: self.provider.clone(),
            node: self.node.clone(),
            region: self.region.clone(),
            model_version: self.model_version.clone(),
            model_sha256: self.model_sha256.clone(),
            policy_epoch: self.policy_epoch,
            source: self.source,
            source_id: self.source_id.clone(),
            source_revision: self.source_revision,
            fee_bps: self.fee_bps,
            price_version: self.price_version.clone(),
            meter_digest: self.meter_digest.clone(),
            input_price: self.input_price,
            output_price: self.output_price,
            output_limit: self.output_limit,
            context_tokens: self.context_tokens,
            end: self.end,
        })
    }
    pub fn eligible(
        &self,
        buyer: &str,
        search: &Search,
        at: i64,
    ) -> Result<(Placement, Money), Ineligible> {
        use Ineligible::*;
        if !search.valid() {
            return Err(Invalid);
        }
        let placement = self.grant(buyer, search.scope, at)?;
        if self.region != search.region
            || self.model_version != search.model_version
            || self.output_limit < search.output_limit
            || self.context_tokens < search.input_units + search.output_limit
        {
            return Err(Unavailable);
        }
        let estimate = Money(
            text_price(
                search.input_units.into(),
                search.output_limit.into(),
                self.input_price.0,
                self.output_price.0,
            )
            .map_err(|_| Invalid)?,
        );
        if self.jobs_left == 0 || estimate.0 > self.credits_left.0 {
            return Err(Quota);
        }
        if estimate.0 > search.maximum.0 {
            return Err(Budget);
        }
        Ok((placement, estimate))
    }
    /// Recheck the exact source immediately before starting a job whose quota
    /// was already taken in the reservation transaction, even if it was last.
    pub fn recheck_reserved(
        &self,
        buyer: &str,
        approved: &Placement,
        at: i64,
    ) -> Result<(), Ineligible> {
        let scope = Scope {
            friends: approved.source == Source::FriendGrant,
            public: approved.source == Source::PublicListing,
        };
        if self.grant(buyer, scope, at)? != *approved {
            return Err(Ineligible::Stale);
        }
        Ok(())
    }
}
impl Candidate {
    pub fn selection(&self) -> Selection {
        Selection {
            offer_id: self.offer_id.clone(),
            provider_alias: self.provider_alias.clone(),
            source: self.source,
            valid_until: self.valid_until,
        }
    }
    // Match only the exact reviewed catalogue rate. The projection itself
    // exposes no long-lived node identifier or stable raw price code.
    pub fn matches_rate(&self, price: &crate::pricing::TextPriceView) -> bool {
        self.model_version == price.model_version
            && rate_key(&self.offer_id, price).is_ok_and(|key| key == self.price_key)
    }
}
fn rate_key(offer: &str, price: &crate::pricing::TextPriceView) -> Result<String, Ineligible> {
    request_digest("personal-offer-rate-v1", &(offer, price)).map_err(|_| Ineligible::Invalid)
}

impl Placement {
    pub fn provider_alias(&self) -> Result<String, Ineligible> {
        // Scope the alias to one buyer and one immutable grant or listing.
        request_digest(
            "personal-offer-alias-v1",
            &(&self.buyer, self.source, &self.source_id, &self.provider),
        )
        .map_err(|_| Ineligible::Invalid)
    }
    pub fn digest(&self) -> Result<String, Ineligible> {
        request_digest("personal-text-placement-v2", self).map_err(|_| Ineligible::Invalid)
    }
    pub fn project(
        &self,
        offer_id: String,
        estimated_maximum: Money,
        estimated_ms: Option<u32>,
        deadline: i64,
    ) -> Result<Candidate, Ineligible> {
        Ok(Candidate {
            provider_alias: self.provider_alias()?,
            price_key: rate_key(
                &offer_id,
                &crate::pricing::TextPriceView {
                    price_version: self.price_version.clone(),
                    model_version: self.model_version.clone(),
                    node_id: self.node.clone(),
                    meter_profile_digest: self.meter_digest.clone(),
                    input_price: self.input_price,
                    output_price: self.output_price,
                    output_limit: self.output_limit.to_string(),
                    fee_bps: self.fee_bps,
                },
            )?,
            offer_id,
            source: self.source,
            model_version: self.model_version.clone(),
            model_sha256: self.model_sha256.clone(),
            region: self.region.clone(),
            estimated_maximum,
            estimated_ms,
            valid_until: self.end.min(deadline),
        })
    }
}

#[cfg(test)]
mod tests;
