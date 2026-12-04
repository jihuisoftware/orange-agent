//! Itemize only the terms persisted at issuance; disabling a price cannot replace an old quote.
use super::*;
use orange_domain::{Credits, PriceUnit};
use orange_protocol::pricing::{QuoteCostItem, QuoteCostItems};

fn item(
    unit: PriceUnit,
    quantity: i64,
    rate: i64,
) -> Result<(QuoteCostItem, Credits), ArtifactError> {
    let quantity = u64::try_from(quantity).map_err(|_| ArtifactError::Integrity)?;
    let rate = Credits::new(rate).map_err(|_| ArtifactError::Integrity)?;
    let amount = unit
        .amount(quantity, rate)
        .map_err(|_| ArtifactError::Integrity)?;
    let denominator = unit.denominator();
    let label = match unit {
        PriceUnit::InputTokens => "input_tokens",
        PriceUnit::OutputTokens => "output_tokens",
        PriceUnit::DecodedMilliseconds => "decoded_milliseconds",
        PriceUnit::FixedImage => "fixed_image",
    };
    let product = u128::from(quantity)
        * u128::try_from(rate.units()).map_err(|_| ArtifactError::Integrity)?;
    Ok((
        QuoteCostItem {
            unit: label.into(),
            quantity: quantity.to_string(),
            rate_microcredits: rate.to_string(),
            rate_per: denominator.to_string(),
            amount_microcredits: amount.to_string(),
            rounded_up: !product.is_multiple_of(u128::from(denominator)),
        },
        amount,
    ))
}

pub(super) async fn frozen(
    tx: &mut Tx<'_>,
    owner: &str,
    user: &str,
    quote: &str,
    original_price: &str,
    max: Credits,
) -> Result<QuoteCostItems, ArtifactError> {
    let row=sqlx::query("SELECT 'text' AS mode,m.price_version,e.model_version_id,m.meter_profile_digest AS measurement,
            m.input_units AS quantity,m.input_price AS rate,m.output_limit AS second_quantity,m.output_price AS second_rate
        FROM quote_metering m JOIN text_prices p USING(price_version) JOIN reviewed_execution_profiles e USING(execution_profile_id)
        WHERE m.quote_id=$1 AND m.owner_id=$2 AND m.requester_id=$3
        UNION ALL SELECT 'transcription',a.price_version,e.model_version_id,a.observation_id,a.duration_ms,a.price_per_minute,NULL::bigint,NULL::bigint
        FROM transcription_quote_terms a JOIN transcription_prices p USING(price_version) JOIN reviewed_execution_profiles e USING(execution_profile_id)
        WHERE a.quote_id=$1 AND a.owner_id=$2 AND a.requester_id=$3")
        .bind(quote).bind(owner).bind(user).fetch_all(&mut **tx).await?;
    let [row] = row.as_slice() else {
        return Err(ArtifactError::Integrity);
    };
    if row.try_get::<&str, _>("price_version")? != original_price {
        return Err(ArtifactError::Integrity);
    }
    let text = row.try_get::<&str, _>("mode")? == "text";
    let first = if text {
        PriceUnit::InputTokens
    } else {
        PriceUnit::DecodedMilliseconds
    };
    let (first, mut total) = item(first, row.try_get("quantity")?, row.try_get("rate")?)?;
    let mut lines = vec![first];
    if text {
        let (line, cost) = item(
            PriceUnit::OutputTokens,
            row.try_get("second_quantity")?,
            row.try_get("second_rate")?,
        )?;
        total = total
            .checked_add(cost)
            .map_err(|_| ArtifactError::Integrity)?;
        lines.push(line);
    }
    if total != max {
        return Err(ArtifactError::Integrity);
    }
    Ok(QuoteCostItems {
        model_version: row.try_get("model_version_id")?,
        measurement_id: row.try_get("measurement")?,
        rounding: "ceiling_per_component".into(),
        items: lines,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_rounding_explains_zero_fraction_maximum_and_overflow() {
        for (q, rate, den, expected, rounded) in [
            (0, 1, 1000, "0", false),
            (1, 1, 1000, "1", true),
            (1000, 7, 1000, "7", false),
            (1, 1, 60000, "1", true),
            (60000, i64::MAX, 60000, "9223372036854775807", false),
        ] {
            let unit = if den == 1000 {
                PriceUnit::InputTokens
            } else {
                PriceUnit::DecodedMilliseconds
            };
            let (line, _) = item(unit, q, rate).expect("valid checked quote");
            assert_eq!(line.amount_microcredits, expected);
            assert_eq!(line.rounded_up, rounded);
            assert_eq!(line.rate_per, den.to_string());
        }
        assert!(item(PriceUnit::OutputTokens, i64::MAX, i64::MAX).is_err());
        assert!(item(PriceUnit::InputTokens, -1, 1).is_err());
    }
}
