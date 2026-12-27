//! Local-only draft binding over the catalog and authorized personal offers.
//! The prompt is hashed here but never sent until separate upload approval.
use super::*;
use orange_domain::TextQuote;
use orange_protocol::{
    personal_sharing::{Directory, Preference, Scope, Search, Source},
    pricing::{ReviewedTextModel, TextCapacityOffer},
};
use std::time::Duration;

pub(super) const TTL: Duration = Duration::from_secs(60);

pub(super) struct Batch {
    binding: String,
    issued: Instant,
    rows: Vec<(String, TextPriceView, Option<Pin>)>,
}
fn stale() -> BridgeError {
    failure("ORDER_OFFER_CHANGED")
}
fn unavailable() -> BridgeError {
    failure("ORDER_NO_CAPACITY")
}

// The public 9B model is not interchangeable with an owner's private 9B
// pairing. The meter policy, exact layer and published manifest must match
// both when browsing and when resolving a particular regional selection.
pub(super) fn reviewed_model(model: &ReviewedTextModel) -> bool {
    use orange_model_runtime::market_text as nine;
    if model.model_version != nine::VERSION && model.model_sha256 != nine::SHA256 {
        return true;
    }
    nine::matches(
        &model.model_version,
        &model.model_sha256,
        model.context_tokens,
    ) && model.repository == "registry.ollama.ai/library/qwen3.5:9b"
        && model.revision == "85879493124988ce76ff36a6ac583504cc8d893727db6a0c4f9992a079e6ca49"
        && model.license == "Apache-2.0"
}

pub(super) fn placement(d: &OrderDraft) -> Result<TextPlacement> {
    use orange_model_runtime::market_text as nine;
    let max_amount =
        Money::try_from(d.ceiling.clone()).map_err(|_| failure("ORDER_INPUT_INVALID"))?;
    let p = TextPlacement {
        model_version: d.model_version.clone(),
        region_id: d.region.clone(),
        max_amount,
    };
    let extra = d.additional_regions.as_deref().unwrap_or_default();
    let mut seen = std::collections::BTreeSet::from([&d.region]);
    if !p.valid()
        || extra.len() > 3
        || extra
            .iter()
            .any(|r| !matches!(r.as_str(), "us" | "hk" | "cn" | "jp") || !seen.insert(r))
        || (d.network_scope.is_none() && (!extra.is_empty() || d.preference.is_some()))
        || !(1..=4096).contains(&d.output_limit)
        || !valid(&d.budget_id)
        || !valid_digest(&d.model_sha256)
        || (d.model_version == nine::VERSION) != (d.model_sha256 == nine::SHA256)
        || (d.model_version == nine::VERSION && d.output_limit >= nine::CONTEXT)
        || d.prompt.trim().is_empty()
        || d.prompt.len() > 65536
        || d.prompt.contains('\0')
    {
        return Err(failure("ORDER_INPUT_INVALID"));
    }
    crate::host::gateway::allow_outbound(&d.prompt)?;
    Ok(p)
}

fn binding(d: &OrderDraft) -> Result<String> {
    let data = serde_json::to_vec(&(
        "personal.market.selection.v1",
        &d.network_scope,
        &d.additional_regions,
        &d.preference,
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

pub(super) fn minimum_hold(price: &TextPriceView, limit: u32) -> Result<orange_domain::Credits> {
    TextQuote {
        input_units: 1,
        output_limit: u64::from(limit),
        input_price: price.input_price.0,
        output_price: price.output_price.0,
    }
    .maximum()
    .map_err(|_| invalid())
}
fn valid_offer(offer: &TextCapacityOffer, placement: &TextPlacement, limit: u32) -> Result<()> {
    let price = &offer.price;
    let max = price.output_limit.parse::<u32>().map_err(|_| invalid())?;
    let estimated = minimum_hold(price, limit)?;
    if offer.region_id != placement.region_id
        || price.model_version != placement.model_version
        || !valid(&price.node_id)
        || !valid(&price.price_version)
        || !valid_digest(&price.meter_profile_digest)
        || !account::market_fee(
            price.input_price.0.units() == 0 && price.output_price.0.units() == 0,
            price.fee_bps,
        )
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

pub(super) fn search(d: &OrderDraft, placement: &TextPlacement) -> Result<Search> {
    let (friends, public) = match d.network_scope.as_deref() {
        Some("friends") => (true, false),
        Some("public") => (false, true),
        Some("both") => (true, true),
        _ => return Err(invalid()),
    };
    Ok(Search {
        scope: Scope { friends, public },
        preference: match d.preference.as_deref() {
            None | Some("balanced") => Preference::Balanced,
            Some("speed") => Preference::Speed,
            Some("cost") => Preference::Cost,
            _ => return Err(invalid()),
        },
        region: placement.region_id.clone(),
        model_version: placement.model_version.clone(),
        maximum: placement.max_amount,
        input_units: 1,
        output_limit: d.output_limit,
    })
}

#[derive(Clone)]
pub(super) struct Pin {
    pub selection: Selection,
    pub spec: Search,
    pub limit: u32,
    pub ttl: Duration,
    pub estimated_ms: Option<u32>,
}

fn project(
    directory: Directory,
    spec: Search,
    model: &ReviewedTextModel,
    placement: &TextPlacement,
) -> Result<Vec<(TextCapacityOffer, Option<Pin>)>> {
    if directory.candidates.len() > 10 || directory.observed_unix < 0 {
        return Err(invalid());
    }
    let mut seen = std::collections::BTreeSet::new();
    let mut rows = Vec::new();
    for candidate in directory.candidates {
        let selection = candidate.selection();
        let ttl = selection
            .valid_until
            .checked_sub(directory.observed_unix)
            .ok_or_else(invalid)?;
        if !selection.valid()
            || !(1..=30).contains(&ttl)
            || !spec.scope.allows(selection.source)
            || !seen.insert(selection.offer_id.clone())
            || candidate.model_sha256 != model.model_sha256
            || candidate.model_version != model.model_version
            || candidate.region != spec.region
        {
            return Err(invalid());
        }
        let mut prices = model.offers.iter().filter(|p| candidate.matches_rate(p));
        let Some(price) = prices.next() else { continue };
        if prices.next().is_some() {
            return Err(invalid());
        }
        let mut price = price.clone();
        price.node_id = selection.alias();
        let offer = TextCapacityOffer {
            price,
            region_id: candidate.region,
            estimated_max_amount: candidate.estimated_maximum,
        };
        valid_offer(&offer, placement, spec.output_limit)?;
        if ttl < 2 {
            continue;
        }
        rows.push((
            offer,
            Some(Pin {
                selection,
                spec: spec.clone(),
                limit: model.max_request_bytes,
                ttl: Duration::from_secs((ttl - 1) as u64),
                estimated_ms: candidate.estimated_ms,
            }),
        ));
    }
    Ok(rows)
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct RegionalMatch {
    regions: Vec<String>,
    directory: Directory,
    model: ReviewedTextModel,
}

// Match all authorized regions against a single server snapshot. No draft,
// budget identifier or account details are part of the discovery payload.
async fn directory(access: &Access, d: &OrderDraft, p: &TextPlacement) -> Result<Vec<ScopedOffer>> {
    let spec = search(d, p)?;
    let query = serde_json::json!({"search":spec,"model_sha256":d.model_sha256,
        "additional_regions":d.additional_regions.as_deref().unwrap_or_default()});
    let reply: RegionalMatch = access
        .post("offers/match", &Uuid::new_v4().to_string(), &query)
        .await?;
    matched(d, p, spec, reply)
}

fn matched(
    d: &OrderDraft,
    p: &TextPlacement,
    spec: Search,
    reply: RegionalMatch,
) -> Result<Vec<ScopedOffer>> {
    let RegionalMatch {
        regions,
        directory,
        model,
    } = reply;
    if !regions
        .iter()
        .eq(std::iter::once(&d.region).chain(d.additional_regions.iter().flatten()))
        || !reviewed_model(&model)
        || model.model_version != d.model_version
        || model.model_sha256 != d.model_sha256
        || model.context_tokens <= d.output_limit
        || !(1..=256 * 1024).contains(&model.max_request_bytes)
        || directory.candidates.len() > 10
        || directory.observed_unix < 0
        || directory.candidates.len() != model.offers.len()
        || (directory.more && directory.candidates.len() != 10)
    {
        return Err(invalid());
    }
    let mut rows = Vec::new();
    let mut seen = std::collections::BTreeSet::new();
    for (candidate, price) in directory.candidates.into_iter().zip(&model.offers) {
        if !regions.contains(&candidate.region)
            || candidate.selection().alias() != price.node_id
            || !valid_digest(&price.price_version)
            || !candidate.matches_rate(price)
            || !seen.insert(candidate.offer_id.clone())
        {
            return Err(invalid());
        }
        let mut request = spec.clone();
        request.region.clone_from(&candidate.region);
        let mut local = p.clone();
        local.region_id.clone_from(&candidate.region);
        let page = Directory {
            observed_unix: directory.observed_unix,
            candidates: vec![candidate],
            more: false,
        };
        let mut one = project(page, request, &model, &local)?;
        // Missing or expired terms invalidate the batch, including automatic
        // recommendations. Do not silently skip the selected provider.
        rows.push(one.pop().ok_or_else(stale)?);
    }
    rank(&mut rows, spec.preference);
    Ok(rows)
}

// The scoped catalogue exposes only a commitment. The real version is
// disclosed at review and must open that exact commitment before consent.
pub(super) fn verify_rate(selection: &Selection, commitment: &str, version: &str) -> Result<()> {
    let expected =
        orange_protocol::request_digest("personal-match-rate-v1", &(&selection.offer_id, version))
            .map_err(|_| invalid())?;
    if !valid(version) || commitment != expected {
        return Err(stale());
    }
    Ok(())
}

type ScopedOffer = (TextCapacityOffer, Option<Pin>);

fn rank(rows: &mut Vec<ScopedOffer>, preference: Preference) {
    // Stable tie order follows the explicitly chosen region order and
    // the authenticated ranking within each shard.
    rows.sort_by_key(|(o, p)| {
        let public = p
            .as_ref()
            .is_none_or(|v| v.selection.source == Source::PublicListing);
        let ms = p.as_ref().and_then(|v| v.estimated_ms);
        let latency = (ms.is_none(), ms.unwrap_or_default());
        (
            preference == Preference::Balanced && public,
            (preference == Preference::Speed).then_some(latency),
            o.estimated_max_amount.0.units(),
            latency,
            public,
        )
    });
    rows.truncate(10);
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct CheckedOffer {
    offer_id: String,
    rate: String,
}

pub(super) async fn check_offer(access: &Access, pin: &Pin, price: &TextPriceView) -> Result<()> {
    let reply: CheckedOffer = access
        .post(
            "offers/check",
            &Uuid::new_v4().to_string(),
            &serde_json::json!({"selection":pin.selection,"search":pin.spec}),
        )
        .await?;
    if reply.offer_id != pin.selection.offer_id || reply.rate != price.price_version {
        return Err(stale());
    }
    Ok(())
}

pub(super) fn current(
    pin: &Option<Pin>,
    price: &TextPriceView,
    rows: &[TextCapacityOffer],
    issued: Instant,
) -> Result<()> {
    if let Some(pin) = pin {
        if issued.elapsed() >= pin.ttl || pin.selection.alias() != price.node_id {
            return Err(stale());
        }
        Ok(())
    } else {
        recheck(price, rows, issued)
    }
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
    let offers = if d.network_scope.is_some() {
        directory(&access, &d, &p).await?
    } else {
        candidates(&access, &d, &p)
            .await?
            .1
            .into_iter()
            .map(|o| (o, None))
            .collect()
    };
    if offers.is_empty() {
        return Err(unavailable());
    }
    if offers
        .iter()
        .any(|(_, pin)| pin.as_ref().is_some_and(|v| issued.elapsed() >= v.ttl))
    {
        return Err(stale());
    }
    let mut batch = Batch {
        binding: binding(&d)?,
        issued,
        rows: Vec::new(),
    };
    let mut views = Vec::new();
    for (offer, pin) in offers {
        let token = Uuid::new_v4().to_string();
        let price = offer.price;
        views.push(OrderOffer {
            selection_id: token.clone(),
            source: pin.as_ref().map(|p| {
                match p.selection.source {
                    Source::FriendGrant => "friend_grant",
                    Source::PublicListing => "public_listing",
                }
                .to_owned()
            }),
            provider_alias: pin.as_ref().map(|p| p.selection.provider_alias.clone()),
            estimated_ms: pin.as_ref().and_then(|p| p.estimated_ms),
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
        batch.rows.push((token, price, pin));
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

pub(super) fn consume(
    s: &mut State,
    d: &OrderDraft,
) -> Result<(Uuid, TextPriceView, Instant, Option<Pin>)> {
    let selection = d.selection_id.as_deref().ok_or_else(stale)?;
    let batch = s.offers.take().ok_or_else(stale)?;
    let generation = s.generation.ok_or_else(stale)?;
    if batch.issued.elapsed() >= TTL
        || batch.binding != binding(d)?
        || s.identity.as_ref() != Some(&(d.user_id.clone(), d.owner_id.clone()))
    {
        return Err(stale());
    }
    let (_, chosen, pin) = batch
        .rows
        .into_iter()
        .find(|(key, _, _)| key == selection)
        .ok_or_else(stale)?;
    if pin
        .as_ref()
        .is_some_and(|p| batch.issued.elapsed() >= p.ttl)
        || pin.is_some() != d.network_scope.is_some()
    {
        return Err(stale());
    }
    Ok((generation, chosen, batch.issued, pin))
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
            additional_regions: None,
            preference: None,
            network_scope: None,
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
    #[test]
    fn personal_market_nine_never_accepts_a_different_profile_or_manifest() {
        use orange_model_runtime::market_text as nine;
        use orange_protocol::pricing::CatalogueModality;
        let mut d = draft();
        d.model_version = nine::VERSION.into();
        assert!(placement(&d).is_err());
        d.model_sha256 = nine::SHA256.into();
        assert!(placement(&d).is_ok());
        d.model_version = "orange-private-qwen35-9b".into();
        assert!(placement(&d).is_err());
        let mut model = ReviewedTextModel {
            modality: CatalogueModality::Text,
            model_version: nine::VERSION.into(),
            model_sha256: nine::SHA256.into(),
            repository: "registry.ollama.ai/library/qwen3.5:9b".into(),
            revision: "85879493124988ce76ff36a6ac583504cc8d893727db6a0c4f9992a079e6ca49".into(),
            license: "Apache-2.0".into(),
            context_tokens: nine::CONTEXT,
            max_request_bytes: 65536,
            offers: Vec::new(),
        };
        assert!(reviewed_model(&model));
        model.context_tokens = 8192;
        assert!(!reviewed_model(&model));
        model.context_tokens = nine::CONTEXT;
        model.revision = "0".repeat(64);
        assert!(!reviewed_model(&model));
    }
    #[test]
    fn outbound_guard_denies_paid_discovery_and_upload_before_spending() {
        for scope in [None, Some("friends".into()), Some("public".into())] {
            let mut d = draft();
            d.network_scope = scope;
            d.prompt = "review [仅本机] this text".into();
            assert_eq!(placement(&d).unwrap_err().code, "TEXT_LOCAL_ONLY");
            d.consent_to_upload = false;
            d.selection_id = None;
            assert_eq!(placement(&d).unwrap_err().code, "TEXT_LOCAL_ONLY");
        }
    }
    #[test]
    fn supervised_price_commitment_never_accepts_a_different_offer_or_revision() {
        let mut selection = Selection {
            offer_id: "a".repeat(64),
            provider_alias: "b".repeat(64),
            source: Source::FriendGrant,
            valid_until: 123,
        };
        let reference = orange_protocol::request_digest(
            "personal-match-rate-v1",
            &(&selection.offer_id, "rate-v1"),
        )
        .expect("reference");
        verify_rate(&selection, &reference, "rate-v1").expect("exact price");
        assert!(verify_rate(&selection, &reference, "rate-v2").is_err());
        selection.offer_id = "c".repeat(64);
        assert!(verify_rate(&selection, &reference, "rate-v1").is_err());
    }

    #[test]
    fn explicit_origin_is_scoped_and_bound_to_actual_rate() {
        use orange_protocol::{personal_sharing::Placement, pricing::CatalogueModality};
        let mut d = draft();
        d.network_scope = Some("friends".to_owned());
        let p = placement(&d).unwrap();
        let mut spec = search(&d, &p).unwrap();
        let rate = entry("device").price;
        let fixture_model = || ReviewedTextModel {
            modality: CatalogueModality::Text,
            model_version: d.model_version.clone(),
            model_sha256: d.model_sha256.clone(),
            repository: "local".into(),
            revision: "v1".into(),
            license: "test".into(),
            context_tokens: 2048,
            max_request_bytes: 10000,
            offers: vec![rate.clone()],
        };
        let mut model = fixture_model();
        let page = |source| {
            let route = Placement {
                buyer: d.owner_id.clone(),
                provider: "provider".into(),
                node: rate.node_id.clone(),
                region: p.region_id.clone(),
                model_version: p.model_version.clone(),
                model_sha256: d.model_sha256.clone(),
                policy_epoch: 1,
                source,
                source_id: "term".into(),
                source_revision: 1,
                price_version: rate.price_version.clone(),
                meter_digest: rate.meter_profile_digest.clone(),
                input_price: rate.input_price,
                output_price: rate.output_price,
                output_limit: 32,
                fee_bps: rate.fee_bps,
                context_tokens: 2048,
                end: 400,
            };
            let row = route
                .project("a".repeat(64), money("194"), None, 130)
                .unwrap();
            Directory {
                candidates: vec![row],
                observed_unix: 100,
                more: false,
            }
        };
        assert!(project(page(Source::PublicListing), spec.clone(), &model, &p).is_err());
        let (quote, pin) = project(page(Source::FriendGrant), spec.clone(), &model, &p)
            .unwrap()
            .pop()
            .unwrap();
        assert_ne!(quote.price.node_id, rate.node_id);
        assert!(current(&pin, &quote.price, &[], Instant::now()).is_ok());
        assert!(
            current(
                &pin,
                &quote.price,
                &[],
                Instant::now() - Duration::from_secs(30)
            )
            .is_err()
        );
        // A partial response, a foreign region, or an unmasked physical
        // node must never become an automatic recommendation.
        let make = || {
            let mut page = page(Source::FriendGrant);
            let mut model = fixture_model();
            let offer = &mut page.candidates[0];
            model.offers[0].node_id = offer.selection().alias();
            model.offers[0].price_version = "d".repeat(64);
            offer.price_key = orange_protocol::request_digest(
                "personal-offer-rate-v1",
                &(&offer.offer_id, &model.offers[0]),
            )
            .expect("matching price");
            RegionalMatch {
                regions: vec![d.region.clone()],
                directory: page,
                model,
            }
        };
        let check = |reply| matched(&d, &p, spec.clone(), reply);
        assert_eq!(check(make()).expect("single scoped match").len(), 1);
        let mut missing = make();
        missing.model.offers.clear();
        assert!(check(missing).is_err());
        let mut swapped = make();
        swapped.directory.candidates[0].region = "hk".into();
        assert!(check(swapped).is_err());
        let mut unmasked = make();
        unmasked.model.offers[0].node_id = "stable-id".into();
        assert!(check(unmasked).is_err());
        let mut foreign = make();
        foreign.regions.push("hk".into());
        assert!(check(foreign).is_err());
        spec.scope.public = true;
        model.offers[0].fee_bps += 1;
        assert!(
            project(page(Source::PublicListing), spec, &model, &p)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn regional_search_requires_explicit_unique_regions_and_orders_missing_samples_last() {
        let mut d = draft();
        d.additional_regions = Some(vec!["jp".into()]);
        assert!(placement(&d).is_err());
        d.network_scope = Some("both".into());
        let p = placement(&d).expect("US and Japan");
        let spec = search(&d, &p).expect("bounded scope");
        for bad in [vec!["us"], vec!["jp", "jp"], vec!["any"]] {
            d.additional_regions = Some(bad.into_iter().map(str::to_owned).collect());
            assert!(placement(&d).is_err());
        }
        let make = |id: &str, source: Source, ms: Option<u32>, cost: &str| {
            let mut offer = entry(id);
            offer.estimated_max_amount = money(cost);
            (
                offer,
                Some(Pin {
                    selection: Selection {
                        source,
                        provider_alias: "b".repeat(64),
                        offer_id: "a".repeat(64),
                        valid_until: 120,
                    },
                    spec: spec.clone(),
                    estimated_ms: ms,
                    limit: 2048,
                    ttl: TTL,
                }),
            )
        };
        let all = vec![
            make("friend", Source::FriendGrant, None, "80"),
            make("cheap", Source::PublicListing, Some(500), "10"),
            make("fast", Source::PublicListing, Some(45), "30"),
        ];
        for (mode, first) in [
            (Preference::Balanced, "friend"),
            (Preference::Speed, "fast"),
            (Preference::Cost, "cheap"),
        ] {
            let mut rows = all.clone();
            rank(&mut rows, mode);
            assert_eq!(rows[0].0.price.node_id, first);
        }
        let mut many = all.iter().cycle().take(40).cloned().collect();
        rank(&mut many, Preference::Balanced);
        assert_eq!(many.len(), 10);
    }

    fn state() -> State {
        State {
            identity: Some(("alice".into(), "personal".into())),
            budget_after: None,
            generation: Some(Uuid::new_v4()),
            offers: Some(Batch {
                binding: binding(&draft()).expect("hash"),
                issued: Instant::now(),
                rows: vec![
                    ("other".into(), entry("A").price, None),
                    ("chosen".into(), entry("B").price, None),
                ],
            }),
            quote: None,
        }
    }
    #[test]
    fn selection_is_single_use_and_can_never_fall_back_to_another_node() {
        let mut s = state();
        let (_, selected, issued, _) = consume(&mut s, &draft()).expect("choose B");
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
        for n in 0..14 {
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
                12 => d.additional_regions = Some(vec!["hk".into()]),
                13 => d.preference = Some("speed".into()),
                10 => d.network_scope = Some("public".into()),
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
