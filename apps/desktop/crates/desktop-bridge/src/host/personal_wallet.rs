//! Validate only the viewer's own ledger legs. No wallet data is cached.
use super::{
    account, failure,
    personal_jobs::{Purpose, activity_access},
};
use crate::api::{host::BridgeError, personal_wallet::*};
use reqwest::header;
use std::collections::{HashMap, HashSet};
use uuid::Uuid;

fn uuid(value: &str) -> bool {
    Uuid::parse_str(value).is_ok_and(|u| {
        u.get_version_num() == 4
            && u.get_variant() == uuid::Variant::RFC4122
            && u.to_string() == value
    })
}
fn number(v: &str) -> Option<i64> {
    v.parse::<i64>().ok().filter(|n| n.to_string() == v)
}
fn id(v: &str) -> bool {
    orange_protocol::valid_id(v) && !matches!(v, "." | "..")
}
fn movement(line: &WalletMovement, refunds: bool) -> bool {
    if !uuid(&line.reference)
        || line
            .related_reference
            .as_deref()
            .is_some_and(|v| !uuid(v) || v == line.reference)
        || line.changes.is_empty()
        || line.changes.len() > 8
        || !number(&line.recorded_unix).is_some_and(|v| (1..=253402300799).contains(&v))
    {
        return false;
    }
    let mut amounts = HashMap::new();
    let mut net = 0_i128;
    for c in &line.changes {
        let Some(n) = number(&c.delta) else {
            return false;
        };
        if n == 0
            || !matches!(
                c.bucket.as_str(),
                "gift:available"
                    | "gift:reserved"
                    | "earned:available"
                    | "earned:reserved"
                    | "earned:pending"
                    | "purchased:available"
                    | "purchased:reserved"
                    | "purchased:refund-held"
            )
            || amounts.insert(c.bucket.as_str(), i128::from(n)).is_some()
        {
            return false;
        }
        net += i128::from(n);
    }
    let delta = |k: &str| amounts.get(k).copied().unwrap_or(0);
    let is_refund = matches!(line.kind.as_str(), "refund_hold" | "refund_end");
    if line.net_microcredits != net.to_string()
        || (refunds && !is_refund)
        || is_refund != line.refund.is_some()
        || (is_refund || line.kind == "purchase") != line.order_id.is_some()
        || line.order_id.as_deref().is_some_and(|v| !uuid(v))
    {
        return false;
    }
    if let Some(r) = &line.refund {
        let Some(units) = number(&r.held_microcredits).map(i128::from) else {
            return false;
        };
        if !uuid(&r.refund_id)
            || units <= 0
            || line.related_reference.is_none()
            || !number(&r.amount_minor).is_some_and(|n| n > 0)
            || r.currency.len() != 3
            || !r.currency.bytes().all(|b| b.is_ascii_lowercase())
            || !matches!(
                r.state.as_str(),
                "held"
                    | "authorized"
                    | "approval_lost"
                    | "dispatching"
                    | "unknown"
                    | "pending"
                    | "succeeded"
                    | "failed"
                    | "cancelled"
                    | "review_required"
            )
        {
            return false;
        }
        let held = delta("purchased:refund-held");
        let available = delta("purchased:available");
        if line.kind == "refund_hold" {
            return held == units && available == -units && amounts.len() == 2;
        }
        return held == -units
            && match r.state.as_str() {
                "succeeded" => available == 0 && amounts.len() == 1,
                "failed" | "cancelled" => available == units && amounts.len() == 2,
                _ => false,
            };
    }
    match line.kind.as_str() {
        "reservation" | "release" | "settlement" => {
            if delta("purchased:refund-held") != 0 || delta("earned:pending") != 0 {
                return false;
            }
            ["gift", "earned", "purchased"].iter().all(|source| {
                let a = delta(&format!("{source}:available"));
                let r = delta(&format!("{source}:reserved"));
                match line.kind.as_str() {
                    "reservation" => r >= 0 && a == -r,
                    "release" => r <= 0 && a == -r,
                    _ => r <= 0 && a >= 0 && a <= -r,
                }
            })
        }
        "income_pending" => amounts.len() == 1 && delta("earned:pending") > 0,
        "income_release" => {
            amounts.len() == 2
                && delta("earned:pending") < 0
                && delta("earned:available") > 0
                && net == 0
        }
        "voucher" => {
            amounts.len() == 1 && (delta("purchased:available") > 0 || delta("gift:available") > 0)
        }
        "purchase" => amounts.len() == 1 && delta("purchased:available") > 0,
        "adjustment" => delta("purchased:refund-held") == 0,
        _ => false,
    }
}
fn valid(page: &WalletActivityPage, category: &str, after: Option<&str>) -> bool {
    let b = &page.balances;
    let mut seen = HashSet::new();
    let mut last = i64::MAX;
    id(&page.owner_id)
        && id(&page.user_id)
        && page.scope == Purpose::Activity.scope()
        && page.category == category
        && [
            &b.gift,
            &b.earned,
            &b.purchased,
            &b.reserved_gift,
            &b.reserved_earned,
            &b.reserved_purchased,
            &b.pending_earned,
            &b.refund_held,
        ]
        .into_iter()
        .all(|v| number(v).is_some_and(|n| n >= 0))
        && number(&b.refund_held) <= number(&b.reserved_purchased)
        && page.data.len() <= 16
        && page.data.iter().all(|line| {
            let Some(time) = number(&line.recorded_unix) else {
                return false;
            };
            if time > last {
                return false;
            }
            last = time;
            seen.insert(&line.reference)
                && Some(line.reference.as_str()) != after
                && movement(line, category == "refunds")
        })
        && page.next_cursor.as_ref().is_none_or(|v| {
            page.data.len() == 16 && page.data.last().is_some_and(|l| &l.reference == v)
        })
}
fn invalid() -> BridgeError {
    failure("WALLET_ACTIVITY_INVALID")
}
pub(crate) async fn read(
    handle: String,
    reference: String,
    category: String,
    after: Option<String>,
) -> Result<WalletActivityPage, BridgeError> {
    if !matches!(category.as_str(), "all" | "refunds") || after.as_deref().is_some_and(|s| !uuid(s))
    {
        return Err(invalid());
    }
    let (client, auth) = activity_access(&handle, &reference).await?;
    let mut url = account::profile()?.0;
    url.set_path("/api/v1/automation/wallet-activity");
    url.query_pairs_mut().append_pair("category", &category);
    if let Some(v) = &after {
        url.query_pairs_mut().append_pair("after", v);
    }
    let mut r = client
        .get(url)
        .header(header::AUTHORIZATION, auth)
        .header(header::ACCEPT, "application/json")
        .send()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?;
    match r.status().as_u16() {
        200 => (),
        401 | 403 => return Err(failure("ACCOUNT_KEY_INACTIVE")),
        404 => return Err(failure("WALLET_CURSOR_UNAVAILABLE")),
        _ => return Err(failure("ACCOUNT_READ_UNCONFIRMED")),
    }
    account::check_ledger(&r)?;
    const MAX: usize = 65536;
    if r.content_length().is_some_and(|n| n > MAX as u64)
        || r.headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.split(';').next())
            != Some("application/json")
    {
        return Err(invalid());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = r
        .chunk()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?
    {
        if chunk.len() > MAX - bytes.len() {
            return Err(invalid());
        }
        bytes.extend_from_slice(&chunk);
    }
    let page = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
    if !valid(&page, &category, after.as_deref()) {
        return Err(invalid());
    }
    activity_access(&handle, &reference).await?;
    Ok(page)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn page() -> WalletActivityPage {
        let row = json!({"reference":Uuid::new_v4().to_string(),"related_reference":Uuid::new_v4().to_string(),
            "recorded_unix":"1797140500","kind":"refund_end","net_microcredits":"0","order_id":Uuid::new_v4().to_string(),
            "changes":[{"bucket":"purchased:available","delta":"100"},{"bucket":"purchased:refund-held","delta":"-100"}],
            "refund":{"refund_id":Uuid::new_v4().to_string(),"state":"failed","held_microcredits":"100","currency":"usd","amount_minor":"50"}});
        serde_json::from_value(json!({"scope":"wallet:activity","user_id":"buyer","owner_id":"personal","category":"refunds",
            "balances":{"gift":"9007199254740993","earned":"0","purchased":"100","reserved_gift":"0","reserved_earned":"0",
            "reserved_purchased":"100","refund_held":"100","pending_earned":"45"},"data":[row],"next_cursor":null})).expect("page")
    }
    #[test]
    fn exact_sources_and_refund_outcomes_must_agree() {
        let mut p = page();
        assert!(valid(&p, "refunds", None));
        p.data[0].refund.as_mut().expect("refund").state = "succeeded".into();
        assert!(!valid(&p, "refunds", None));
        p.data[0].changes.remove(0);
        p.data[0].net_microcredits = "-100".into();
        assert!(valid(&p, "refunds", None));
        p.data[0].order_id = None;
        assert!(!valid(&p, "refunds", None));
    }
    #[test]
    fn invalid_balance_cursor_fields_and_cross_scope_are_rejected() {
        let mut p = page();
        assert!(!valid(&p, "all", None));
        assert!(!valid(&p, "refunds", Some(&p.data[0].reference)));
        p.balances.refund_held = "101".into();
        assert!(!valid(&p, "refunds", None));
        p.balances.refund_held = "100".into();
        for bad in ["-1", "-0", "01", "1.0", "9223372036854775808"] {
            p.balances.purchased = bad.into();
            assert!(!valid(&p, "refunds", None));
        }
        let mut duplicate = page();
        duplicate.data.push(duplicate.data[0].clone());
        assert!(!valid(&duplicate, "refunds", None));
        assert!(
            serde_json::from_value::<ActivityChange>(
                json!({"bucket":"earned:pending","delta":"44","buyer_id":"secret"})
            )
            .is_err()
        );
    }
    #[test]
    fn buyer_settlement_is_the_net_of_its_own_legs() {
        let mut p = page();
        p.category = "all".into();
        let line = &mut p.data[0];
        line.refund = None;
        line.order_id = None;
        line.kind = "settlement".into();
        line.changes = [
            ("gift:reserved", "-100"),
            ("earned:reserved", "-80"),
            ("earned:available", "58"),
            ("purchased:reserved", "-80"),
            ("purchased:available", "80"),
        ]
        .into_iter()
        .map(|(k, v)| ActivityChange {
            bucket: k.into(),
            delta: v.into(),
        })
        .collect();
        line.net_microcredits = "-122".into();
        assert!(valid(&p, "all", None));
        p.data[0].changes.push(ActivityChange {
            bucket: "earned:pending".into(),
            delta: "98".into(),
        });
        p.data[0].net_microcredits = "-24".into();
        assert!(!valid(&p, "all", None));
    }
    #[test]
    fn pending_is_separate_from_spendable_earnings() {
        let mut line = page().data.remove(0);
        line.order_id = None;
        line.refund = None;
        line.kind = "income_pending".into();
        line.changes = vec![ActivityChange {
            bucket: "earned:pending".into(),
            delta: "10".into(),
        }];
        line.net_microcredits = "10".into();
        assert!(movement(&line, false));
        assert!(!movement(&line, true));
        line.kind = "income_release".into();
        assert!(!movement(&line, false));
        line.changes[0].delta = "-10".into();
        line.changes.push(ActivityChange {
            bucket: "earned:available".into(),
            delta: "10".into(),
        });
        line.net_microcredits = "0".into();
        assert!(movement(&line, false));
    }
}
