//! Supplier quote acceptance is scoped to one node, execution profile and billing unit.
use crate::Money;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "modality", rename_all = "snake_case", deny_unknown_fields)]
pub enum MinimumNetRates {
    Text {
        input_per_1000: Money,
        output_per_1000: Money,
    },
    Transcription {
        per_minute: Money,
    },
}
impl MinimumNetRates {
    pub fn parts(&self) -> (&'static str, i64, i64) {
        match self {
            Self::Text {
                input_per_1000,
                output_per_1000,
            } => ("text", input_per_1000.0.units(), output_per_1000.0.units()),
            Self::Transcription { per_minute } => ("transcription", per_minute.0.units(), 0),
        }
    }
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SetMinimumNetRates {
    pub expected_revision: String,
    pub minimum: MinimumNetRates,
}
