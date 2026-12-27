//! The app receives an opaque confirmation handle. The original quote, source
//! split and signed-in client stay together in this host until consumed.
#[path = "personal_order_assess.rs"]
mod assess;
mod selection;
use super::extensions::compute::{self, Destination};
use super::{Host, account, failure, personal_jobs};
use crate::{
    actor,
    api::{host::BridgeError, personal_order::*},
};
pub(crate) use assess::read as assessment;
use orange_protocol::{
    ApiError, JobView, Money,
    account::PersonalBudgetList,
    personal_order::{Approval, Consent, Prepare, Review, ReviewError, UploadConsent},
    personal_sharing::{SelectedReview, Selection},
    pricing::{MarketModelList, TextCapacityView, TextPlacement, TextPriceView},
    valid_digest, valid_id,
};
use reqwest::{Client, Url, header};
use rusqlite::{Connection, params};
pub(crate) use selection::discover;
use serde::{Serialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use std::{path::Path, time::Instant};
use uuid::Uuid;
type Result<T> = std::result::Result<T, BridgeError>;
fn invalid() -> BridgeError {
    failure("ORDER_RESPONSE_INVALID")
}
fn changed() -> BridgeError {
    failure("ORDER_SESSION_CHANGED")
}
fn storage<T>(_: T) -> BridgeError {
    failure("ORDER_STORAGE_UNAVAILABLE")
}
fn valid(id: &str) -> bool {
    valid_id(id) && !matches!(id, "." | "..")
}
fn review_error(e: ReviewError) -> BridgeError {
    failure(match e {
        ReviewError::Budget => "ORDER_BUDGET",
        ReviewError::Balance => "ORDER_BALANCE",
        ReviewError::Expired => "ORDER_EXPIRED",
        ReviewError::DifferentAccount => "ORDER_SESSION_CHANGED",
        ReviewError::Invalid => "ORDER_RESPONSE_INVALID",
    })
}

#[derive(Default)]
pub(super) struct State {
    identity: Option<(String, String)>,
    budget_after: Option<String>,
    generation: Option<Uuid>,
    quote: Option<Pending>,
    offers: Option<selection::Batch>,
}
struct Pending {
    extension_transfer: Option<String>,
    confirmation: String,
    review: Review,
    started: Instant,
}
struct Access {
    handle: String,
    reference: String,
    client: Client,
    auth: header::HeaderValue,
    service: String,
}
// A failed capacity lookup cannot have sent the prompt. By contrast, a
// review may already have stored it before checking the live price. Neither
// is a submit. A pricing failure alone never proves a submit was rejected.
fn price_failure(route: &str, status: u16, code: &str) -> Option<&'static str> {
    if code != "PRICING_UNAVAILABLE" {
        return None;
    }
    match (route, status) {
        ("models" | "capacity" | "offers/search" | "offers/match" | "offers/check", 503) => {
            Some("ORDER_PRICING_PREFLIGHT")
        }
        ("models" | "capacity" | "offers/search" | "offers/match" | "offers/check", 409) => {
            Some("ORDER_PRICE_CHANGED_PREFLIGHT")
        }
        ("review" | "offers/review", 503) => Some("ORDER_PRICING_REVIEW"),
        ("review" | "offers/review", 409) => Some("ORDER_PRICE_CHANGED_REVIEW"),
        _ => None,
    }
}

impl Access {
    async fn open(handle: String, reference: String) -> Result<Self> {
        actor::call(handle.clone(), move |registry, _| {
            let (client, auth, service) =
                personal_jobs::order_session(registry.current(&handle)?, &reference)?;
            Ok(Self {
                handle,
                reference,
                client,
                auth,
                service,
            })
        })
        .await
    }
    async fn local<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut Host) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let handle = self.handle.clone();
        let reference = self.reference.clone();
        actor::call(handle.clone(), move |registry, _| {
            let host = registry.current(&handle)?;
            personal_jobs::order_session(host, &reference)?;
            f(host)
        })
        .await
    }
    async fn read<T: DeserializeOwned>(&self, route: &str, pairs: &[(&str, &str)]) -> Result<T> {
        let mut url = endpoint(route)?;
        if !pairs.is_empty() {
            url.query_pairs_mut().extend_pairs(pairs);
        }
        self.send(route, self.client.get(url)).await
    }
    async fn post<T: DeserializeOwned>(
        &self,
        route: &str,
        id: &str,
        body: &impl Serialize,
    ) -> Result<T> {
        let bytes = serde_json::to_vec(body).map_err(|_| invalid())?;
        self.send(
            route,
            self.client
                .post(endpoint(route)?)
                .header("idempotency-key", id)
                .header(header::CONTENT_TYPE, "application/json")
                .body(bytes),
        )
        .await
    }
    async fn send<T: DeserializeOwned>(
        &self,
        route: &str,
        builder: reqwest::RequestBuilder,
    ) -> Result<T> {
        let mut response = builder
            .header(header::AUTHORIZATION, self.auth.clone())
            .header(header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?;
        let code = response.status().as_u16();
        if response.status().is_success() {
            account::check_ledger(&response)?;
        }
        if matches!(code, 401 | 403) {
            return Err(failure("ACCOUNT_KEY_INACTIVE"));
        }
        const LIMIT: usize = 256 * 1024;
        if response.content_length().is_some_and(|n| n > LIMIT as u64)
            || response
                .headers()
                .get(header::CONTENT_TYPE)
                .and_then(|h| h.to_str().ok())
                .and_then(|s| s.split(';').next())
                != Some("application/json")
        {
            return Err(invalid());
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?
        {
            if chunk.len() > LIMIT - bytes.len() {
                return Err(invalid());
            }
            bytes.extend_from_slice(&chunk);
        }
        if code != 200 {
            let err: ApiError = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
            if let Some(reason) = price_failure(route, code, &err.code) {
                return Err(failure(reason));
            }
            return Err(failure(match (code, err.code.as_str()) {
                (409, "OFFER_CHANGED") if route == "offers/check" => "ORDER_OFFER_CHANGED",
                (409, "FUNDING_CHANGED") => "ORDER_FUNDING_CHANGED",
                (409, "QUOTE_EXPIRED") => "ORDER_EXPIRED",
                (409, "INSUFFICIENT_BUDGET" | "BUDGET_EXCEEDED") => "ORDER_BUDGET",
                (409, "INSUFFICIENT_FUNDS") => "ORDER_BALANCE",
                (409, "SPENDING_PAUSED") => "ORDER_PAUSED",
                (409, "TRIAL_NOT_ELIGIBLE") if route == "submit" => "ORDER_SUPPLY_CHANGED",
                (409, "TRIAL_NOT_ELIGIBLE") => "ORDER_TRIAL_EXPIRED",
                (409, "ORDER_REJECTED") => "ORDER_REJECTED",
                (404, _) => "ORDER_NOT_VISIBLE",
                (422, _) => "ORDER_INPUT_INVALID",
                _ => "ORDER_UNAVAILABLE",
            }));
        }
        serde_json::from_slice(&bytes).map_err(|_| invalid())
    }
}
fn endpoint(route: &str) -> Result<Url> {
    let mut url = account::profile()?.0;
    match route {
        "offers/search" | "offers/review" | "offers/status" | "offers/match" | "offers/check" => {
            url.set_path(&format!("/network/v1/{route}"))
        }
        _ => url.set_path(&format!("/api/v1/automation/text-order/{route}")),
    }
    Ok(url)
}
impl State {
    fn check(&self, generation: Uuid) -> Result<()> {
        if self.generation != Some(generation) {
            return Err(changed());
        }
        Ok(())
    }
    fn scope(&self, service: &str) -> Result<String> {
        let (user, owner) = self.identity.as_ref().ok_or_else(changed)?;
        Ok(bookmark_scope(service, user, owner))
    }
    fn invalidate(&mut self) {
        self.offers = None;
        self.generation = None;
        self.quote = None;
    }
}
fn bookmark_scope(service: &str, user: &str, owner: &str) -> String {
    hex::encode(Sha256::digest(
        format!("personal-order/v1\n{service}\n{user}\n{owner}").as_bytes(),
    ))
}

pub(super) fn order_limits(
    root: &Path,
    service: &str,
    key: &crate::api::personal_result::TextResultKey,
) -> Result<(String, i64)> {
    let scope = bookmark_scope(service, &key.user_id, &key.owner_id);
    db(root)?.query_row("SELECT budget,maximum FROM personal_text_orders WHERE scope=?1 AND invocation=?2 AND job=?3",
        params![scope,key.invocation_id,key.job_id],|row|Ok((row.get(0)?,row.get(1)?))).map_err(|_|failure("CANCEL_UNKNOWN_ORDER"))
}

pub(super) fn known_order(
    root: &Path,
    service: &str,
    user: &str,
    owner: &str,
    invocation: &str,
    job: &str,
) -> Result<bool> {
    let scope = bookmark_scope(service, user, owner);
    db(root)?.query_row("SELECT EXISTS(SELECT 1 FROM personal_text_orders WHERE scope=?1 AND invocation=?2 AND job=?3)",
        params![scope,invocation,job],|row|row.get(0)).map_err(storage)
}
fn db(root: &Path) -> Result<Connection> {
    let db = personal_jobs::open(root)?;
    db.execute_batch(
        "PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS personal_text_orders(
            seq INTEGER PRIMARY KEY, scope TEXT NOT NULL, invocation TEXT NOT NULL,
            budget TEXT NOT NULL, maximum INTEGER NOT NULL CHECK(maximum>=0),
            job TEXT, UNIQUE(scope,invocation));",
    )
    .map_err(storage)?;
    // Keep build 20 bookmarks readable. Old clients name columns on
    // insertion, so a rollback creates a legacy row with no route metadata.
    let columns = "SELECT EXISTS(SELECT 1 FROM pragma_table_info('personal_text_orders') WHERE name='approved_route')";
    if !db
        .query_row(columns, [], |r| r.get::<_, bool>(0))
        .map_err(storage)?
    {
        let tx =
            rusqlite::Transaction::new_unchecked(&db, rusqlite::TransactionBehavior::Immediate)
                .map_err(storage)?;
        if !tx
            .query_row(columns, [], |r| r.get::<_, bool>(0))
            .map_err(storage)?
        {
            tx.execute_batch("ALTER TABLE personal_text_orders ADD COLUMN approved_route TEXT CHECK(length(approved_route)<=4096)").map_err(storage)?;
        }
        tx.commit().map_err(storage)?;
    }
    Ok(db)
}
const HISTORY_SIZE: u32 = 12;

fn references(
    db: &Connection,
    scope: &str,
    query: &str,
    unconfirmed: bool,
    before: Option<&str>,
    size: u32,
) -> Result<OrderHistoryPage> {
    if (!query.is_empty() && !valid(query)) || before.is_some_and(|id| !valid(id)) {
        return Err(invalid());
    }
    // Cursor is the invocation (not a global row number). Look it up under
    // the same scope; a missing or foreign cursor cannot restart page one.
    let mut statement = db
        .prepare(
            "SELECT invocation,job FROM personal_text_orders
         WHERE scope=?1 AND (?2='' OR invocation=?2 OR job=?2)
           AND (NOT ?3 OR job IS NULL)
           AND (?4 IS NULL OR seq < (SELECT seq FROM personal_text_orders
                                     WHERE scope=?1 AND invocation=?4))
         ORDER BY seq DESC LIMIT ?5",
        )
        .map_err(storage)?;
    let mut found = statement
        .query(params![
            scope,
            query,
            unconfirmed,
            before,
            i64::from(size) + 1
        ])
        .map_err(storage)?;
    let mut rows = Vec::new();
    while let Some(row) = found.next().map_err(storage)? {
        let invocation_id: String = row.get(0).map_err(storage)?;
        let job_id: Option<String> = row.get(1).map_err(storage)?;
        if !valid(&invocation_id) || job_id.as_deref().is_some_and(|id| !valid(id)) {
            return Err(invalid());
        }
        rows.push(OrderReference {
            invocation_id,
            job_id,
        });
    }
    let next_before = if rows.len() > size as usize {
        rows.pop();
        rows.last().map(|r| r.invocation_id.clone())
    } else {
        None
    };
    Ok(OrderHistoryPage { rows, next_before })
}

fn recent(db: &Connection, scope: &str) -> Result<Vec<OrderReference>> {
    Ok(references(db, scope, "", false, None, 32)?.rows)
}

pub(crate) async fn history(
    handle: String,
    reference: String,
    query: String,
    unconfirmed: bool,
    before: Option<String>,
) -> Result<OrderHistoryPage> {
    let access = Access::open(handle, reference).await?;
    // Never expose local bookmarks on a revoked or repurposed session.
    let page: PersonalBudgetList = access.read("budgets", &[]).await?;
    let service = access.service.clone();
    access
        .local(move |host| {
            let state = &host.order_state;
            if state.identity.as_ref() != Some(&(page.user_id, page.owner_id)) {
                return Err(changed());
            }
            let scope = state.scope(&service)?;
            let db = personal_jobs::read_only(&host.root).map_err(storage)?;
            references(
                &db,
                &scope,
                &query,
                unconfirmed,
                before.as_deref(),
                HISTORY_SIZE,
            )
        })
        .await
}

pub(crate) async fn first_budget(
    handle: String,
    reference: String,
    user: String,
    owner: String,
    limit: String,
    confirmed: bool,
) -> Result<()> {
    let amount = Money::try_from(limit.clone()).map_err(|_| failure("ORDER_INPUT_INVALID"))?;
    if !confirmed
        || amount.0.units() <= 0
        || amount.0.to_string() != limit
        || !valid(&user)
        || !valid(&owner)
    {
        return Err(failure("ORDER_INPUT_INVALID"));
    }
    let access = Access::open(handle, reference).await?;
    let identity = (user, owner);
    let expected = identity.clone();
    access
        .local(move |host| {
            let state = &host.order_state;
            if state.identity.as_ref() != Some(&expected)
                || state.quote.is_some()
                || state.offers.is_some()
            {
                return Err(changed());
            }
            Ok(())
        })
        .await?;
    let body = serde_json::json!({"user_id":identity.0,"owner_id":identity.1,"limit":limit,"confirmed":true});
    let budget: orange_protocol::BudgetView = access
        .post("first-budget", "first-personal-budget", &body)
        .await?;
    if !valid(&budget.root_budget_id)
        || budget.scope_id != "personal"
        || budget.limit.0 != amount.0
        || budget.status != "active"
    {
        return Err(invalid());
    }
    access
        .local(move |host| {
            if host.order_state.identity.as_ref() != Some(&identity) {
                return Err(changed());
            }
            Ok(())
        })
        .await
}

async fn budget_page(access: &Access, after: Option<&str>) -> Result<PersonalBudgetList> {
    let page: PersonalBudgetList = if let Some(cursor) = after {
        if !valid(cursor) {
            return Err(invalid());
        }
        access.read("budgets", &[("after", cursor)]).await?
    } else {
        access.read("budgets", &[]).await?
    };
    if !valid(&page.user_id)
        || !valid(&page.owner_id)
        || page.data.len() > 32
        || page.next_cursor.as_deref().is_some_and(|v| !valid(v))
    {
        return Err(invalid());
    }
    let mut ids = std::collections::BTreeSet::new();
    for b in &page.data {
        if !valid(&b.root_budget_id) || !valid(&b.scope_id) || !ids.insert(&b.root_budget_id) {
            return Err(invalid());
        }
    }
    Ok(page)
}

fn remaining_budget(b: &orange_protocol::BudgetView) -> Result<orange_domain::Credits> {
    b.limit
        .0
        .checked_sub(b.spent.0)
        .and_then(|v| v.checked_sub(b.reserved.0))
        .map_err(|_| invalid())
}

// Check the signed-in account's selected page without sending the prompt,
// prompt length or provider data. Only the quote can establish exact usage.
async fn budget_preflight(
    access: &Access,
    after: Option<&str>,
    d: &OrderDraft,
    price: &TextPriceView,
) -> Result<()> {
    let page = budget_page(access, after)
        .await
        .map_err(|e| match e.code.as_str() {
            "ACCOUNT_KEY_INACTIVE" | "ACCOUNT_LEDGER_MISMATCH" | "ACCOUNT_SCOPE_DENIED" => e,
            _ => failure("ORDER_BUDGET_UNAVAILABLE_PREFLIGHT"),
        })?;
    if page.user_id != d.user_id || page.owner_id != d.owner_id {
        return Err(changed());
    }
    let b = page
        .data
        .iter()
        .find(|b| b.root_budget_id == d.budget_id && b.status == "active")
        .ok_or_else(|| failure("ORDER_BUDGET_PREFLIGHT"))?;
    let minimum = selection::minimum_hold(price, d.output_limit)?;
    if minimum > remaining_budget(b)? {
        return Err(failure("ORDER_BUDGET_PREFLIGHT"));
    }
    Ok(())
}

pub(crate) async fn context(
    handle: String,
    reference: String,
    after: Option<String>,
) -> Result<OrderContext> {
    let access = Access::open(handle, reference).await?;
    let page = budget_page(&access, after.as_deref()).await?;
    let mut budgets = Vec::new();
    for b in page.data {
        if b.status != "active" {
            continue;
        }
        let remaining = remaining_budget(&b)?;
        budgets.push(OrderBudget {
            id: b.root_budget_id,
            label: b.scope_id,
            remaining: remaining.to_string(),
        });
    }
    let service = access.service.clone();
    access
        .local(move |host| {
            let state = &mut host.order_state;
            let identity = (page.user_id.clone(), page.owner_id.clone());
            if state.identity.as_ref().is_some_and(|old| old != &identity) {
                state.invalidate();
                return Err(changed());
            }
            state.identity = Some(identity);
            state.budget_after = after;
            let recent = recent(&db(&host.root)?, &state.scope(&service)?)?;
            Ok(OrderContext {
                user_id: page.user_id,
                owner_id: page.owner_id,
                budgets,
                next_cursor: page.next_cursor,
                recent,
            })
        })
        .await
}
async fn catalog(access: &Access) -> Result<MarketModelList> {
    let market: MarketModelList = access.read("models", &[]).await?;
    if market.data.len() > 100
        || market.data.iter().any(|v| {
            !valid(&v.model_version)
                || !selection::reviewed_model(v)
                || !valid_digest(&v.model_sha256)
                || v.repository.len() > 256
                || v.repository.chars().any(char::is_control)
                || v.context_tokens == 0
                || v.offers.len() > 100
        })
    {
        return Err(invalid());
    }
    Ok(market)
}
fn validate_sharing(page: &SharingStatus, user: &str, owner: &str) -> Result<()> {
    if page.user_id != user || page.owner_id != owner {
        return Err(changed());
    }
    if page.version != 2
        || !matches!(
            page.mode.as_str(),
            "invited" | "market" | "paused" | "expired" | "unconfigured"
        )
        || page.routes.len() > 32
        || page.mode == "unconfigured" && !page.routes.is_empty()
    {
        return Err(invalid());
    }
    let mut nodes = std::collections::BTreeSet::new();
    for route in &page.routes {
        if !nodes.insert(&route.provider_alias)
            || !valid_digest(&route.provider_alias)
            || !matches!(route.source.as_str(), "friend_grant" | "public_listing")
            || (route.source == "public_listing" && (route.held != "0" || route.spent != "0"))
            || !valid(&route.region)
            || route.jobs_left > 100_000
            || !route
                .ends_unix
                .parse::<i64>()
                .is_ok_and(|n| (1..=253402300799).contains(&n) && n.to_string() == route.ends_unix)
            || (route.eligible
                && (!matches!(page.mode.as_str(), "invited" | "market")
                    || route.jobs_left == 0
                    || (!route.free && route.amount_left == "0")))
        {
            return Err(invalid());
        }
        let mut total = 0u64;
        for text in [&route.amount_left, &route.held, &route.spent] {
            let n = text.parse::<u64>().map_err(|_| invalid())?;
            if n.to_string() != *text {
                return Err(invalid());
            }
            total = total.checked_add(n).ok_or_else(invalid)?;
        }
        if total > 1_000_000_000_000
            || (route.free && total != 0)
            || (!route.free && total == 0 && (route.eligible || route.source != "public_listing"))
        {
            return Err(invalid());
        }
    }
    Ok(())
}
pub(crate) async fn sharing(handle: String, reference: String) -> Result<SharingStatus> {
    let access = Access::open(handle, reference).await?;
    let page: SharingStatus = access.read("offers/status", &[]).await?;
    access
        .local(move |host| {
            let (user, owner) = host.order_state.identity.as_ref().ok_or_else(changed)?;
            validate_sharing(&page, user, owner)?;
            Ok(page)
        })
        .await
}

pub(crate) async fn models(handle: String, reference: String) -> Result<Vec<OrderModel>> {
    let access = Access::open(handle, reference).await?;
    let list = catalog(&access).await?;
    let policy: SharingStatus = access.read("offers/status", &[]).await?;
    let enabled = access
        .local(move |h| {
            let (user, owner) = h.order_state.identity.as_ref().ok_or_else(changed)?;
            validate_sharing(&policy, user, owner)?;
            Ok(policy.mode != "unconfigured")
        })
        .await?;
    Ok(list
        .data
        .into_iter()
        .map(|m| OrderModel {
            network_enabled: Some(enabled),
            model_version: m.model_version,
            model_sha256: m.model_sha256,
            repository: m.repository,
            context_tokens: m.context_tokens,
        })
        .collect())
}
pub(crate) async fn discard(handle: String, reference: String) -> Result<()> {
    Access::open(handle, reference)
        .await?
        .local(|h| {
            h.order_state.invalidate();
            Ok(())
        })
        .await
}
fn price_matches(a: &TextPriceView, b: &TextPriceView) -> bool {
    a.model_version == b.model_version
        && a.node_id == b.node_id
        && a.price_version == b.price_version
        && a.fee_bps == b.fee_bps
        && a.meter_profile_digest == b.meter_profile_digest
        && a.input_price == b.input_price
        && a.output_price == b.output_price
        && a.output_limit == b.output_limit
}
fn checked_review(input: &Prepare, price: &TextPriceView, review: &Review) -> Result<()> {
    let terms = &review.terms;
    input.matches(terms).map_err(review_error)?;
    if terms.node_id != price.node_id
        || terms.fee_bps != price.fee_bps
        || terms.input_price != price.input_price
        || terms.output_price != price.output_price
        || terms.quote.meter_profile_digest != price.meter_profile_digest
        || terms.quote.price_version != price.price_version
        || terms.placement.model_version != price.model_version
    {
        return Err(invalid());
    }
    Ok(())
}
pub(crate) async fn prepare(
    handle: String,
    reference: String,
    d: OrderDraft,
) -> Result<OrderQuote> {
    if !d.consent_to_upload {
        return Err(failure("ORDER_UPLOAD_CONSENT_REQUIRED"));
    }
    let mut placement = selection::placement(&d)?;
    let access = Access::open(handle, reference).await?;
    let (ticket, price, issued, pin, after, d) = access
        .local(move |h| {
            compute::check(
                h,
                d.extension_transfer.as_deref(),
                Destination::Market,
                &d.prompt,
            )?;
            let (ticket, price, issued, pin) = selection::consume(&mut h.order_state, &d)?;
            Ok((
                ticket,
                price,
                issued,
                pin,
                h.order_state.budget_after.clone(),
                d,
            ))
        })
        .await?;
    // Check again at upload even after the reviewed offer list was validated.
    if !account::market_fee(
        price.input_price.0.units() == 0 && price.output_price.0.units() == 0,
        price.fee_bps,
    ) {
        return Err(invalid());
    }
    if pin.is_some() {
        selection::current(&pin, &price, &[], issued)?;
    }
    let (max_request_bytes, rows) = if let Some(pin) = &pin {
        if pin.spec.region != d.region
            && !d
                .additional_regions
                .as_ref()
                .is_some_and(|v| v.contains(&pin.spec.region))
        {
            return Err(invalid());
        }
        // A directory result can go stale while the user compares rates.
        // Recheck only the selected offer, before consuming an extension
        // transfer or sending any prompt. Never rematch on the user's behalf.
        selection::check_offer(&access, pin, &price).await?;
        placement.region_id.clone_from(&pin.spec.region);
        (pin.limit, vec![])
    } else {
        selection::candidates(&access, &d, &placement).await?
    };
    selection::current(&pin, &price, &rows, issued)?;
    budget_preflight(&access, after.as_deref(), &d, &price).await?;
    let request = Prepare {
        user_id: d.user_id,
        owner_id: d.owner_id,
        invocation_id: Uuid::new_v4().to_string(),
        root_budget_id: d.budget_id,
        price_version: price.price_version.clone(),
        placement,
        output_limit: d.output_limit,
        prompt: d.prompt,
        consent: UploadConsent::UploadSingleMessageForQuoteV1,
    };
    let bytes = request
        .input()
        .map_err(|_| failure("ORDER_INPUT_INVALID"))?;
    if bytes.len() > max_request_bytes as usize {
        return Err(failure("ORDER_INPUT_INVALID"));
    }
    selection::current(&pin, &price, &rows, issued)?;
    let transfer = d.extension_transfer;
    let request = access
        .local(move |h| {
            h.order_state.check(ticket)?;
            compute::consume(h, transfer.as_deref(), Destination::Market, &request.prompt)?;
            Ok((request, transfer))
        })
        .await?;
    let (request, extension_transfer) = request;
    selection::current(&pin, &price, &rows, issued)?;
    let started = Instant::now();
    let review: Review = if let Some(p) = &pin {
        let body = SelectedReview {
            user_id: request.user_id.clone(),
            owner_id: request.owner_id.clone(),
            invocation_id: request.invocation_id.clone(),
            root_budget_id: request.root_budget_id.clone(),
            search: p.spec.clone(),
            selection: p.selection.clone(),
            prompt: request.prompt.clone(),
            consent: request.consent,
        };
        access
            .post("offers/review", &request.invocation_id, &body)
            .await
    } else {
        access
            .post("review", &request.invocation_id, &request)
            .await
    }
    .map_err(|e| match e.code.as_str() {
        "ACCOUNT_CONNECTION_FAILED" | "ORDER_UNAVAILABLE" | "ORDER_RESPONSE_INVALID" => {
            failure("ORDER_REVIEW_UNCONFIRMED")
        }
        _ => e,
    })?;
    if review.terms.selection.as_ref() != pin.as_ref().map(|p| &p.selection) {
        return Err(invalid());
    }
    let displayed_version = price.price_version.clone();
    let mut request = request;
    let mut price = price;
    if let Some(p) = &pin {
        let actual = &review.terms.quote.price_version;
        selection::verify_rate(&p.selection, &displayed_version, actual)?;
        request.price_version.clone_from(actual);
        price.price_version.clone_from(actual);
    }
    checked_review(&request, &price, &review)?;
    let confirmation = Uuid::new_v4().to_string();
    access
        .local(move |h| {
            h.order_state.check(ticket)?;
            compute::check_quote(h, extension_transfer.as_deref())?;
            let terms = &review.terms;
            let q = &terms.quote;
            let hold = review
                .preview(&request.user_id, &request.owner_id, started.elapsed())
                .map_err(review_error)?;
            let remaining_seconds = review
                .remaining(started.elapsed())
                .map_err(review_error)?
                .as_secs() as u32;
            if remaining_seconds == 0 {
                return Err(failure("ORDER_EXPIRED"));
            }
            let view = OrderQuote {
                price_version: displayed_version,
                confirmation: confirmation.clone(),
                invocation_id: q.invocation_id.clone(),
                user_id: request.user_id,
                owner_id: request.owner_id,
                budget_id: q.root_budget_id.clone(),
                remaining: review.budget_remaining.0.to_string(),
                model_version: terms.placement.model_version.clone(),
                region: terms.placement.region_id.clone(),
                node_id: terms.node_id.clone(),
                input_units: q.input_units.clone(),
                output_limit: q.output_limit.clone(),
                input_price: terms.input_price.0.to_string(),
                output_price: terms.output_price.0.to_string(),
                maximum: q.max_amount.0.to_string(),
                gift: hold.gift.0.to_string(),
                earned: hold.earned.0.to_string(),
                purchased: hold.purchased.0.to_string(),
                remaining_seconds,
            };
            h.order_state.quote = Some(Pending {
                extension_transfer,
                confirmation,
                review,
                started,
            });
            Ok(view)
        })
        .await
}

fn authorize(s: &mut State, confirmation: &str, consent: bool) -> Result<Approval> {
    if !consent {
        return Err(failure("ORDER_HOLD_CONSENT_REQUIRED"));
    }
    if !s
        .quote
        .as_ref()
        .is_some_and(|q| q.confirmation == confirmation)
    {
        return Err(failure("ORDER_CONFIRMATION_INVALID"));
    }
    let pending = s.quote.take().ok_or_else(changed)?;
    s.generation = None;
    let (user, owner) = s.identity.as_ref().ok_or_else(changed)?;
    let hold = pending
        .review
        .preview(user, owner, pending.started.elapsed())
        .map_err(review_error)?;
    Ok(Approval {
        terms: pending.review.terms,
        hold,
        consent: Consent::RemoteTextAndPersonalHoldV1,
    })
}
/// These fields do not reconstruct a quote or identify a device on disk.
#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct ApprovedRoute {
    basis: String,
    output_limit: u32,
    fee_bps: u16,
}
impl ApprovedRoute {
    fn fingerprint(&self, scope: &str, invocation: &str, terms: [&str; 5]) -> Result<String> {
        let bytes = serde_json::to_vec(&(
            "personal.order.route.v1",
            scope,
            invocation,
            terms,
            self.output_limit,
            self.fee_bps,
        ))
        .map_err(storage)?;
        Ok(hex::encode(Sha256::digest(bytes)))
    }
}
fn approved_route(db: &Connection, scope: &str, invocation: &str) -> Result<Option<ApprovedRoute>> {
    let body: Option<String> = db
        .query_row(
            "SELECT approved_route FROM personal_text_orders WHERE scope=? AND invocation=?",
            params![scope, invocation],
            |r| r.get(0),
        )
        .map_err(storage)?;
    body.map(|text| {
        let r: ApprovedRoute = serde_json::from_str(&text).map_err(storage)?;
        if !valid_digest(&r.basis) || r.fee_bps > 10000 || !(1..=4096).contains(&r.output_limit) {
            return Err(invalid());
        }
        Ok(r)
    })
    .transpose()
}
fn remember(db: &Connection, scope: &str, a: &Approval) -> Result<()> {
    let q = &a.terms.quote;
    let mut route = ApprovedRoute {
        basis: String::new(),
        output_limit: q.output_limit.parse().map_err(|_| invalid())?,
        fee_bps: a.terms.fee_bps,
    };
    route.basis = route.fingerprint(
        scope,
        &q.invocation_id,
        [
            &a.terms.node_id,
            &q.price_version,
            &a.terms.input_price.0.to_string(),
            &a.terms.output_price.0.to_string(),
            &q.input_units,
        ],
    )?;
    db.execute(
        "INSERT INTO personal_text_orders(scope,invocation,budget,maximum,approved_route) VALUES(?1,?2,?3,?4,?5)",
        params![
            scope,
            q.invocation_id,
            q.root_budget_id,
            q.max_amount.0.units(),
            serde_json::to_string(&route).map_err(storage)?
        ],
    )
    .map_err(storage)?;
    Ok(())
}
fn record(db: &Connection, scope: &str, invocation: &str, job: JobView) -> Result<OrderReceipt> {
    if job.invocation_id != invocation
        || !valid(&job.job_id)
        || !valid(&job.root_budget_id)
        || !matches!(
            job.execution_state.as_str(),
            "queued" | "running" | "cancelling" | "succeeded" | "failed" | "cancelled"
        )
        || !matches!(
            job.settlement_state.as_str(),
            "pending" | "settled" | "reversed"
        )
        || (job.settlement_state == "settled" && job.charge.is_none())
        || (matches!(
            job.execution_state.as_str(),
            "queued" | "running" | "cancelling"
        ) && (job.settlement_state != "pending" || job.charge.is_some()))
    {
        return Err(invalid());
    }
    let n = db
        .execute(
            "UPDATE personal_text_orders SET job=?1 WHERE scope=?2 AND invocation=?3 AND budget=?4
        AND maximum=?5 AND maximum>=?6 AND (job IS NULL OR job=?1)",
            params![
                job.job_id,
                scope,
                invocation,
                job.root_budget_id,
                job.reserved.0.units(),
                job.charge.map_or(0, |m| m.0.units())
            ],
        )
        .map_err(storage)?;
    if n != 1 {
        return Err(invalid());
    }
    Ok(OrderReceipt {
        invocation_id: job.invocation_id,
        job_id: job.job_id,
        reserved: job.reserved.0.to_string(),
        charge: job.charge.map(|m| m.0.to_string()),
        execution: job.execution_state,
        settlement: job.settlement_state,
    })
}
pub(crate) async fn submit(
    handle: String,
    reference: String,
    confirmation: String,
    consent: bool,
) -> Result<OrderReceipt> {
    let access = Access::open(handle, reference).await?;
    let service = access.service.clone();
    let (scope, approval) = access
        .local(move |h| {
            let scope = h.order_state.scope(&service)?;
            if let Some(q) = &h.order_state.quote {
                compute::check_quote(h, q.extension_transfer.as_deref())?;
            }
            let approval = authorize(&mut h.order_state, &confirmation, consent)?;
            // Commit a minimal bookmark before dispatch. Neither approval nor text
            // is stored, so restart has no means of silently repeating the POST.
            remember(&db(&h.root)?, &scope, &approval)?;
            Ok((scope, approval))
        })
        .await?;
    let invocation = approval.terms.quote.invocation_id.clone();
    let response = access.post("submit", &invocation, &approval).await;
    access
        .local(move |h| submission_result(&db(&h.root)?, &scope, &invocation, response))
        .await
}

// Only a definitive API rejection may retire an unbound bookmark. A
// transport error, malformed receipt, or conflicting local state must
// remain recoverable through a read of the original invocation.
fn submission_result(
    db: &Connection,
    scope: &str,
    invocation: &str,
    response: Result<JobView>,
) -> Result<OrderReceipt> {
    match response {
        Ok(job) => record(db, scope, invocation, job).map_err(|_| failure("ORDER_UNCONFIRMED")),
        Err(e)
            if matches!(
                e.code.as_str(),
                "ORDER_FUNDING_CHANGED"
                    | "ORDER_BALANCE"
                    | "ORDER_BUDGET"
                    | "ORDER_PAUSED"
                    | "ORDER_EXPIRED"
                    | "ORDER_REJECTED"
                    | "ORDER_INPUT_INVALID"
                    | "ORDER_SUPPLY_CHANGED"
            ) =>
        {
            let removed=db.execute(
                "DELETE FROM personal_text_orders WHERE scope=?1 AND invocation=?2 AND job IS NULL",
                params![scope,invocation]
            ).map_err(storage)?;
            if removed != 1 {
                return Err(failure("ORDER_UNCONFIRMED"));
            }
            Err(e)
        }
        Err(e) if e.code == "ACCOUNT_KEY_INACTIVE" => Err(e),
        Err(_) => Err(failure("ORDER_UNCONFIRMED")),
    }
}
pub(crate) async fn recover(
    handle: String,
    reference: String,
    invocation: String,
) -> Result<OrderReceipt> {
    if !valid(&invocation) {
        return Err(invalid());
    }
    let access = Access::open(handle, reference).await?;
    let service = access.service.clone();
    let id = invocation.clone();
    let scope=access.local(move|h|{
        let scope=h.order_state.scope(&service)?;
        let exists:bool=db(&h.root)?.query_row("SELECT EXISTS(SELECT 1 FROM personal_text_orders WHERE scope=?1 AND invocation=?2)",
            params![scope,id],|row|row.get(0)).map_err(storage)?;
        if !exists{return Err(failure("ORDER_NOT_VISIBLE"));}
        Ok(scope)
    }).await?;
    let job = access.read(&format!("orders/{invocation}"), &[]).await?;
    access
        .local(move |h| record(&db(&h.root)?, &scope, &invocation, job))
        .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use orange_protocol::personal_order::{Sources, Terms};
    use orange_protocol::pricing::TextQuoteView;
    fn money(v: &str) -> Money {
        Money::try_from(v.to_owned()).expect("canonical credits")
    }
    #[test]
    fn pricing_errors_never_authorize_submit_replay() {
        let kind = |route, code| price_failure(route, code, "PRICING_UNAVAILABLE");
        for before in [
            "models",
            "capacity",
            "offers/search",
            "offers/match",
            "offers/check",
        ] {
            assert_eq!(kind(before, 503), Some("ORDER_PRICING_PREFLIGHT"));
            assert_eq!(kind(before, 409), Some("ORDER_PRICE_CHANGED_PREFLIGHT"));
        }
        for route in ["review", "offers/review"] {
            assert_eq!(kind(route, 503), Some("ORDER_PRICING_REVIEW"));
            assert_eq!(kind(route, 409), Some("ORDER_PRICE_CHANGED_REVIEW"));
        }
        for code in [409, 503] {
            for route in ["submit", "orders/abc", "sharing", "budgets"] {
                assert_eq!(kind(route, code), None);
            }
        }
        assert_eq!(kind("review", 401), None);
        assert_eq!(price_failure("review", 503, "SOME_OTHER_ERROR"), None);
    }
    fn sample() -> (Prepare, TextPriceView, State) {
        let placement = TextPlacement {
            model_version: "qwen-05b".into(),
            region_id: "jp".into(),
            max_amount: money("300"),
        };
        let request = Prepare {
            user_id: "alice".into(),
            owner_id: "personal".into(),
            invocation_id: "original".into(),
            root_budget_id: "budget".into(),
            price_version: "v1".into(),
            placement: placement.clone(),
            output_limit: 32,
            prompt: "Private single message".into(),
            consent: UploadConsent::UploadSingleMessageForQuoteV1,
        };
        let price = TextPriceView {
            price_version: "v1".into(),
            model_version: "qwen-05b".into(),
            node_id: "device".into(),
            meter_profile_digest: "d".repeat(64),
            input_price: money("2000"),
            output_price: money("6000"),
            output_limit: "32".into(),
            fee_bps: 2000,
        };
        let review = Review {
            terms: Terms {
                selection: None,
                user_id: "alice".into(),
                owner_id: "personal".into(),
                input_version_id: "v".into(),
                input_sha256: hex::encode(Sha256::digest(request.input().expect("single message"))),
                quote: TextQuoteView {
                    quote_id: "q".into(),
                    root_budget_id: "budget".into(),
                    invocation_id: "original".into(),
                    request_projection_digest: "e".repeat(64),
                    price_version: "v1".into(),
                    meter_profile_digest: "d".repeat(64),
                    input_units: "34".into(),
                    output_limit: "32".into(),
                    max_amount: money("260"),
                    expires_at_unix: "160".into(),
                },
                placement,
                node_id: "device".into(),
                input_price: price.input_price,
                output_price: price.output_price,
                fee_bps: 2000,
            },
            observed_unix: "100".into(),
            budget_remaining: money("280"),
            available: Sources {
                gift: money("100"),
                earned: money("80"),
                purchased: money("200"),
            },
        };
        let state = State {
            identity: Some(("alice".into(), "personal".into())),
            budget_after: None,
            generation: Some(Uuid::new_v4()),
            offers: None,
            quote: Some(Pending {
                extension_transfer: None,
                confirmation: "one-use".into(),
                review,
                started: Instant::now(),
            }),
        };
        (request, price, state)
    }
    fn job() -> JobView {
        JobView {
            job_id: "job-1".into(),
            invocation_id: "original".into(),
            root_budget_id: "budget".into(),
            execution_state: "queued".into(),
            settlement_state: "pending".into(),
            reserved: money("260"),
            charge: None,
        }
    }
    #[test]
    fn quote_bound_to_input_model_region_price_and_recipient() {
        let (mut req, price, state) = sample();
        let review = state.quote.expect("review").review;
        checked_review(&req, &price, &review).expect("consistent quote");
        for field in [
            "model",
            "price",
            "region",
            "input",
            "recipient",
            "version",
            "meter",
        ] {
            let mut r = review.clone();
            match field {
                "model" => r.terms.placement.model_version = "other".into(),
                "price" => r.terms.fee_bps = 2001,
                "region" => r.terms.placement.region_id = "us".into(),
                "input" => r.terms.input_sha256 = "0".repeat(64),
                "recipient" => r.terms.node_id = "elsewhere".into(),
                "version" => r.terms.quote.price_version = "v2".into(),
                _ => r.terms.quote.meter_profile_digest = "0".repeat(64),
            }
            assert!(checked_review(&req, &price, &r).is_err(), "{field}");
        }
        req.prompt.push('!');
        assert!(checked_review(&req, &price, &review).is_err());
    }
    #[test]
    fn explicit_one_use_confirmation_expires_and_cannot_cross_accounts() {
        let (_, _, mut state) = sample();
        assert!(authorize(&mut state, "one-use", false).is_err());
        assert!(authorize(&mut state, "other", true).is_err());
        assert_eq!(
            authorize(&mut state, "one-use", true)
                .expect("approved")
                .hold
                .units(),
            [100, 80, 80]
        );
        assert!(authorize(&mut state, "one-use", true).is_err());
        let (_, _, mut state) = sample();
        state.identity = Some(("bob".into(), "personal".into()));
        assert!(authorize(&mut state, "one-use", true).is_err());
        let (_, _, mut state) = sample();
        state.quote.as_mut().expect("pending").started -= std::time::Duration::from_secs(59);
        assert_eq!(
            authorize(&mut state, "one-use", true)
                .expect_err("expired")
                .code,
            "ORDER_EXPIRED"
        );
        let (_, _, mut state) = sample();
        state.invalidate();
        assert!(authorize(&mut state, "one-use", true).is_err());
    }
    #[test]
    fn migrate_legacy_orders_preserves_unattributed_rows_and_scopes() {
        let tmp = tempfile::tempdir().expect("temp");
        let root = tmp.path().canonicalize().expect("root");
        let c = personal_jobs::open(&root).expect("legacy database");
        c.execute_batch("CREATE TABLE personal_text_orders(seq INTEGER PRIMARY KEY,scope TEXT NOT NULL,invocation TEXT NOT NULL,budget TEXT NOT NULL,maximum INTEGER NOT NULL,job TEXT,UNIQUE(scope,invocation));
          INSERT INTO personal_text_orders(scope,invocation,budget,maximum) VALUES('scope','original','budget',260);").expect("seed");
        drop(c);
        for _ in 0..2 {
            let c = db(&root).expect("upgrade");
            record(&c, "scope", "original", job()).expect("legacy job");
            assert!(
                approved_route(&c, "scope", "original")
                    .expect("legacy metadata")
                    .is_none()
            );
            assert!(approved_route(&c, "other", "original").is_err());
        }
    }
    #[test]
    fn history_pages_are_scoped_and_stable_across_newer_orders() {
        let dir = tempfile::tempdir().expect("private");
        let root = dir.path().canonicalize().expect("root");
        let writable = db(&root).expect("open");
        let insert = |scope: &str, n: u32| {
            writable.execute("INSERT INTO personal_text_orders(scope,invocation,job,budget,maximum) VALUES(?1,?2,?3,'budget',260)",
                params![scope,format!("call-{n}"),(n%2==0).then(||format!("job-{n}"))]).expect("seed");
        };
        for i in 1..=40 {
            insert("alice", i);
        }
        insert("bob", 50);
        let c = personal_jobs::read_only(&root).expect("read");
        let browse = |q: &str, pending, cursor: Option<&str>| {
            references(&c, "alice", q, pending, cursor, HISTORY_SIZE).expect("browse")
        };
        let first = browse("", false, None);
        assert_eq!(first.rows.len(), 12);
        assert_eq!(first.next_before.as_deref(), Some("call-29"));
        insert("alice", 41);
        let second = browse("", false, first.next_before.as_deref());
        assert_eq!(second.rows[0].invocation_id, "call-28");
        assert_eq!(browse("job-2", false, None).rows[0].invocation_id, "call-2");
        assert_eq!(browse("call-1", true, None).rows.len(), 1);
        assert!(
            browse("", true, None)
                .rows
                .iter()
                .all(|r| r.job_id.is_none())
        );
        assert!(browse("job-2", true, None).rows.is_empty());
        assert!(browse("job-50", false, None).rows.is_empty());
        assert!(browse("", false, Some("call-50")).rows.is_empty());
        assert!(references(&c, "alice", "%", false, None, 12).is_err());
        assert!(c.execute("DELETE FROM personal_text_orders", []).is_err());
    }
    #[test]
    fn lost_capacity_only_retires_the_matching_pending_bookmark() {
        let dir = tempfile::tempdir().expect("private temp");
        let root = dir.path().canonicalize().expect("canonical path");
        let store = db(&root).expect("open");
        let (_, _, mut state) = sample();
        let scope = state.scope("service").expect("bound");
        let a = authorize(&mut state, "one-use", true).expect("approved");
        remember(&store, &scope, &a).expect("pending");
        let fail = |scope: &str, code| {
            submission_result(&store, scope, "original", Err(failure(code)))
                .err()
                .expect("not accepted")
                .code
        };
        assert_eq!(fail("another", "ORDER_SUPPLY_CHANGED"), "ORDER_UNCONFIRMED");
        for code in [
            "ACCOUNT_CONNECTION_FAILED",
            "ORDER_RESPONSE_INVALID",
            "ORDER_UNAVAILABLE",
        ] {
            assert_eq!(fail(&scope, code), "ORDER_UNCONFIRMED");
        }
        assert_eq!(recent(&store, &scope).expect("still pending").len(), 1);
        assert_eq!(fail(&scope, "ORDER_SUPPLY_CHANGED"), "ORDER_SUPPLY_CHANGED");
        assert!(recent(&store, &scope).expect("rejected").is_empty());
        remember(&store, &scope, &a).expect("fixture pending");
        record(&store, &scope, "original", job()).expect("confirmed");
        assert_eq!(fail(&scope, "ORDER_SUPPLY_CHANGED"), "ORDER_UNCONFIRMED");
        assert!(
            known_order(&root, "service", "alice", "personal", "original", "job-1")
                .expect("retained")
        );
    }

    #[test]
    fn crash_bookmark_cannot_reconstruct_a_post_or_accept_another_job() {
        let dir = tempfile::tempdir().expect("private temp");
        // Match the Host's canonical root, including macOS /var -> /private/var.
        let root = dir.path().canonicalize().expect("host storage path");
        let (_, _, mut state) = sample();
        let scope = state.scope("service").expect("bound");
        let a = authorize(&mut state, "one-use", true).expect("approved");
        {
            let store = db(&root).expect("open");
            remember(&store, &scope, &a).expect("persist before post");
            assert!(remember(&store, &scope, &a).is_err());
        }
        let store = db(&root).expect("reopen");
        let rows = recent(&store, &scope).expect("recover");
        assert_eq!(rows.len(), 1);
        assert!(rows[0].job_id.is_none());
        assert!(
            !known_order(&root, "service", "alice", "personal", "original", "job-1")
                .expect("pending")
        );
        assert!(
            recent(&store, &state.scope("another").expect("other service"))
                .expect("read")
                .is_empty()
        );
        state.identity = Some(("bob".into(), "personal".into()));
        let other = state.scope("service").expect("different account");
        assert!(recent(&store, &other).expect("read").is_empty());
        assert!(record(&store, &other, "original", job()).is_err());
        // The job's reserved field is the original hold, even after settlement.
        // No mismatched receipt may bind an invocation to a different job.
        for amount in ["259", "261"] {
            let mut bad = job();
            bad.job_id = "substituted".into();
            bad.reserved = money(amount);
            assert!(record(&store, &scope, "original", bad).is_err());
        }
        let mut bad = job();
        bad.execution_state = "cancelled".into();
        bad.settlement_state = "settled".into();
        bad.charge = Some(money("261"));
        assert!(record(&store, &scope, "original", bad).is_err());
        let mut bad = job();
        bad.execution_state = "cancelling".into();
        bad.settlement_state = "settled".into();
        bad.charge = Some(money("0"));
        assert!(record(&store, &scope, "original", bad).is_err());
        let mut bad = job();
        bad.root_budget_id = "new".into();
        assert!(record(&store, &scope, "original", bad).is_err());
        record(&store, &scope, "original", job()).expect("validated job");
        let route = approved_route(&store, &scope, "original")
            .expect("read pin")
            .expect("present");
        let expected = ["device", "v1", "2000", "6000", "34"];
        assert_eq!(
            route.basis,
            route
                .fingerprint(&scope, "original", expected)
                .expect("original")
        );
        assert_ne!(
            route.basis,
            route
                .fingerprint(&scope, "swapped", expected)
                .expect("swapped")
        );
        let mut bad = job();
        bad.job_id = "swapped".into();
        assert!(record(&store, &scope, "original", bad).is_err());
        assert_eq!(
            recent(&store, &scope).expect("one")[0].job_id.as_deref(),
            Some("job-1")
        );
        drop(store);
        assert!(
            known_order(&root, "service", "alice", "personal", "original", "job-1")
                .expect("bound result")
        );
        for (service, user, owner, invocation, job) in [
            ("new", "alice", "personal", "original", "job-1"),
            ("service", "bob", "personal", "original", "job-1"),
            ("service", "alice", "other", "original", "job-1"),
            ("service", "alice", "personal", "other", "job-1"),
            ("service", "alice", "personal", "original", "job-2"),
        ] {
            assert!(
                !known_order(&root, service, user, owner, invocation, job).expect("unbound result")
            );
        }
        let bytes = std::fs::read(root.join("personal-jobs.sqlite")).expect("database");
        for denied in [
            "Private single message",
            "device",
            "one-use",
            "qwen-05b",
            "alice",
            "ot1.",
        ] {
            assert!(!bytes.windows(denied.len()).any(|v| v == denied.as_bytes()));
        }
    }

    #[cfg(unix)]
    #[test]
    fn linked_order_bookmarks_fail_closed() {
        let dir = tempfile::tempdir().expect("temp");
        let root = dir.path().canonicalize().expect("host storage path");
        let source = root.join("unrelated");
        std::fs::write(&source, b"keep").expect("create fixture");
        std::os::unix::fs::symlink(&source, root.join("personal-jobs.sqlite")).expect("test link");
        assert!(db(&root).is_err());
        assert_eq!(std::fs::read(&source).expect("unchanged"), b"keep");
    }
}

#[cfg(test)]
mod trial_tests {
    use super::*;
    #[test]
    fn eligibility_requires_exact_identity_and_bounded_credits() {
        let mut p = SharingStatus {
            version: 2,
            sandbox_funds: false,
            user_id: "alice".into(),
            owner_id: "buyer".into(),
            mode: "invited".into(),
            routes: vec![SharingRoute {
                region: "jp".into(),
                provider_alias: "b".repeat(64),
                source: "friend_grant".into(),
                free: false,
                eligible: true,
                amount_left: "50".into(),
                held: "2".into(),
                spent: "1".into(),
                jobs_left: 1,
                ends_unix: "1800000000".into(),
            }],
        };
        assert!(validate_sharing(&p, "alice", "buyer").is_ok());
        assert!(validate_sharing(&p, "alice", "other").is_err());
        assert!(validate_sharing(&p, "bob", "buyer").is_err());
        let mut free = p.clone();
        free.routes[0].free = true;
        assert!(validate_sharing(&free, "alice", "buyer").is_err());
        free.routes[0].amount_left = "0".into();
        free.routes[0].held = "0".into();
        free.routes[0].spent = "0".into();
        assert!(validate_sharing(&free, "alice", "buyer").is_ok());
        free.routes[0].free = false;
        assert!(validate_sharing(&free, "alice", "buyer").is_err());
        p.routes[0].jobs_left = 0;
        assert!(validate_sharing(&p, "alice", "buyer").is_err());
        p.routes[0].eligible = false;
        p.routes[0].held = "01".into();
        assert!(validate_sharing(&p, "alice", "buyer").is_err());
    }
}
