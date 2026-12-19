//! Billable quantities for one quoted computation. Each price is in microcredits.
use crate::{Credits, DomainError, price_units};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PriceUnit {
    InputTokens,
    OutputTokens,
    DecodedMilliseconds,
    FixedImage,
}

impl PriceUnit {
    pub const fn denominator(self) -> u64 {
        match self {
            Self::InputTokens | Self::OutputTokens => 1_000,
            Self::DecodedMilliseconds => 60_000,
            Self::FixedImage => 1,
        }
    }

    /// Pure arithmetic for an accepted quantity. The serving system must prove delivery separately.
    pub fn amount(self, quantity: u64, rate: Credits) -> Result<Credits, DomainError> {
        if self == Self::FixedImage && quantity > 1 {
            return Err(DomainError::InvalidAmount);
        }
        price_units(quantity, rate, self.denominator())
    }
}
