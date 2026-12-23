use orange_domain::{Credits, DomainError, PriceUnit, split_fee};
use serde::Deserialize;
use serde_json::Value;

const DICTIONARY: &str = include_str!("../../../server/contracts/registry/pricing-units.v1.json");
const EXAMPLES: &str =
    include_str!("../../../server/contracts/fixtures/pricing-unit-examples.v1.json");

fn unit(name: &str) -> PriceUnit {
    match name {
        "input_tokens" => PriceUnit::InputTokens,
        "output_tokens" => PriceUnit::OutputTokens,
        "decoded_milliseconds" => PriceUnit::DecodedMilliseconds,
        "fixed_image" => PriceUnit::FixedImage,
        _ => panic!("Unknown price unit in contract"),
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Example {
    name: String,
    lines: Vec<(String, String, String)>,
    fee_bps: u16,
    expected: Option<[String; 3]>,
}

fn evaluate(case: &Example) -> Result<[String; 3], DomainError> {
    let mut total = Credits::ZERO;
    for (name, quantity, rate) in &case.lines {
        let quantity = quantity
            .parse::<u64>()
            .map_err(|_| DomainError::InvalidAmount)?;
        total = total.checked_add(unit(name).amount(quantity, rate.parse()?)?)?;
    }
    let (fee, share) = split_fee(total, case.fee_bps)?;
    Ok([total.to_string(), fee.to_string(), share.to_string()])
}

#[test]
fn portable_price_dictionary_matches_checked_job_arithmetic() {
    let dict: Value = serde_json::from_str(DICTIONARY).expect("valid dictionary JSON");
    assert_eq!(dict["maximum_amount"], i64::MAX.to_string());
    let units = dict["units"].as_object().expect("named pricing units");
    assert_eq!(units.len(), 4);
    for (name, spec) in units {
        assert_eq!(spec["rate_per"], unit(name).denominator().to_string());
    }
    let examples: Vec<Example> = serde_json::from_str(EXAMPLES).expect("valid pricing examples");
    for case in examples {
        assert_eq!(evaluate(&case).ok(), case.expected, "{}", case.name);
    }
}
