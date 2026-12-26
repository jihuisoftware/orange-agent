use super::failure;
use crate::api::{account::*, host::BridgeError};
use orange_protocol::{
    account::{PersonalBudgetList, WalletView},
    valid_id,
};
use reqwest::{Certificate, Client, Url, header};
use serde::{Deserialize, de::DeserializeOwned};
use std::time::Duration;
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Profile {
    user_api_origin: String,
    allow_local_development_certificate: bool,
}

pub(super) fn profile() -> Result<(Url, PersonalApiEndpoint), BridgeError> {
    parse_profile(include_str!(
        "../../../../config/personal-account-origin.json"
    ))
}
fn parse_profile(document: &str) -> Result<(Url, PersonalApiEndpoint), BridgeError> {
    let p: Profile =
        serde_json::from_str(document).map_err(|_| failure("ACCOUNT_DEPLOYMENT_INVALID"))?;
    let url = Url::parse(&p.user_api_origin).map_err(|_| failure("ACCOUNT_DEPLOYMENT_INVALID"))?;
    if url.scheme() != "https"
        || url.host().is_none()
        || p.user_api_origin != url.origin().ascii_serialization()
        || (p.allow_local_development_certificate && url.host_str() != Some("127.0.0.1"))
    {
        return Err(failure("ACCOUNT_DEPLOYMENT_INVALID"));
    }
    Ok((
        url,
        PersonalApiEndpoint {
            origin: p.user_api_origin,
            allow_local_development_certificate: p.allow_local_development_certificate,
        },
    ))
}
pub(crate) fn endpoint(handle: &str) -> Result<PersonalApiEndpoint, BridgeError> {
    crate::actor::inspect(handle)?;
    Ok(profile()?.1)
}

pub(super) fn authorization(
    credential: &str,
    prefix: &str,
) -> Result<header::HeaderValue, BridgeError> {
    let (id, secret) = credential
        .strip_prefix(prefix)
        .and_then(|v| v.split_once('.'))
        .ok_or_else(|| failure("ACCOUNT_KEY_INVALID"))?;
    if credential.len() != 105
        || !Uuid::parse_str(id).is_ok_and(|v| {
            v.get_variant() == uuid::Variant::RFC4122
                && v.get_version_num() == 4
                && v.to_string() == id
        })
        || secret.len() != 64
        || !secret
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(failure("ACCOUNT_KEY_INVALID"));
    }
    let mut header = header::HeaderValue::from_str(&format!("Bearer {credential}"))
        .map_err(|_| failure("ACCOUNT_KEY_INVALID"))?;
    header.set_sensitive(true);
    Ok(header)
}

fn allowed_fee(ledger: Option<&str>, free: bool, bps: u16) -> bool {
    match ledger {
        Some("usd-micro-v1") => bps == if free { 0 } else { 500 },
        Some("usd-micro-independent-v1") => bps == 0,
        None => bps <= 10_000,
        _ => false,
    }
}
pub(super) fn market_fee(free: bool, bps: u16) -> bool {
    allowed_fee(ledger_header(), free, bps)
}

pub(super) fn ledger_header() -> Option<&'static str> {
    match std::env::var("ORANGE_USD_SANDBOX").as_deref() {
        Ok("1") => Some("usd-micro-v1"),
        Ok("independent") => Some("usd-micro-independent-v1"),
        _ => None,
    }
}

pub(super) fn usd_sandbox() -> bool {
    ledger_header().is_some()
}

pub(super) fn check_ledger(response: &reqwest::Response) -> Result<(), BridgeError> {
    validate_ledger(response.headers(), ledger_header())
}

fn validate_ledger(headers: &header::HeaderMap, expected: Option<&str>) -> Result<(), BridgeError> {
    let supplied = headers.get_all("x-orange-ledger");
    if supplied.iter().count() != usize::from(expected.is_some())
        || supplied.iter().next().and_then(|v| v.to_str().ok()) != expected
    {
        return Err(failure("ACCOUNT_LEDGER_MISMATCH"));
    }
    Ok(())
}

pub(super) fn transport(
    pairing: Option<&str>,
    endpoint: &PersonalApiEndpoint,
) -> Result<Client, BridgeError> {
    let mut builder = Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .https_only(true)
        .connect_timeout(Duration::from_secs(4))
        .timeout(Duration::from_secs(12));
    if let Some(version) = ledger_header() {
        let mut headers = header::HeaderMap::new();
        headers.insert("x-orange-ledger", header::HeaderValue::from_static(version));
        builder = builder.default_headers(headers);
    }
    if endpoint.allow_local_development_certificate {
        builder = builder.no_proxy();
    }
    if let Some(pem) = pairing {
        if !endpoint.allow_local_development_certificate
            || pem.len() > 16384
            || !pem.trim().starts_with("-----BEGIN CERTIFICATE-----")
            || !pem.trim().ends_with("-----END CERTIFICATE-----")
            || pem.matches("-----BEGIN").count() != 1
            || pem.matches("-----END").count() != 1
        {
            return Err(failure("ACCOUNT_CERTIFICATE_INVALID"));
        }
        let cert = Certificate::from_pem(pem.as_bytes())
            .map_err(|_| failure("ACCOUNT_CERTIFICATE_INVALID"))?;
        builder = builder
            .tls_built_in_root_certs(false)
            .add_root_certificate(cert);
    }
    builder
        .build()
        .map_err(|_| failure("ACCOUNT_TLS_UNAVAILABLE"))
}

async fn get<T: DeserializeOwned>(
    handle: &str,
    credential: &str,
    pem: Option<&str>,
    resource: &str,
    page: Option<(&str, u16)>,
) -> Result<T, BridgeError> {
    crate::actor::inspect(handle)?;
    static READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(4);
    let _permit = READS
        .try_acquire()
        .map_err(|_| failure("ACCOUNT_READ_BUSY"))?;
    let (mut url, endpoint) = profile()?;
    let prefix = if resource == EARNINGS { "oe1." } else { "oa1." };
    let access = authorization(credential, prefix)?;
    url.set_path(resource);
    if let Some((after, limit)) = page {
        if !(1..=100).contains(&limit) || (!after.is_empty() && !valid_id(after)) {
            return Err(failure("ACCOUNT_CURSOR_INVALID"));
        }
        let mut q = url.query_pairs_mut();
        q.append_pair("limit", &limit.to_string());
        if !after.is_empty() {
            q.append_pair("after", after);
        }
    }
    let mut response = transport(pem, &endpoint)?
        .get(url)
        .header(header::AUTHORIZATION, access)
        .header(header::ACCEPT, "application/json")
        .send()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?;
    if response.status() != reqwest::StatusCode::OK {
        return Err(failure(match response.status().as_u16() {
            401 => "ACCOUNT_KEY_INACTIVE",
            403 => "ACCOUNT_SCOPE_DENIED",
            422 if resource == EARNINGS && page.is_some_and(|(after, _)| !after.is_empty()) => {
                "ACCOUNT_CURSOR_INVALID"
            }
            429 => "ACCOUNT_RATE_LIMITED",
            _ => "ACCOUNT_READ_UNCONFIRMED",
        }));
    }
    check_ledger(&response)?;
    const MAX: usize = 65536;
    if response.content_length().is_some_and(|n| n > MAX as u64)
        || response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.split(';').next())
            != Some("application/json")
    {
        return Err(failure("ACCOUNT_RESPONSE_INVALID"));
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?
    {
        if chunk.len() > MAX - bytes.len() {
            return Err(failure("ACCOUNT_RESPONSE_INVALID"));
        }
        bytes.extend_from_slice(&chunk);
    }
    let value = serde_json::from_slice(&bytes).map_err(|_| failure("ACCOUNT_RESPONSE_INVALID"))?;
    crate::actor::inspect(handle)?;
    Ok(value)
}
pub(crate) async fn wallet(
    handle: &str,
    credential: &str,
    pem: Option<&str>,
) -> Result<RemoteWalletView, BridgeError> {
    let v: WalletView = get(
        handle,
        credential,
        pem,
        "/api/v1/automation/account/wallet",
        None,
    )
    .await?;
    if !valid_id(&v.user_id) || !valid_id(&v.owner_id) {
        return Err(failure("ACCOUNT_RESPONSE_INVALID"));
    }
    Ok(RemoteWalletView {
        user_id: v.user_id,
        owner_id: v.owner_id,
        gift: v.gift.into(),
        earned: v.earned.into(),
        purchased: v.purchased.into(),
        reserved_gift: v.reserved_gift.into(),
        reserved_earned: v.reserved_earned.into(),
        reserved_purchased: v.reserved_purchased.into(),
        pending_earned: v.pending_earned.into(),
    })
}
const EARNINGS: &str = "/api/v1/automation/account/earnings";

pub(crate) async fn earnings(
    handle: &str,
    credential: &str,
    pem: Option<&str>,
    after: Option<&str>,
    limit: u16,
) -> Result<RemoteIncomePage, BridgeError> {
    use orange_protocol::account::{ProviderIncomeList, ProviderIncomeState};
    let page: ProviderIncomeList = get(
        handle,
        credential,
        pem,
        EARNINGS,
        Some((after.unwrap_or(""), limit)),
    )
    .await?;
    if !valid_id(&page.user_id)
        || !valid_id(&page.owner_id)
        || page.data.len() > usize::from(limit)
        || page
            .next_cursor
            .as_ref()
            .is_some_and(|cursor| page.data.last().map(|r| &r.job_id) != Some(cursor))
    {
        return Err(failure("ACCOUNT_RESPONSE_INVALID"));
    }
    let mut seen = std::collections::HashSet::new();
    let mut data = Vec::with_capacity(page.data.len());
    for row in page.data {
        if !valid_id(&row.job_id)
            || after == Some(row.job_id.as_str())
            || !seen.insert(row.job_id.clone())
            || row
                .eligible_unix
                .parse::<i64>()
                .ok()
                .is_none_or(|n| n < 0 || n.to_string() != row.eligible_unix)
        {
            return Err(failure("ACCOUNT_RESPONSE_INVALID"));
        }
        data.push(RemoteProviderIncome {
            job_id: row.job_id,
            units: row.units.into(),
            eligible_unix: row.eligible_unix,
            state: match row.state {
                ProviderIncomeState::Pending => "pending",
                ProviderIncomeState::Review => "review",
                ProviderIncomeState::Available => "available",
            }
            .into(),
        });
    }
    Ok(RemoteIncomePage {
        user_id: page.user_id,
        owner_id: page.owner_id,
        data,
        next_cursor: page.next_cursor,
    })
}

pub(crate) async fn budgets(
    handle: &str,
    credential: &str,
    pem: Option<&str>,
    after: Option<&str>,
    limit: u16,
) -> Result<RemoteBudgetPage, BridgeError> {
    if after.is_some_and(|v| !valid_id(v)) {
        return Err(failure("ACCOUNT_CURSOR_INVALID"));
    }
    let v: PersonalBudgetList = get(
        handle,
        credential,
        pem,
        "/api/v1/automation/account/budgets",
        Some((after.unwrap_or(""), limit)),
    )
    .await?;
    if !valid_id(&v.user_id)
        || !valid_id(&v.owner_id)
        || v.data.len() > usize::from(limit)
        || v.next_cursor
            .as_ref()
            .is_some_and(|s| v.data.last().map(|r| &r.root_budget_id) != Some(s))
    {
        return Err(failure("ACCOUNT_RESPONSE_INVALID"));
    }
    let mut data = Vec::new();
    let mut last = after.unwrap_or("").to_owned();
    for row in v.data {
        if !valid_id(&row.scope_id)
            || !valid_id(&row.root_budget_id)
            || row.root_budget_id <= last
            || !matches!(row.status.as_str(), "active" | "closing" | "closed")
            || i128::from(row.spent.0.units()) + i128::from(row.reserved.0.units())
                > i128::from(row.limit.0.units())
        {
            return Err(failure("ACCOUNT_RESPONSE_INVALID"));
        }
        last.clone_from(&row.root_budget_id);
        data.push(RemoteBudgetView {
            root_budget_id: row.root_budget_id,
            scope_id: row.scope_id,
            limit: row.limit.into(),
            spent: row.spent.into(),
            reserved: row.reserved.into(),
            status: row.status,
        });
    }
    Ok(RemoteBudgetPage {
        user_id: v.user_id,
        owner_id: v.owner_id,
        data,
        next_cursor: v.next_cursor,
    })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ClosureEnvelope {
    user_id: String,
    budget: ClosureRow,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ClosureRow {
    owner_id: String,
    root_budget_id: String,
    state: String,
    open_jobs: String,
    reserved: orange_protocol::Money,
    spent: orange_protocol::Money,
    #[serde(deserialize_with = "Option::deserialize")]
    closure_id: Option<String>,
    #[serde(deserialize_with = "Option::deserialize")]
    reason: Option<String>,
}
fn checked_closure(
    wire: ClosureEnvelope,
    root: &str,
    user: &str,
    owner: &str,
) -> Result<RemoteBudgetClosure, BridgeError> {
    let b = wire.budget;
    let count = b
        .open_jobs
        .parse::<i64>()
        .ok()
        .filter(|n| *n >= 0 && n.to_string() == b.open_jobs);
    if wire.user_id != user
        || b.owner_id != owner
        || b.root_budget_id != root
        || count.is_none()
        || !matches!(b.state.as_str(), "active" | "closing" | "closed")
        || b.closure_id.is_some() != b.reason.is_some()
        || b.closure_id.as_ref().is_some_and(|id| !valid_id(id))
        || b.reason.as_deref().is_some_and(|v| v != "cancelled")
        || (b.state == "active" && b.closure_id.is_some())
        || (b.state == "closed" && (count != Some(0) || b.reserved.0.units() != 0))
    {
        return Err(failure("ACCOUNT_RESPONSE_INVALID"));
    }
    Ok(RemoteBudgetClosure {
        root_budget_id: b.root_budget_id,
        state: b.state,
        open_jobs: b.open_jobs,
        reserved: b.reserved.into(),
        spent: b.spent.into(),
        closure_id: b.closure_id,
    })
}

pub(crate) async fn budget_closure(
    handle: &str,
    credential: &str,
    pem: Option<&str>,
    root: &str,
    user: &str,
    owner: &str,
) -> Result<RemoteBudgetClosure, BridgeError> {
    if !valid_id(root) || matches!(root, "." | "..") || !valid_id(user) || !valid_id(owner) {
        return Err(failure("ACCOUNT_BUDGET_INVALID"));
    }
    let path = format!("/api/v1/automation/account/budgets/{root}/closure");
    let value: ClosureEnvelope = get(handle, credential, pem, &path, None).await?;
    checked_closure(value, root, user, owner)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_the_bound_ledger_and_fixed_fee_are_eligible() {
        let official = "usd-micro-v1";
        let independent = "usd-micro-independent-v1";
        for bps in [0, 1, 499, 500, 501, 10000, 10001] {
            assert_eq!(allowed_fee(Some(official), false, bps), bps == 500);
            assert_eq!(allowed_fee(Some(official), true, bps), bps == 0);
            for free in [true, false] {
                assert_eq!(allowed_fee(Some(independent), free, bps), bps == 0);
                assert!(!allowed_fee(Some("other"), free, bps));
            }
        }
        let mut values = header::HeaderMap::new();
        assert!(validate_ledger(&values, None).is_ok());
        assert!(validate_ledger(&values, Some(official)).is_err());
        values.append(
            "x-orange-ledger",
            header::HeaderValue::from_static(official),
        );
        assert!(validate_ledger(&values, Some(official)).is_ok());
        assert!(validate_ledger(&values, Some(independent)).is_err());
        assert!(validate_ledger(&values, None).is_err());
        values.append(
            "x-orange-ledger",
            header::HeaderValue::from_static(official),
        );
        assert!(validate_ledger(&values, Some(official)).is_err());
    }

    #[test]
    fn deployment_origin_and_custom_roots_remain_operator_scoped() {
        for origin in [
            "http://127.0.0.1:43122",
            "https://user@server.test",
            "https://server.test/prefix",
            "https://server.test?next=x",
            "https://server.test/#fragment",
        ] {
            let p = serde_json::json!({"user_api_origin":origin,"allow_local_development_certificate":false});
            assert!(parse_profile(&p.to_string()).is_err());
        }
        let remote = serde_json::json!({"user_api_origin":"https://server.test","allow_local_development_certificate":true});
        assert!(parse_profile(&remote.to_string()).is_err());
        let (_, endpoint) = profile().expect("reviewed default");
        assert!(transport(Some("-----BEGIN PRIVATE KEY-----"), &endpoint).is_err());
        let (_,public)=parse_profile(r#"{"user_api_origin":"https://server.test","allow_local_development_certificate":false}"#).expect("deployment");
        assert!(transport(Some("custom root"), &public).is_err());
    }
    #[test]
    fn bearer_shape_is_exact_and_header_is_sensitive() {
        let t = format!("oa1.{}.{}", Uuid::new_v4(), "a".repeat(64));
        assert!(
            authorization(&t, "oa1.")
                .expect("scoped token")
                .is_sensitive()
        );
        for token in ["", "Bearer token", &format!("{t} "), &t.to_uppercase()] {
            assert!(authorization(token, "oa1.").is_err());
        }
    }
    #[test]
    fn closure_is_bound_to_actor_owner_budget_and_terminal_facts() {
        let row = serde_json::json!({"user_id":"viewer","budget":{"owner_id":"personal","root_budget_id":"root","state":"closing","open_jobs":"1","spent":"9007199254740993","reserved":"0","closure_id":"receipt","reason":"cancelled"}});
        let decode = |v| {
            checked_closure(
                serde_json::from_value(v).expect("valid envelope shape"),
                "root",
                "viewer",
                "personal",
            )
        };
        let valid = decode(row.clone()).expect("pending zero price job");
        assert_eq!(valid.spent, "9007199254740993");
        assert_eq!(valid.open_jobs, "1");
        for (key, value) in [
            ("state", "closed"),
            ("state", "active"),
            ("root_budget_id", "other"),
            ("owner_id", "other"),
            ("open_jobs", "01"),
            ("reason", "unknown"),
        ] {
            let mut wrong = row.clone();
            wrong["budget"][key] = value.into();
            assert!(decode(wrong).is_err());
        }
        let mut another = row.clone();
        another["user_id"] = "other".into();
        assert!(decode(another).is_err());
        for omitted in ["closure_id", "reason"] {
            let mut wrong = row.clone();
            wrong["budget"]
                .as_object_mut()
                .expect("object")
                .remove(omitted);
            assert!(serde_json::from_value::<ClosureEnvelope>(wrong).is_err());
        }
    }
}
