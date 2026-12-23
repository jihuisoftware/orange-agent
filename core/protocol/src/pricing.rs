use serde::{Deserialize, Serialize};
/// Maximum normalized GenerateRequest object admitted by the text quote service.
pub const MAX_QUOTE_REQUEST_BYTES: usize = 256 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CatalogueModality {
    Text,
}

/// Current development text offers. The server still authorizes and meters every individual quote.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReviewedTextModel {
    pub modality: CatalogueModality,
    pub model_version: String,
    pub model_sha256: String,
    pub repository: String,
    pub revision: String,
    pub license: String,
    pub context_tokens: u32,
    pub max_request_bytes: u32,
    pub offers: Vec<TextPriceView>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MarketModelList {
    pub data: Vec<ReviewedTextModel>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateTextQuote {
    pub request_id: String,
    pub root_budget_id: String,
    pub price_version: String,
    pub input_upload_id: String,
    pub input_version_id: String,
    pub output_limit: u32,
}
impl CreateTextQuote {
    pub fn valid(&self) -> bool {
        [
            &self.request_id,
            &self.root_budget_id,
            &self.price_version,
            &self.input_upload_id,
            &self.input_version_id,
        ]
        .iter()
        .all(|s| crate::valid_id(s))
            && (1..=4096).contains(&self.output_limit)
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TextQuoteView {
    pub quote_id: String,
    pub root_budget_id: String,
    pub invocation_id: String,
    pub request_projection_digest: String,
    pub price_version: String,
    pub meter_profile_digest: String,
    pub input_units: String,
    pub output_limit: String,
    pub max_amount: crate::Money,
    pub expires_at_unix: String,
}
/// Public directory query. The supplied token count is an estimate and cannot authorize a charge.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct TextCapacityQuery {
    pub region_id: String,
    pub model_version: String,
    pub max_amount: crate::Money,
    pub estimated_input_units: u32,
    pub output_limit: u32,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TextCapacityOffer {
    pub price: TextPriceView,
    pub region_id: String,
    pub estimated_max_amount: crate::Money,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TextCapacityView {
    pub candidates: Vec<TextCapacityOffer>,
}
/// Additional hard constraints for a separately requested text quote.
/// Discovery metadata and offers are observed in the same owner-scoped snapshot.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OwnerTextCapacity {
    pub authority: crate::owner_authority::AuthorityBinding,
    pub capacity: TextCapacityView,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OwnerTextPrices {
    pub authority: crate::owner_authority::AuthorityBinding,
    pub prices: Vec<TextPriceView>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TextPlacement {
    pub region_id: String,
    pub model_version: String,
    pub max_amount: crate::Money,
}
impl TextPlacement {
    pub fn valid(&self) -> bool {
        matches!(self.region_id.as_str(), "us" | "jp" | "cn" | "hk")
            && crate::valid_id(&self.model_version)
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateConstrainedTextQuote {
    pub request: CreateTextQuote,
    pub placement: TextPlacement,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ConstrainedTextQuote {
    pub quote: TextQuoteView,
    pub placement: TextPlacement,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateOwnerMarketQuote {
    pub observed_authority: crate::owner_authority::AuthorityBinding,
    pub request: CreateTextQuote,
    pub placement: TextPlacement,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OwnerMarketQuote {
    pub authority: crate::owner_authority::AuthorityBinding,
    pub quote: TextQuoteView,
    pub placement: TextPlacement,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TextPriceView {
    pub price_version: String,
    pub model_version: String,
    pub node_id: String,
    pub meter_profile_digest: String,
    pub input_price: crate::Money,
    pub output_price: crate::Money,
    pub output_limit: String,
    pub fee_bps: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MeasureAudio {
    pub version_id: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AudioMeasurement {
    pub artifact_id: String,
    pub version_id: String,
    pub audio_sha256: String,
    pub model_version: String,
    pub preprocessing: String,
    pub format: String,
    pub codec: String,
    pub source_sample_rate: u32,
    pub source_samples: String,
    pub normalized_samples: String,
    pub normalized_sha256: String,
    pub duration_ms: String,
}

/// Consent to send one measured immutable version to the observed node for one invocation.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateTranscriptionInputGrant {
    pub grant_id: String,
    pub root_budget_id: String,
    pub invocation_id: String,
    pub upload_id: String,
    pub observation_id: String,
    pub node_id: String,
    pub region_id: String,
    pub execution_profile_digest: String,
    pub language: Option<String>,
    pub ttl_seconds: u32,
    pub allow_remote_transcription: bool,
    pub measurement: AudioMeasurement,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TranscriptionGrantReceipt {
    pub grant_id: String,
    pub invocation_id: String,
    pub observation_id: String,
    pub projection_digest: String,
    pub expires_at_unix: String,
    pub state: String,
}
pub const AUDIO_INPUT_CHUNK_BYTES: usize = 32_768;

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TranscriptionInputTarget {
    pub observation_id: String,
    pub node_id: String,
    pub region_id: String,
    pub model_version: String,
    pub execution_profile_digest: String,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TranscriptionInputWithdrawal {
    pub grant_id: String,
    pub state: String,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TranscriptionPrice {
    pub price_version: String,
    pub price_per_minute: crate::Money,
    pub fee_bps: u16,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateTranscriptionQuote {
    pub request_id: String,
    pub grant_id: String,
    pub price_version: String,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TranscriptionQuoteView {
    pub quote_id: String,
    pub grant_id: String,
    pub root_budget_id: String,
    pub invocation_id: String,
    pub request_projection_digest: String,
    pub price_version: String,
    pub observation_id: String,
    pub duration_ms: String,
    pub price_per_minute: crate::Money,
    pub max_amount: crate::Money,
    pub fee_bps: u16,
    pub expires_at_unix: String,
}

/// Point-in-time funding information for the original quote and its authenticated requester.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuoteFundingView {
    pub quote_id: String,
    pub requester_id: String,
    pub owner_id: String,
    pub root_budget_id: String,
    pub account_kind: FundingAccount,
    pub price_version: String,
    pub max_microcredits: String,
    pub budget_limit: String,
    pub budget_spent: String,
    pub budget_reserved: String,
    pub budget_remaining: String,
    pub wallet_available: Option<String>,
    pub status: FundingStatus,
    pub observed_unix: String,
    pub expires_unix: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuoteCostItem {
    pub unit: String,
    pub quantity: String,
    pub rate_microcredits: String,
    pub rate_per: String,
    pub amount_microcredits: String,
    pub rounded_up: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuoteCostItems {
    pub model_version: String,
    pub measurement_id: String,
    pub rounding: String,
    pub items: Vec<QuoteCostItem>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ItemizedQuote {
    pub breakdown: QuoteFundingBreakdown,
    pub terms: QuoteCostItems,
}
/// The split at the original maximum. Actual delivered usage and payout eligibility
/// are checked separately during settlement and provider release.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuoteFundingBreakdown {
    pub funding: QuoteFundingView,
    pub fee_bps: u16,
    pub maximum_platform_fee: crate::Money,
    pub maximum_provider_share: crate::Money,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FundingAccount {
    Personal,
    Team,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FundingStatus {
    Sufficient,
    Expired,
    BudgetClosed,
    SpendingPaused,
    InsufficientBudget,
    InsufficientFunds,
}

/// Original submitted terms, independent of the supplier's present location or offer.
#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum JobPlacementReceipt {
    Unspecified {
        job_id: String,
    },
    Bound {
        job_id: String,
        quote_id: String,
        price_version: String,
        placement: TextPlacement,
        quoted_max_amount: crate::Money,
    },
}

#[cfg(test)]
mod market_quote_wire_tests {
    use super::{CreateConstrainedTextQuote, CreateOwnerMarketQuote, OwnerMarketQuote};
    use serde_json::{Value, json};

    #[test]
    fn observed_quote_wire_preserves_counter_precision_and_rejects_legacy_downgrade() {
        let vectors: Value = serde_json::from_str(include_str!(
            "../../../server/contracts/fixtures/observed-market-quote.v1.json"
        ))
        .expect("published quote vectors");
        let request = vectors["request"].clone();
        let quote: CreateOwnerMarketQuote =
            serde_json::from_value(request.clone()).expect("observed quote");
        assert!(quote.request.valid() && quote.placement.valid());
        assert_eq!(serde_json::to_value(quote).expect("quote wire"), request);
        let receipt: OwnerMarketQuote =
            serde_json::from_value(vectors["receipt"].clone()).expect("original receipt");
        assert_eq!(
            serde_json::to_value(receipt).expect("receipt wire"),
            vectors["receipt"]
        );
        assert!(serde_json::from_value::<CreateConstrainedTextQuote>(request.clone()).is_err());
        let legacy = json!({"request": request["request"], "placement":request["placement"]});
        assert!(serde_json::from_value::<CreateConstrainedTextQuote>(legacy.clone()).is_ok());
        assert!(serde_json::from_value::<CreateOwnerMarketQuote>(legacy).is_err());
        for (path, value) in [
            (
                "/observed_authority/authority_epoch",
                json!(9007199254740993_u64),
            ),
            ("/placement/max_amount", json!(9007199254740995_u64)),
            ("/placement/max_amount", json!("9223372036854775808")),
            ("/observed_authority/policy_version", json!("07")),
        ] {
            let mut invalid = request.clone();
            *invalid.pointer_mut(path).expect("known field") = value;
            assert!(serde_json::from_value::<CreateOwnerMarketQuote>(invalid).is_err());
        }
    }
}
