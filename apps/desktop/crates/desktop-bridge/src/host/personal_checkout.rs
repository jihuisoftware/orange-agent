//! Checkout is scoped to one short-lived personal grant. Only the explicit
//! browser action can return a hosted URL. History and recovery never do.
pub(crate) mod refund;
use super::{account, failure, personal_jobs::checkout_session};
use crate::{
    actor,
    api::{host::BridgeError, personal_checkout::*},
};
use orange_protocol::valid_id;
use reqwest::{Client, RequestBuilder, Url, header};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::json;
use uuid::Uuid;
type Result<T> = std::result::Result<T, BridgeError>;

fn invalid() -> BridgeError {
    failure("CHECKOUT_INVALID_RESPONSE")
}
fn stale() -> BridgeError {
    failure("CHECKOUT_SESSION_CHANGED")
}
fn id(v: &str) -> bool {
    valid_id(v) && !matches!(v, "." | "..")
}
fn order_id(v: &str) -> bool {
    Uuid::parse_str(v).is_ok_and(|u| u.to_string() == v && u.get_version_num() == 4)
}
fn amount(v: &str, max: i64) -> bool {
    v.parse::<i64>()
        .is_ok_and(|n| (1..=max).contains(&n) && n.to_string() == v)
}
fn valid_rate(o: &CheckoutOffer, r: &CheckoutRate) -> bool {
    if !matches!(
        (r.region.as_str(), o.currency.as_str()),
        ("us", "usd")
            | ("eu", "eur")
            | ("jp", "jpy")
            | ("hk", "hkd")
            | ("sg", "sgd")
            | ("cn", "cny")
    ) || !id(&r.entity_id)
        || !id(&r.sku)
        || r.sku.len() > 64
        || !id(&r.fx_source)
        || r.fx_source.len() > 64
        || r.channel != "stripe_test"
        || r.product != "hosted_inference"
    {
        return false;
    }
    let number = |raw: &str, min: u128, max: u128| {
        raw.parse::<u128>()
            .ok()
            .filter(|v| v.to_string() == raw && (min..=max).contains(v))
    };
    let (Some(base), Some(n), Some(d), Some(fee), Some(tax), Some(begin), Some(end)) = (
        number(&r.base_usd_minor, 1, 99_999_999),
        number(&r.fx_num, 1, 1_000_000_000_000),
        number(&r.fx_den, 1, 1_000_000_000_000),
        number(&r.fx_fee_minor, 0, 99_999_999),
        number(&r.tax_minor, 0, 99_999_999),
        number(&r.starts_unix, 1, 253402300799),
        number(&r.expires_unix, 1, 253402300799),
    ) else {
        return false;
    };
    let computed = (2 * base * n + d) / (2 * d) + fee + tax;
    begin < end
        && end - begin <= 86400
        && (o.currency != "usd" || (n == d && fee == 0))
        && computed.to_string() == o.amount_minor
}

fn valid_offer(o: &CheckoutOffer) -> bool {
    id(&o.offer_id)
        && o.regional.as_ref().is_none_or(|r| valid_rate(o, r))
        && o.currency.len() == 3
        && o.currency.bytes().all(|b| b.is_ascii_lowercase())
        && amount(&o.amount_minor, 99999999)
        && amount(&o.microcredits, i64::MAX)
        && (!account::usd_sandbox()
            || (o.currency == "usd"
                && o.regional
                    .as_ref()
                    .is_none_or(|r| r.tax_minor == "0" && r.fx_fee_minor == "0")
                && o.amount_minor
                    .parse::<i64>()
                    .is_ok_and(|cents| (cents * 10_000).to_string() == o.microcredits)))
}
fn safe_url(raw: &str) -> bool {
    let Some(suffix) = raw.strip_prefix("https://checkout.stripe.com/c/pay/cs_test_") else {
        return false;
    };
    let sid = suffix.split('#').next().unwrap_or("");
    raw.len() <= 8192
        && raw.bytes().all(|b| b.is_ascii_graphic() && b != b'\\')
        && (1..=172).contains(&sid.len())
        && sid.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        && Url::parse(raw).is_ok_and(|u| u.as_str() == raw && u.query().is_none())
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Wire {
    order_id: String,
    owner_id: String,
    offer: CheckoutOffer,
    state: String,
    checkout_url: Option<String>,
}
impl Wire {
    fn record(self, owner: &str, history: bool, open: bool) -> Result<CheckoutReply> {
        if !order_id(&self.order_id)
            || self.owner_id != owner
            || !valid_offer(&self.offer)
            || !matches!(
                self.state.as_str(),
                "created"
                    | "cancelled"
                    | "dispatching"
                    | "unknown"
                    | "open"
                    | "expired"
                    | "paid_review"
                    | "credited"
                    | "review_required"
            )
            || self.checkout_url.is_some() != (!history && self.state == "open")
            || self.checkout_url.as_deref().is_some_and(|v| !safe_url(v))
        {
            return Err(invalid());
        }
        Ok(CheckoutReply {
            record: CheckoutRecord {
                order_id: self.order_id,
                offer: self.offer,
                state: self.state,
            },
            checkout_url: if open { self.checkout_url } else { None },
        })
    }
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Catalog {
    spending_paused: bool,
    restricted_orders: Vec<String>,
    test_mode: bool,
    user_id: String,
    owner_id: String,
    merchant_id: String,
    offers: Vec<CheckoutOffer>,
    orders: Vec<Wire>,
    next_cursor: Option<String>,
}
impl Catalog {
    fn checked(self) -> Result<CheckoutPage> {
        let mut ids = std::collections::HashSet::new();
        if !self.test_mode
            || !id(&self.user_id)
            || !id(&self.owner_id)
            || !self.merchant_id.strip_prefix("acct_").is_some_and(|v| {
                !v.is_empty() && v.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
            })
            || self.merchant_id.len() > 180
            || self.orders.len() > 20
            || self.offers.len() > 100
            || self
                .offers
                .iter()
                .any(|o| !valid_offer(o) || !ids.insert(&o.offer_id))
            || self
                .next_cursor
                .as_ref()
                .is_some_and(|v| self.orders.last().is_none_or(|o| &o.order_id != v))
        {
            return Err(invalid());
        }
        let mut seen = std::collections::HashSet::new();
        let mut orders = Vec::new();
        for row in self.orders {
            if !seen.insert(row.order_id.clone()) {
                return Err(invalid());
            }
            orders.push(row.record(&self.owner_id, true, false)?.record);
        }
        if (!self.spending_paused && !self.restricted_orders.is_empty())
            || self.restricted_orders.len() > orders.len()
            || self.restricted_orders.windows(2).any(|w| w[0] >= w[1])
            || self.restricted_orders.iter().any(|id| !seen.contains(id))
        {
            return Err(invalid());
        }
        Ok(CheckoutPage {
            spending_paused: self.spending_paused,
            restricted_orders: self.restricted_orders,
            user_id: self.user_id,
            owner_id: self.owner_id,
            merchant_id: self.merchant_id,
            confirmation: Uuid::new_v4().to_string(),
            offers: self.offers,
            orders,
            next_cursor: self.next_cursor,
        })
    }
}

#[derive(Default)]
pub(super) struct State {
    page: Option<CheckoutPage>,
    ticket: Option<Uuid>,
    // Cleared with the checkout grant. Never retain a hosted link, browser
    // input, card code or merchant credential for recovery.
    creation: Option<Creation>,
}
struct Creation {
    order: String,
    offer: CheckoutOffer,
    user: String,
    owner: String,
    merchant: String,
}
struct Access {
    handle: String,
    reference: String,
    client: Client,
    header: header::HeaderValue,
}
impl Access {
    async fn open(handle: String, reference: String) -> Result<Self> {
        actor::call(handle.clone(), move |r, _| {
            let (client, header) = checkout_session(r.current(&handle)?, &reference)?;
            Ok(Self {
                client,
                header,
                handle,
                reference,
            })
        })
        .await
    }
    async fn local<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut State) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let handle = self.handle.clone();
        let reference = self.reference.clone();
        actor::call(handle.clone(), move |r, _| {
            let host = r.current(&handle)?;
            checkout_session(host, &reference)?;
            f(&mut host.checkout_state)
        })
        .await
    }
    async fn send<T: DeserializeOwned>(&self, req: RequestBuilder, expected: u16) -> Result<T> {
        let mut r = req
            .header(header::ACCEPT, "application/json")
            .header(header::AUTHORIZATION, self.header.clone())
            .send()
            .await
            .map_err(|_| failure("CHECKOUT_UNCONFIRMED"))?;
        let status = r.status().as_u16();
        if status != expected {
            return Err(failure(match status {
                401 | 403 => "ACCOUNT_KEY_INACTIVE",
                404 => "CHECKOUT_NOT_AVAILABLE",
                409 | 422 => "CHECKOUT_REJECTED",
                _ => "CHECKOUT_UNCONFIRMED",
            }));
        }
        account::check_ledger(&r)?;
        const MAX: usize = 96 * 1024;
        if r.content_length().is_some_and(|n| n > MAX as u64)
            || r.headers()
                .get(header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok())
                .and_then(|v| v.split(';').next())
                != Some("application/json")
        {
            return Err(invalid());
        }
        let mut buf = Vec::new();
        while let Some(part) = r
            .chunk()
            .await
            .map_err(|_| failure("CHECKOUT_UNCONFIRMED"))?
        {
            if part.len() > MAX - buf.len() {
                return Err(invalid());
            }
            buf.extend_from_slice(&part);
        }
        serde_json::from_slice(&buf).map_err(|_| invalid())
    }
    fn request(
        &self,
        action: &str,
        route: &str,
        order: &str,
        page: &CheckoutPage,
        offer: &CheckoutOffer,
    ) -> Result<RequestBuilder> {
        let body = json!({"user_id":page.user_id,"owner_id":page.owner_id,"merchant_id":page.merchant_id,
            "order_id":order,"action":action,"offer":offer});
        Ok(self
            .client
            .post(endpoint(route)?)
            .header("idempotency-key", order)
            .header(header::CONTENT_TYPE, "application/json")
            .body(body.to_string()))
    }
}
fn endpoint(path: &str) -> Result<Url> {
    let mut url = account::profile()?.0;
    url.set_path(&format!("/api/v1/automation/test-checkout/{path}"));
    Ok(url)
}
pub(crate) async fn catalog(
    handle: String,
    reference: String,
    after: Option<String>,
) -> Result<CheckoutPage> {
    let a = Access::open(handle, reference).await?;
    let mut url = endpoint("catalog")?;
    if let Some(v) = after {
        if !order_id(&v) {
            return Err(invalid());
        }
        url.query_pairs_mut().append_pair("after", &v);
    }
    let ticket = Uuid::new_v4();
    a.local(move |s| {
        s.no_pending_create()?;
        s.ticket = Some(ticket);
        Ok(())
    })
    .await?;
    let wire: Catalog = a.send(a.client.get(url), 200).await?;
    let page = wire.checked()?;
    a.local(move |s| {
        if s.ticket != Some(ticket) {
            return Err(stale());
        }
        if s.page.as_ref().is_some_and(|p| {
            p.owner_id != page.owner_id
                || p.user_id != page.user_id
                || p.merchant_id != page.merchant_id
        }) {
            s.page = None;
            return Err(stale());
        }
        s.page = Some(page.clone());
        Ok(page)
    })
    .await
}
impl State {
    fn no_pending_create(&self) -> Result<()> {
        if self.creation.is_some() {
            return Err(failure("CHECKOUT_CREATION_PENDING"));
        }
        Ok(())
    }

    fn begin_create(
        &mut self,
        confirmation: &str,
        offer: &CheckoutOffer,
        ticket: Uuid,
    ) -> Result<(CheckoutPage, String)> {
        let page = self.consume(confirmation, offer)?;
        let order = Uuid::new_v4().to_string();
        self.creation = Some(Creation {
            order: order.clone(),
            offer: offer.clone(),
            user: page.user_id.clone(),
            owner: page.owner_id.clone(),
            merchant: page.merchant_id.clone(),
        });
        self.ticket = Some(ticket);
        Ok((page, order))
    }

    fn original(&self) -> Result<&Creation> {
        let page = self.page.as_ref().ok_or_else(stale)?;
        self.creation
            .as_ref()
            .filter(|c| {
                c.user == page.user_id && c.owner == page.owner_id && c.merchant == page.merchant_id
            })
            .ok_or_else(stale)
    }

    fn finish_create(
        &mut self,
        ticket: Uuid,
        wire: Wire,
        recovery: bool,
    ) -> Result<CheckoutRecord> {
        if self.ticket != Some(ticket) {
            return Err(stale());
        }
        let original = self.original()?;
        let record = wire.record(&original.owner, false, false)?.record;
        if record.order_id != original.order
            || record.offer != original.offer
            || (!recovery && record.state != "created")
        {
            return Err(invalid());
        }
        let page = self.page.as_mut().ok_or_else(stale)?;
        page.orders.insert(0, record.clone());
        self.creation = None;
        Ok(record)
    }

    fn consume(&mut self, confirmation: &str, offer: &CheckoutOffer) -> Result<CheckoutPage> {
        self.no_pending_create()?;
        let page = self.page.as_mut().ok_or_else(stale)?;
        if page.spending_paused
            || confirmation.is_empty()
            || page.confirmation != confirmation
            || !page.offers.contains(offer)
        {
            return Err(stale());
        }
        page.confirmation.clear();
        Ok(page.clone())
    }
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CardReceipt {
    user_id: String,
    owner_id: String,
    voucher_id: String,
    kind: String,
    unit: String,
    usd_micros: String,
}

pub(crate) async fn redeem(
    handle: String,
    reference: String,
    confirmation: String,
    code: String,
) -> Result<String> {
    if !account::usd_sandbox()
        || !code
            .strip_prefix("OC-")
            .is_some_and(|raw| raw.len() == 32 && raw.bytes().all(|c| c.is_ascii_hexdigit()))
    {
        return Err(failure("CHECKOUT_REJECTED"));
    }
    let a = Access::open(handle, reference).await?;
    let (user, owner) = a
        .local(move |state| {
            state.no_pending_create()?;
            let p = state.page.as_ref().ok_or_else(stale)?;
            if p.spending_paused || confirmation.is_empty() || confirmation != p.confirmation {
                return Err(stale());
            }
            Ok((p.user_id.clone(), p.owner_id.clone()))
        })
        .await?;
    let request = a
        .client
        .post(endpoint("redeem")?)
        .header(header::CONTENT_TYPE, "application/json")
        .body(json!({"user_id":user,"owner_id":owner,"code":code}).to_string());
    let receipt: CardReceipt = a.send(request, 200).await?;
    a.local(move |_| {
        if receipt.user_id != user
            || receipt.owner_id != owner
            || !order_id(&receipt.voucher_id)
            || !matches!(receipt.kind.as_str(), "gift" | "purchased")
            || receipt.unit != "usd-micro-v1"
            || !matches!(
                receipt.usd_micros.as_str(),
                "5000000" | "10000000" | "20000000" | "50000000" | "100000000"
            )
        {
            return Err(invalid());
        }
        Ok(receipt.usd_micros)
    })
    .await
}

pub(crate) async fn create(
    handle: String,
    reference: String,
    confirmation: String,
    offer: CheckoutOffer,
) -> Result<CheckoutRecord> {
    let a = Access::open(handle, reference).await?;
    let ticket = Uuid::new_v4();
    let (page, order, offer) = a
        .local(move |s| {
            let (p, order) = s.begin_create(&confirmation, &offer, ticket)?;
            Ok((p, order, offer))
        })
        .await?;
    let response = a
        .send(a.request("create", "orders", &order, &page, &offer)?, 201)
        .await;
    a.local(move |s| match response {
        Ok(wire) => s.finish_create(ticket, wire, false),
        Err(e) => {
            if s.ticket != Some(ticket) || s.original()?.order != order {
                return Err(stale());
            }
            if e.code == "CHECKOUT_UNCONFIRMED" {
                return Err(failure("CHECKOUT_CREATION_PENDING"));
            }
            s.creation = None;
            Err(e)
        }
    })
    .await
}

/// Read only the previously reserved UUID. A 404 may race the original
/// transaction, so it cannot clear the reservation or permit another POST.
pub(crate) async fn recover_create(handle: String, reference: String) -> Result<CheckoutRecord> {
    let a = Access::open(handle, reference).await?;
    let ticket = Uuid::new_v4();
    let order = a
        .local(move |s| {
            let order = s.original()?.order.clone();
            s.ticket = Some(ticket);
            Ok(order)
        })
        .await?;
    let request = a.client.get(endpoint(&format!("orders/{order}"))?);
    let wire = a.send(request, 200).await.map_err(|e| {
        if matches!(
            e.code.as_str(),
            "CHECKOUT_UNCONFIRMED" | "CHECKOUT_NOT_AVAILABLE"
        ) {
            failure("CHECKOUT_CREATION_PENDING")
        } else {
            e
        }
    })?;
    a.local(move |s| s.finish_create(ticket, wire, true)).await
}
#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Operation {
    Read,
    Open,
    Cancel,
    Reconcile,
}
impl Operation {
    fn allowed(self, state: &str) -> bool {
        match self {
            Self::Read => true,
            Self::Open => matches!(state, "created" | "open"),
            Self::Cancel => state == "created",
            Self::Reconcile => matches!(state, "open" | "paid_review" | "review_required"),
        }
    }
}
pub(crate) async fn act(
    handle: String,
    reference: String,
    order: String,
    op: Operation,
) -> Result<CheckoutReply> {
    if !order_id(&order) {
        return Err(invalid());
    }
    let a = Access::open(handle, reference).await?;
    let id = order.clone();
    let ticket = Uuid::new_v4();
    let (page, offer) = a
        .local(move |s| {
            s.no_pending_create()?;
            let p = s.page.as_mut().ok_or_else(stale)?;
            if p.spending_paused && op == Operation::Open {
                return Err(failure("CHECKOUT_REJECTED"));
            }
            let item = p
                .orders
                .iter_mut()
                .find(|r| r.order_id == id)
                .ok_or_else(stale)?;
            if !op.allowed(&item.state) {
                return Err(failure("CHECKOUT_READ_REQUIRED"));
            }
            // If any write reply is lost, force a fresh authoritative read before
            // offering another action. The checkout link is never saved locally.
            if op != Operation::Read {
                item.state = "unknown".into();
            }
            let offer = item.offer.clone();
            s.ticket = Some(ticket);
            Ok((p.clone(), offer))
        })
        .await?;
    let path = format!("orders/{order}");
    let req = match op {
        Operation::Read => a.client.get(endpoint(&path)?),
        Operation::Open => a.request("open", &format!("{path}/session"), &order, &page, &offer)?,
        Operation::Cancel => {
            a.request("cancel", &format!("{path}/cancel"), &order, &page, &offer)?
        }
        Operation::Reconcile => a.request(
            "reconcile",
            &format!("{path}/reconcile"),
            &order,
            &page,
            &offer,
        )?,
    };
    let wire: Wire = a.send(req, 200).await?;
    let result = wire.record(&page.owner_id, false, op == Operation::Open)?;
    if result.record.order_id != order || result.record.offer != offer {
        return Err(invalid());
    }
    a.local(move |s| {
        if s.ticket != Some(ticket) {
            return Err(stale());
        }
        let row = s
            .page
            .as_mut()
            .ok_or_else(stale)?
            .orders
            .iter_mut()
            .find(|o| o.order_id == order)
            .ok_or_else(stale)?;
        *row = result.record.clone();
        Ok(result)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    const LINK: &str = "https://checkout.stripe.com/c/pay/cs_test_Example_1#opaque";
    fn offer() -> CheckoutOffer {
        CheckoutOffer {
            regional: None,
            offer_id: "dev".into(),
            currency: "usd".into(),
            amount_minor: "500".into(),
            microcredits: "9000".into(),
        }
    }
    #[test]
    fn region_price_recomputes_minor_unit_charges_without_floats() {
        let mut pack = offer();
        pack.currency = "jpy".into();
        pack.amount_minor = "500".into();
        let approved = CheckoutRate {
            region: "jp".into(),
            sku: "sku".into(),
            entity_id: "shop".into(),
            channel: "stripe_test".into(),
            product: "hosted_inference".into(),
            base_usd_minor: "500".into(),
            fx_source: "test".into(),
            fx_num: "9".into(),
            fx_den: "10".into(),
            tax_minor: "40".into(),
            fx_fee_minor: "10".into(),
            starts_unix: "100".into(),
            expires_unix: "400".into(),
        };
        pack.regional = Some(approved.clone());
        assert!(valid_offer(&pack));
        for change in 0..5 {
            let mut invalid = approved.clone();
            match change {
                0 => invalid.fx_den = "0".into(),
                1 => invalid.region = "hk".into(),
                2 => invalid.expires_unix = "100".into(),
                3 => invalid.tax_minor = "41".into(),
                _ => invalid.fx_fee_minor = "010".into(),
            }
            pack.regional = Some(invalid);
            assert!(!valid_offer(&pack));
        }
    }
    fn record() -> Wire {
        Wire {
            order_id: Uuid::new_v4().to_string(),
            owner_id: "alice".into(),
            offer: offer(),
            state: "open".into(),
            checkout_url: Some(LINK.into()),
        }
    }
    fn catalog() -> Catalog {
        Catalog {
            spending_paused: false,
            restricted_orders: vec![],
            test_mode: true,
            user_id: "u".into(),
            owner_id: "alice".into(),
            merchant_id: "acct_merchant".into(),
            offers: vec![offer()],
            orders: Vec::new(),
            next_cursor: None,
        }
    }
    #[test]
    fn dispute_details_are_restricted_to_the_authenticated_page() {
        let mut bad = catalog();
        bad.spending_paused = true;
        bad.restricted_orders.push(Uuid::new_v4().to_string());
        assert!(bad.checked().is_err());
        let mut paused = catalog();
        paused.spending_paused = true;
        let page = paused
            .checked()
            .expect("account restriction applies even on another page");
        let mut state = State {
            page: Some(page.clone()),
            ..Default::default()
        };
        assert!(state.consume(&page.confirmation, &page.offers[0]).is_err());
    }

    #[test]
    fn only_canonical_sandbox_checkout_links() {
        assert!(safe_url(LINK));
        for bad in [
            LINK.replace("cs_test_", "cs_live_"),
            LINK.replace("https", "http"),
            LINK.replace("checkout.", "user@checkout."),
            LINK.replace(".com/", ".com:443/"),
            LINK.replace(".com/", ".com.invalid/"),
            LINK.replace("Example_1", ""),
            LINK.replace("Example_1", "abc%2Fdef"),
            LINK.replace("#", "?"),
            format!("{LINK}\n"),
            "x".repeat(8193),
        ] {
            assert!(!safe_url(&bad));
        }
    }
    #[test]
    fn history_and_reads_do_not_export_links_or_cross_accounts() {
        assert!(record().record("bob", false, false).is_err());
        assert!(record().record("alice", true, false).is_err());
        assert!(
            record()
                .record("alice", false, false)
                .expect("read")
                .checkout_url
                .is_none()
        );
        assert_eq!(
            record()
                .record("alice", false, true)
                .expect("open")
                .checkout_url
                .as_deref(),
            Some(LINK)
        );
        let mut bad = record();
        bad.state = "credited".into();
        assert!(bad.record("alice", false, true).is_err());
        for state in [
            "unknown",
            "dispatching",
            "expired",
            "review_required",
            "paid_review",
            "cancelled",
            "credited",
        ] {
            assert!(!Operation::Open.allowed(state));
            assert!(!Operation::Cancel.allowed(state));
            assert!(Operation::Read.allowed(state));
        }
    }
    #[test]
    fn lost_create_only_recovers_the_reserved_order_for_the_same_grant() {
        let page = catalog().checked().unwrap();
        let mut s = State {
            page: Some(page.clone()),
            ..Default::default()
        };
        let ticket = Uuid::new_v4();
        let (_, id) = s
            .begin_create(&page.confirmation, &offer(), ticket)
            .unwrap();
        assert!(order_id(&id));
        assert!(s.page.as_ref().unwrap().orders.is_empty());
        assert!(
            matches!(s.begin_create(&page.confirmation,&offer(), Uuid::new_v4()),Err(e) if e.code=="CHECKOUT_CREATION_PENDING")
        );
        let wire = || Wire {
            order_id: id.clone(),
            ..record()
        };
        for i in 0..3 {
            let mut wrong = wire();
            match i {
                0 => wrong.order_id = Uuid::new_v4().to_string(),
                1 => wrong.owner_id = "other".into(),
                _ => wrong.offer.offer_id = "other-pack".into(),
            }
            assert!(s.finish_create(ticket, wrong, true).is_err());
            assert_eq!(s.original().unwrap().order, id);
        }
        s.page.as_mut().unwrap().merchant_id = "other".into();
        assert!(s.original().is_err());
        s.page = Some(page);
        assert!(s.finish_create(Uuid::new_v4(), wire(), true).is_err());
        assert!(s.finish_create(ticket, wire(), false).is_err());
        let saved = s.finish_create(ticket, wire(), true).unwrap();
        assert_eq!(saved.order_id, id);
        assert_eq!(saved.state, "open");
        assert!(s.original().is_err());
        assert!(s.finish_create(ticket, wire(), true).is_err());
        assert_eq!(s.page.unwrap().orders.len(), 1);
    }
    #[test]
    fn offer_is_exact_and_approval_consumed_once() {
        let mut bad = catalog();
        bad.test_mode = false;
        assert!(bad.checked().is_err());
        let mut bad = catalog();
        bad.offers[0].amount_minor = "0500".into();
        assert!(bad.checked().is_err());
        let mut bad = catalog();
        bad.offers[0].microcredits = "9223372036854775808".into();
        assert!(bad.checked().is_err());
        let p = catalog().checked().expect("catalog");
        let confirmation = p.confirmation.clone();
        let mut state = State {
            page: Some(p),
            ..Default::default()
        };
        let mut changed = offer();
        changed.currency = "jpy".into();
        assert!(state.consume(&confirmation, &changed).is_err());
        assert!(state.consume(&confirmation, &offer()).is_ok());
        assert!(state.consume(&confirmation, &offer()).is_err());
        assert!(state.consume("", &offer()).is_err());
    }
}
