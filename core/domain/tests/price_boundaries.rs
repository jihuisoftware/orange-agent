use orange_domain::{Credits, DomainError, PriceUnit, TextDelivery, TextQuote, split_fee};

fn credit(n: i64) -> Credits {
    Credits::new(n).expect("nonnegative microcredits")
}

#[test]
fn amounts_are_the_least_nonnegative_integer_covering_the_exact_quantity() {
    let sample = [
        0,
        1,
        2,
        999,
        1000,
        1001,
        59_999,
        60_000,
        60_001,
        9_007_199_254_740_993,
        i64::MAX as u64,
        u64::MAX,
    ];
    for unit in [
        PriceUnit::InputTokens,
        PriceUnit::OutputTokens,
        PriceUnit::DecodedMilliseconds,
        PriceUnit::FixedImage,
    ] {
        for qty in sample {
            for rate in [0, 1, 999, 1000, 9_007_199_254_740_993, i64::MAX] {
                let den = u128::from(unit.denominator());
                let exact = u128::from(qty) * rate as u128;
                let result = unit.amount(qty, credit(rate));
                if unit == PriceUnit::FixedImage && qty > 1 {
                    assert_eq!(result, Err(DomainError::InvalidAmount));
                } else if exact > i64::MAX as u128 * den {
                    assert_eq!(result, Err(DomainError::Overflow));
                } else {
                    let value = result.expect("representable ceiling");
                    let units = value.units() as u128;
                    assert!(units * den >= exact && (units == 0 || (units - 1) * den < exact));
                    for bps in [0, 1, 3333, 9999, 10000] {
                        let (fee, net) = split_fee(value, bps).expect("valid fee");
                        assert_eq!(fee.checked_add(net), Ok(value));
                        let scaled = units * u128::from(bps);
                        assert!(
                            (fee.units() as u128) * 10000 <= scaled
                                && (fee.units() as u128 + 1) * 10000 > scaled
                        );
                    }
                }
            }
        }
    }
}
#[test]
fn actual_text_charges_respect_the_original_maximum_and_delivery_boundary() {
    for (input, in_rate, out_rate) in [
        (0, 0, 0),
        (1, 1, 3),
        (40, 7, 1000),
        (999, 2, 999),
        (1000, 4096, 65535),
        (60_001, 23, 17),
    ] {
        let terms = TextQuote {
            input_units: input,
            output_limit: 4096,
            input_price: credit(in_rate),
            output_price: credit(out_rate),
        };
        let cap = terms.maximum().expect("bounded max");
        for delivered in [0, 1, 2, 999, 1000, 4095, 4096] {
            let amount = terms
                .charge(TextDelivery::CommittedSuccess, delivered, false)
                .expect("within limit");
            assert!(amount <= cap);
            for state in [
                TextDelivery::Failed,
                TextDelivery::Uncommitted,
                TextDelivery::Superseded,
            ] {
                assert_eq!(terms.charge(state, delivered, true), Ok(Credits::ZERO));
            }
            assert_eq!(
                terms.charge(TextDelivery::CancelledPersistedText, delivered, true),
                Err(DomainError::EvidenceRequired)
            );
            let partial = terms
                .charge(TextDelivery::CancelledPersistedText, delivered, false)
                .expect("persisted text");
            assert_eq!(
                partial,
                if delivered == 0 {
                    Credits::ZERO
                } else {
                    amount
                }
            );
        }
        assert_eq!(
            terms.charge(TextDelivery::CommittedSuccess, 4096, false),
            Ok(cap)
        );
        assert_eq!(
            terms.charge(TextDelivery::CommittedSuccess, 4097, false),
            Err(DomainError::BudgetExceeded)
        );
    }
}
