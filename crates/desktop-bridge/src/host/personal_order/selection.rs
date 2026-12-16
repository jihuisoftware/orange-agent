//! Local-only selection over the existing GET catalog and capacity endpoints.
//! The prompt is hashed here but never sent until separate upload approval.
use super::*;
use orange_domain::TextQuote;
use orange_protocol::pricing::TextCapacityOffer;
use std::time::Duration;

pub(super) const TTL: Duration = Duration::from_secs(60);

pub(super) struct Batch {
    binding: String,
    issued: Instant,
    rows: Vec<(String, TextPriceView)>,
}
fn stale() -> BridgeError {
    failure("ORDER_OFFER_CHANGED")
}
fn unavailable() -> BridgeError {
    failure("ORDER_NO_CAPACITY")
}

pub(super) fn placement(d: &OrderDraft) -> Result<TextPlacement> {
    let max_amount =
        Money::try_from(d.ceiling.clone()).map_err(|_| failure("ORDER_INPUT_INVALID"))?;
    let p = TextPlacement {
        model_version: d.model_version.clone(),
        region_id: d.region.clone(),
        max_amount,
    };
    if !p.valid()
        || !(1..=4096).contains(&d.output_limit)
        || !valid(&d.budget_id)
        || !valid_digest(&d.model_sha256)
        || d.prompt.trim().is_empty()
        || d.prompt.len() > 65536
        || d.prompt.contains('\0')
    {
        return Err(failure("ORDER_INPUT_INVALID"));
    }
    Ok(p)
}

fn binding(d: &OrderDraft) -> Result<String> {
    let data = serde_json::to_vec(&(
        "personal.market.selection.v1",
        &d.extension_transfer,
        &d.user_id,
        &d.owner_id,
        &d.budget_id,
        &d.region,
        &d.model_version,
        &d.model_sha256,
        d.output_limit,
        &d.ceiling,
        &d.prompt,
    ))
    .map_err(|_| invalid())?;
    Ok(hex::encode(Sha256::digest(data)))
}

fn valid_offer(offer: &TextCapacityOffer, placement: &TextPlacement, limit: u32) -> Result<()> {
    let price = &offer.price;
    let max = price.output_limit.parse::<u32>().map_err(|_| invalid())?;
    let estimated = TextQuote {
        input_units: 1,
        output_limit: u64::from(limit),
        input_price: price.input_price.0,
        output_price: price.output_price.0,
    }
    .maximum()
    .map_err(|_| invalid())?;
    if offer.region_id != placement.region_id
        || price.model_version != placement.model_version
        || !valid(&price.node_id)
        || !valid(&price.price_version)
        || !valid_digest(&price.meter_profile_digest)
        || price.fee_bps > 10000
        || max < limit
        || max.to_string() != price.output_limit
        || estimated != offer.estimated_max_amount.0
        || estimated > placement.max_amount.0
    {
        return Err(invalid());
    }
    Ok(())
}

pub(super) async fn candidates(
    access: &Access,
    d: &OrderDraft,
    placement: &TextPlacement,
) -> Result<(u32, Vec<TextCapacityOffer>)> {
    let market = catalog(access).await?;
    let mut models = market
        .data
        .iter()
        .filter(|m| m.model_version == placement.model_version && m.model_sha256 == d.model_sha256);
    let model = models
        .next()
        .ok_or_else(|| failure("ORDER_MODEL_UNAVAILABLE"))?;
    if models.next().is_some() || d.output_limit >= model.context_tokens {
        return Err(invalid());
    }
    let capacity: TextCapacityView = access
        .read(
            "capacity",
            &[
                ("model_version", &placement.model_version),
                ("region_id", &placement.region_id),
                ("output_limit", &d.output_limit.to_string()),
                ("estimated_input_units", "1"),
                ("max_amount", &d.ceiling),
            ],
        )
        .await?;
    if capacity.candidates.len() > 32 {
        return Err(invalid());
    }
    let mut seen = std::collections::BTreeSet::new();
    let mut out = Vec::new();
    for candidate in capacity.candidates {
        valid_offer(&candidate, placement, d.output_limit)?;
        if !seen.insert(candidate.price.price_version.clone()) {
            return Err(invalid());
        }
        if model
            .offers
            .iter()
            .any(|p| price_matches(p, &candidate.price))
        {
            out.push(candidate);
        }
    }
    Ok((model.max_request_bytes, out))
}

pub(crate) async fn discover(
    handle: String,
    reference: String,
    d: OrderDraft,
) -> Result<Vec<OrderOffer>> {
    if d.consent_to_upload || d.selection_id.is_some() {
        return Err(invalid());
    }
    let p = placement(&d)?;
    let access = Access::open(handle, reference).await?;
    let identity = (d.user_id.clone(), d.owner_id.clone());
    let generation = Uuid::new_v4();
    let d = access
        .local(move |h| {
            compute::check(
                h,
                d.extension_transfer.as_deref(),
                Destination::Market,
                &d.prompt,
            )?;
            let state = &mut h.order_state;
            state.invalidate();
            if state.identity.as_ref() != Some(&identity) {
                return Err(changed());
            }
            state.generation = Some(generation);
            Ok(d)
        })
        .await?;
    let issued = Instant::now();
    let (_, offers) = candidates(&access, &d, &p).await?;
    if offers.is_empty() {
        return Err(unavailable());
    }
    let mut batch = Batch {
        binding: binding(&d)?,
        issued,
        rows: Vec::new(),
    };
    let mut views = Vec::new();
    for offer in offers {
        let token = Uuid::new_v4().to_string();
        let price = offer.price;
        views.push(OrderOffer {
            selection_id: token.clone(),
            node_id: price.node_id.clone(),
            price_version: price.price_version.clone(),
            region: offer.region_id,
            model_version: price.model_version.clone(),
            input_price: price.input_price.0.to_string(),
            output_price: price.output_price.0.to_string(),
            output_limit: price.output_limit.clone(),
            fee_bps: price.fee_bps,
            minimum_hold: offer.estimated_max_amount.0.to_string(),
        });
        batch.rows.push((token, price));
    }
    access
        .local(move |h| {
            h.order_state.check(generation)?;
            compute::check(
                h,
                d.extension_transfer.as_deref(),
                Destination::Market,
                &d.prompt,
            )?;
            if issued.elapsed() >= TTL {
                return Err(stale());
            }
            h.order_state.offers = Some(batch);
            Ok(views)
        })
        .await
}

pub(super) fn consume(s: &mut State, d: &OrderDraft) -> Result<(Uuid, TextPriceView, Instant)> {
    let selection = d.selection_id.as_deref().ok_or_else(stale)?;
    let batch = s.offers.take().ok_or_else(stale)?;
    let generation = s.generation.ok_or_else(stale)?;
    if batch.issued.elapsed() >= TTL
        || batch.binding != binding(d)?
        || s.identity.as_ref() != Some(&(d.user_id.clone(), d.owner_id.clone()))
    {
        return Err(stale());
    }
    let (_, chosen) = batch
        .rows
        .into_iter()
        .find(|(key, _)| key == selection)
        .ok_or_else(stale)?;
    Ok((generation, chosen, batch.issued))
}

pub(super) fn recheck(
    price: &TextPriceView,
    rows: &[TextCapacityOffer],
    issued: Instant,
) -> Result<()> {
    if issued.elapsed() >= TTL || !rows.iter().any(|r| price_matches(price, &r.price)) {
        return Err(stale());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn money(n: &str) -> Money {
        Money::try_from(n.to_owned()).expect("valid amount")
    }
    fn entry(node: &str) -> TextCapacityOffer {
        TextCapacityOffer {
            region_id: "us".into(),
            estimated_max_amount: money("194"),
            price: TextPriceView {
                price_version: format!("price-{node}"),
                node_id: node.into(),
                model_version: "qwen-05b".into(),
                meter_profile_digest: "f".repeat(64),
                input_price: money("2000"),
                output_price: money("6000"),
                output_limit: "32".into(),
                fee_bps: 2000,
            },
        }
    }
    fn draft() -> OrderDraft {
        OrderDraft {
            extension_transfer: None,
            user_id: "alice".into(),
            owner_id: "personal".into(),
            budget_id: "budget".into(),
            model_version: "qwen-05b".into(),
            model_sha256: "e".repeat(64),
            region: "us".into(),
            prompt: "only this message".into(),
            ceiling: "400".into(),
            output_limit: 32,
            consent_to_upload: true,
            selection_id: Some("chosen".into()),
        }
    }
    fn state() -> State {
        State {
            identity: Some(("alice".into(), "personal".into())),
            generation: Some(Uuid::new_v4()),
            offers: Some(Batch {
                binding: binding(&draft()).expect("hash"),
                issued: Instant::now(),
                rows: vec![
                    ("other".into(), entry("A").price),
                    ("chosen".into(), entry("B").price),
                ],
            }),
            quote: None,
        }
    }
    #[test]
    fn selection_is_single_use_and_can_never_fall_back_to_another_node() {
        let mut s = state();
        let (_, selected, issued) = consume(&mut s, &draft()).expect("choose B");
        assert_eq!(selected.node_id, "B");
        assert!(consume(&mut s, &draft()).is_err());
        assert!(recheck(&selected, &[entry("A")], issued).is_err());
        assert!(recheck(&selected, &[entry("A"), entry("B")], issued).is_ok());
        let mut changed = entry("B");
        changed.price.node_id = "A".into();
        assert!(recheck(&selected, &[changed], issued).is_err());
        for field in 0..6 {
            let mut offer = entry("B");
            match field {
                0 => offer.price.input_price = money("1999"),
                1 => offer.price.output_price = money("4000"),
                2 => offer.price.fee_bps = 1000,
                3 => offer.price.meter_profile_digest = "b".repeat(64),
                4 => offer.price.price_version = "replaced".into(),
                _ => offer.price.output_limit = "33".into(),
            }
            assert!(recheck(&selected, &[offer], issued).is_err());
        }
        assert!(recheck(&selected, &[entry("B")], issued - TTL).is_err());
    }
    #[test]
    fn stale_list_changed_prompt_owner_model_and_budgets_are_fenced() {
        for n in 0..11 {
            let mut s = state();
            let mut d = draft();
            match n {
                0 => d.prompt.push(' '),
                1 => d.user_id.push('x'),
                2 => d.owner_id.push('x'),
                3 => d.budget_id.push('x'),
                4 => d.region = "jp".into(),
                5 => d.model_version.push('x'),
                6 => d.model_sha256 = "c".repeat(64),
                7 => d.ceiling = "401".into(),
                8 => d.output_limit = 16,
                9 => d.extension_transfer = Some("another-source".into()),
                _ => d.selection_id = Some("unknown".into()),
            }
            assert!(consume(&mut s, &d).is_err());
            assert!(consume(&mut s, &draft()).is_err());
        }
        let mut s = state();
        s.invalidate();
        assert!(consume(&mut s, &draft()).is_err());
    }
    #[test]
    fn compute_the_discovery_lower_bound_without_trusting_the_response() {
        let mut r = entry("B");
        let p = placement(&draft()).expect("placement");
        assert!(valid_offer(&r, &p, 32).is_ok());
        r.estimated_max_amount = money("193");
        assert!(valid_offer(&r, &p, 32).is_err());
        r.estimated_max_amount = money("194");
        r.price.fee_bps = 10001;
        assert!(valid_offer(&r, &p, 32).is_err());
    }
}
