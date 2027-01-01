//! Optional local snapshots provide context only. They never enter the USD
//! calculation, nor may an inferred cause be substituted for an observation.
use super::*;
use std::sync::LazyLock;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Note {
    name: String,
    digest: String,
    paragraph: u32,
    quote: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WithNotes {
    tables: Vec<Table>,
    market: Vec<Note>,
    #[serde(default)]
    word_only: bool,
}

pub(super) fn parse(input: &str) -> Result<(Vec<Table>, Vec<Note>, bool)> {
    let invalid = |_| failure("SALES_INPUT");
    if input.trim_start().starts_with('[') {
        return Ok((serde_json::from_str(input).map_err(invalid)?, vec![], false));
    }
    let WithNotes {
        tables,
        market,
        word_only,
    } = serde_json::from_str(input).map_err(invalid)?;
    let mut unique = HashSet::new();
    if market.len() > 2
        || (market.is_empty() && !word_only)
        || market.iter().any(|n| {
            !clean(&n.name, 160)
                || n.name.contains(['/', '\\'])
                || !clean(&n.quote, 384)
                || !(1..=100000).contains(&n.paragraph)
                || !orange_protocol::valid_digest(&n.digest)
                || !unique.insert(&n.digest)
                || tables.iter().any(|t| t.digest == n.digest)
        })
    {
        return Err(failure("SALES_MARKET"));
    }
    Ok((tables, market, word_only))
}

fn measurement(quote: &str) -> Option<(&str, i128, &str)> {
    static ENTRY: LazyLock<regex::Regex> = LazyLock::new(|| {
        regex::Regex::new(
        r"^([\p{Han}A-Za-z][\p{Han}A-Za-z0-9 _/-]{0,47}?)[ ]*[:：=为][ ]*([+-]?[0-9]{1,16}(?:\.[0-9]{1,6})?)[ ]*(%|％|件|人|次|美元|万元|万件|元|USD|CNY)[。.]?$"
    ).expect("market measure")
    });
    let captures = ENTRY.captures(quote.trim())?;
    let unit = captures.get(3)?.as_str();
    Some((
        captures.get(1)?.as_str().trim(),
        amount(captures.get(2)?.as_str())?,
        if unit == "％" { "%" } else { unit },
    ))
}
fn finding(notes: &[Note]) -> &'static str {
    let [first, second] = notes else {
        return "仅一份市场资料，证据不足。";
    };
    match (measurement(&first.quote), measurement(&second.quote)) {
        (Some((key, left, unit)), Some((other, right, u))) if key == other => {
            if unit != u {
                "单位不同，请核对统计口径。"
            } else if left != right {
                "同名指标数值有分歧，请核对日期和口径。"
            } else {
                "同名指标数值一致，来源独立性待核实。"
            }
        }
        _ => "缺少可直接比较的同名指标。",
    }
}
pub(super) fn append(notes: &[Note], report: &mut Report) -> Result<()> {
    for (i, n) in notes.iter().enumerate() {
        let mut detail = format!(
            "市场资料 {} · {} · 第 {} 段「{}」 · SHA-256 {}",
            i + 1,
            n.name,
            n.paragraph,
            n.quote,
            n.digest
        );
        if i + 1 == notes.len() {
            detail.push_str(&format!(
                "。{}仅供参考，不能据此判断销售变化的原因。",
                finding(notes)
            ));
        }
        if !clean(&detail, 1200) {
            return Err(failure("SALES_MARKET"));
        }
        report.findings.push(detail);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn comparable_units_only_and_no_self_corroboration() {
        let entry = |id: &str, text: &str| serde_json::json!({"name":"report.md","digest":id.repeat(64),"paragraph":2,"quote":text});
        let selected = |id: &str, text: &str| {
            parse(&serde_json::json!({"tables":[],"market":[entry("a","需求：10.25%"),entry(id,text)]}).to_string())
        };
        assert!(selected("a", "需求：12%").is_err());
        for (quote, word) in [
            ("需求：10.250％", "一致"),
            ("需求：10.250001%", "分歧"),
            ("需求：10.25元", "单位不同"),
            ("销售：10.25%", "缺少"),
            ("10%", "缺少"),
        ] {
            assert!(finding(&selected("b", quote).unwrap().1).contains(word));
        }
    }
}
