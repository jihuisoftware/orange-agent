//! Pure local aggregation of reviewed spreadsheet columns. This tool cannot
//! open paths, write files, make model requests or touch the wallet.
use super::*;
mod market;
pub(crate) mod receipts;
mod revisions;
pub(super) use revisions::accounting;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};

const SCALE: i128 = 1_000_000;
const MAX_MICROS: i128 = 1_000_000_000_000_000_000_000_000;
type Outcome<T> = std::result::Result<T, Problem>;

#[derive(Debug)]
struct Problem(&'static str, Option<usize>, Option<u32>);

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Mapping {
    group: String,
    amount: Option<String>,
    quantity: Option<String>,
    unit: Option<String>,
    date: Option<String>,
    currency: Option<String>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Table {
    name: String,
    digest: String,
    sheet: String,
    calendar: String,
    hidden_rows: u32,
    hidden_columns: u32,
    mapping: Mapping,
    rows: Vec<Line>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Line {
    row: u32,
    group: String,
    amount: Option<String>,
    quantity: Option<String>,
    unit: Option<String>,
    date: Option<String>,
    currency: Option<String>,
}

#[derive(Default, PartialEq, Eq, Debug)]
struct Total {
    count: u32,
    positive: i128,
    refund: i128,
}

impl Total {
    fn net(&self) -> i128 {
        self.positive - self.refund
    }
    fn add(&mut self, amount: i128) {
        self.count += 1;
        self.positive += amount.max(0);
        self.refund += (-amount).max(0);
    }
    fn figures(&self, label: String, prior: Option<&Total>) -> Figures {
        let delta = prior.map(|p| self.net() - p.net());
        Figures {
            label,
            count: self.count,
            positive: money(self.positive),
            refund: money(self.refund),
            net: money(self.net()),
            change: delta.map(money),
            rate: prior
                .filter(|p| p.net() > 0)
                .map(|p| percentage(self.net() - p.net(), p.net())),
        }
    }
}

#[derive(Serialize)]
struct Figures {
    label: String,
    count: u32,
    positive: String,
    refund: String,
    net: String,
    change: Option<String>,
    rate: Option<String>,
}

#[derive(Serialize)]
struct Source {
    name: String,
    digest: String,
    sheet: String,
    hidden_rows: u32,
    hidden_columns: u32,
    mapping: Mapping,
    totals: Figures,
    #[serde(skip)]
    net_micros: i128,
}

#[derive(Serialize)]
struct Report {
    version: u32,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    word_only: bool,
    currency: &'static str,
    totals: Figures,
    months: Vec<Figures>,
    groups: Vec<Figures>,
    sources: Vec<Source>,
    findings: Vec<String>,
}

fn clean(s: &str, limit: usize) -> bool {
    !s.trim().is_empty()
        && s.len() <= limit
        && !s.chars().any(|c| {
            c.is_control()
                || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'|'\u{fffe}'|'\u{ffff}')
        })
}

// Accept decimal USD, optional USD/$, accounting negatives and correctly
// grouped thousands. Reject rounding, mixed currencies and ambiguous separators.
fn amount(raw: &str) -> Option<i128> {
    let mut s = raw.trim();
    if s.is_empty() || s.len() > 64 {
        return None;
    }
    let parens = s.starts_with('(') && s.ends_with(')');
    if parens {
        s = s[1..s.len() - 1].trim();
    }
    let mut sign = None;
    for pass in 0..2 {
        if s.starts_with(['-', '+']) {
            if sign.is_some() || parens {
                return None;
            }
            sign = Some(s.starts_with('-'));
            s = s[1..].trim_start();
        }
        if pass == 0 {
            s = s
                .strip_prefix("USD")
                .or_else(|| s.strip_prefix("US$"))
                .or_else(|| s.strip_prefix('$'))
                .unwrap_or(s)
                .trim_start();
        }
    }
    // Spreadsheet writers may encode a microdollar as 1E-06. Shift decimal
    // digits directly and reject any lost significance instead of rounding.
    let (s, exponent) = match s.split_once(['e', 'E']) {
        Some((value, power)) => {
            let exp = power.parse::<i32>().ok()?;
            if !(-64..=64).contains(&exp) {
                return None;
            }
            (value, exp)
        }
        None => (s, 0),
    };
    let (whole, fraction) = match s.split_once('.') {
        Some((w, f)) if !f.is_empty() => (w, f.trim_end_matches('0')),
        Some(_) => return None,
        None => (s, ""),
    };
    if whole.contains(',')
        && !whole.split(',').enumerate().all(|(i, v)| {
            if i == 0 {
                (1..=3).contains(&v.len())
            } else {
                v.len() == 3
            }
        })
    {
        return None;
    }
    let digits = whole.replace(',', "");
    if digits.is_empty()
        || !digits.bytes().all(|b| b.is_ascii_digit())
        || !fraction.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let joined = digits + fraction;
    let significant = joined.trim_start_matches('0');
    if significant.is_empty() {
        return Some(0);
    }
    let shift = 6 + exponent - fraction.len() as i32;
    let n = if shift < 0 {
        let pos = significant.len().checked_sub((-shift) as usize)?;
        if !significant[pos..].bytes().all(|b| b == b'0') {
            return None;
        }
        significant[..pos].parse::<i128>().ok()?
    } else {
        if significant.len() + shift as usize > 24 {
            return None;
        }
        significant.parse::<i128>().ok()? * 10i128.pow(shift as u32)
    };
    if n >= MAX_MICROS {
        return None;
    }
    Some(if parens || sign == Some(true) { -n } else { n })
}

fn money(value: i128) -> String {
    let mut s = format!(
        "{}{}.{:06}",
        if value < 0 { "-" } else { "" },
        value.abs() / SCALE,
        value.abs() % SCALE
    );
    while s.ends_with('0') && s.len() - s.find('.').unwrap_or(0) > 3 {
        s.pop();
    }
    s
}
fn percentage(value: i128, base: i128) -> String {
    // At most 16k rows of <10^24 microdollars. The scaled ratio fits in i128.
    let units = (value.abs() * 10_000 + base / 2) / base;
    format!(
        "{}{}.{:02}%",
        if value < 0 && units != 0 { "-" } else { "" },
        units / 100,
        units % 100
    )
}

fn days(y: u32, m: u32) -> u32 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if y.is_multiple_of(400) || y.is_multiple_of(4) && !y.is_multiple_of(100) => 29,
        2 => 28,
        _ => 0,
    }
}

fn month(raw: &str, calendar: &str) -> Option<u32> {
    let s = raw.trim();
    if s.len() > 48 {
        return None;
    }
    let digits = |s: &str| {
        (!s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
            .then(|| s.parse::<u32>().ok())
            .flatten()
    };
    // A true Excel serial, not a numeric date string from a CSV. Skip the
    // fictitious 1900-02-29. Sub-day fractions do not shift the calendar day.
    let (day, frac) = s.split_once('.').unwrap_or((s, "0"));
    if calendar != "csv"
        && day.len() <= 7
        && digits(day).is_some()
        && !frac.is_empty()
        && frac.bytes().all(|b| b.is_ascii_digit())
    {
        let mut offset = digits(day)?;
        let mut year = if calendar == "1904" { 1904 } else { 1900 };
        if year == 1900 {
            if offset == 60 || offset == 0 {
                return None;
            }
            offset -= if offset > 60 { 2 } else { 1 };
        }
        if offset > 2_960_000 {
            return None;
        }
        year += 400 * (offset / 146097);
        offset %= 146097;
        while year <= 9999 {
            let n = 337 + days(year, 2);
            if offset < n {
                break;
            }
            offset -= n;
            year += 1;
        }
        if year > 9999 {
            return None;
        }
        for m in 1..=12 {
            if offset < days(year, m) {
                return Some(year * 12 + m - 1);
            }
            offset -= days(year, m);
        }
        return None;
    }
    let trimmed = s
        .strip_suffix('日')
        .unwrap_or(s)
        .replace(['年', '月', '/'], "-");
    let parts = trimmed
        .strip_suffix('-')
        .filter(|_| s.ends_with('月'))
        .unwrap_or(&trimmed);
    let (y, m, d) = if parts.len() == 8 && digits(parts).is_some() {
        (
            digits(&parts[..4])?,
            digits(&parts[4..6])?,
            digits(&parts[6..])?,
        )
    } else {
        let fields = parts.split('-').collect::<Vec<_>>();
        if !(2..=3).contains(&fields.len())
            || fields[0].len() != 4
            || fields[1].len() > 2
            || fields.get(2).is_some_and(|d| d.len() > 2)
        {
            return None;
        }
        (
            digits(fields[0])?,
            digits(fields[1])?,
            if fields.len() == 3 {
                digits(fields[2])?
            } else {
                1
            },
        )
    };
    ((1900..=9999).contains(&y) && (1..=days(y, m)).contains(&d)).then(|| y * 12 + m - 1)
}
fn period(month: u32) -> String {
    format!("{}-{:02}", month / 12, month % 12 + 1)
}

fn value(r: &Line, cols: &Mapping) -> Option<i128> {
    if cols.amount.is_some() {
        if r.quantity.is_some() || r.unit.is_some() {
            return None;
        }
        return amount(r.amount.as_deref()?);
    }
    if r.amount.is_some() {
        return None;
    }
    let units = r.quantity.as_deref()?.trim();
    let units = if let Some((integer, zeros)) = units.split_once('.') {
        if zeros.is_empty() || !zeros.bytes().all(|b| b == b'0') {
            return None;
        }
        integer
    } else {
        units
    };
    let digits = units.strip_prefix('-').unwrap_or(units);
    if digits.len() > 12 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let unit = amount(r.unit.as_deref()?)?;
    if unit < 0 {
        return None;
    }
    let total = unit.checked_mul(units.parse::<i128>().ok()?)?;
    (total.abs() < MAX_MICROS).then_some(total)
}

fn verified<'a>(rows: impl Iterator<Item = &'a Total>, total: &Total) -> bool {
    rows.fold(Total::default(), |mut sum, v| {
        sum.count += v.count;
        sum.positive += v.positive;
        sum.refund += v.refund;
        sum
    }) == *total
}

// A contribution is a difference between the visible rows of adjacent
// periods. It explains the arithmetic, not a causal market claim.
#[derive(Default)]
struct Contribution {
    net: i128,
    first_rows: BTreeMap<usize, u32>,
}

fn explain_change(
    months: &BTreeMap<u32, BTreeMap<String, Contribution>>,
    m: u32,
    expected: i128,
) -> Outcome<Vec<String>> {
    let (Some(now), Some(prior)) = (months.get(&m), months.get(&(m - 1))) else {
        return Ok(vec![]);
    };
    let mut changes = BTreeMap::new();
    for label in now.keys().chain(prior.keys()) {
        let net = |b: &BTreeMap<String, Contribution>| b.get(label).map_or(0, |p| p.net);
        changes.insert(label.as_str(), net(now) - net(prior));
    }
    if changes.values().sum::<i128>() != expected {
        return Err(Problem("mismatch", None, None));
    }
    let mut findings = Vec::new();
    let locate = |key: &str, values: &BTreeMap<String, Contribution>| {
        values.get(key).map_or_else(
            || "无记录".to_owned(),
            |v| {
                v.first_rows
                    .iter()
                    .map(|(source, row)| format!("表{source}第{row}行"))
                    .collect::<Vec<_>>()
                    .join("、")
            },
        )
    };
    for (label, value, kind) in [
        changes
            .iter()
            .min_by_key(|pair| *pair.1)
            .filter(|(_, n)| **n < 0)
            .map(|(g, n)| (*g, *n, "下降")),
        changes
            .iter()
            .max_by_key(|pair| *pair.1)
            .filter(|(_, n)| **n > 0)
            .map(|(g, n)| (*g, *n, "增长")),
    ]
    .into_iter()
    .flatten()
    {
        findings.push(format!(
            "{}比{}，净额{kind}最多的是「{label}」，{kind} {} 美元。来源示例：上月{}；本月{}。",
            period(m),
            period(m - 1),
            money(value.abs()),
            locate(label, prior),
            locate(label, now)
        ));
    }
    Ok(findings)
}

fn calculate(tables: Vec<Table>) -> Outcome<Report> {
    if tables.is_empty()
        || tables.len() > 8
        || tables.iter().map(|t| t.rows.len()).sum::<usize>() > 16_000
    {
        return Err(Problem("limit", None, None));
    }
    let dated = tables[0].mapping.date.is_some();
    let mut processed = HashSet::new();
    let mut dates = BTreeMap::<u32, Total>::new();
    let mut contributions = BTreeMap::<u32, BTreeMap<String, Contribution>>::new();
    let mut buckets = BTreeMap::<String, Total>::new();
    let mut all = Total::default();
    let mut subtotals = Vec::new();
    let mut sources = Vec::new();
    for (index, t) in tables.into_iter().enumerate() {
        let bad = |code| Problem(code, Some(index), None);
        if !clean(&t.name, 512)
            || t.name.contains(['/', '\\'])
            || !orange_protocol::valid_digest(&t.digest)
            || !matches!(t.calendar.as_str(), "csv" | "1900" | "1904")
            || !(1..=2000).contains(&t.rows.len())
            || !clean(&t.sheet, 128)
        {
            return Err(bad("table"));
        }
        if !processed.insert((t.digest.clone(), t.sheet.clone())) {
            return Err(bad("duplicate"));
        }
        let cols = &t.mapping;
        let mut seen = HashSet::new();
        if !clean(&cols.group, 512)
            || (cols.amount.is_some() && (cols.quantity.is_some() || cols.unit.is_some()))
            || (cols.amount.is_none() && (cols.quantity.is_none() || cols.unit.is_none()))
            || ![
                Some(&cols.group),
                cols.amount.as_ref(),
                cols.quantity.as_ref(),
                cols.unit.as_ref(),
                cols.date.as_ref(),
                cols.currency.as_ref(),
            ]
            .into_iter()
            .flatten()
            .all(|s| clean(s, 512) && seen.insert(s))
        {
            return Err(bad("mapping"));
        }
        if cols.date.is_some() != dated {
            return Err(bad("date_scope"));
        }
        let mut previous = 0;
        let mut subtotal = Total::default();
        for r in &t.rows {
            let issue = |code| Problem(code, Some(index), Some(r.row));
            if r.row <= previous || r.row > 1_048_576 {
                return Err(issue("row"));
            }
            previous = r.row;
            if r.currency.is_some() != cols.currency.is_some()
                || r.currency.as_ref().is_some_and(|v| {
                    !matches!(
                        v.trim().to_ascii_uppercase().as_str(),
                        "USD" | "美元" | "US$" | "$"
                    )
                })
            {
                return Err(issue("currency"));
            }
            let group = r.group.trim();
            if !clean(group, 240) {
                return Err(issue("group"));
            }
            let delta = value(r, cols).ok_or_else(|| issue("amount"))?;
            if r.date.is_some() != dated {
                return Err(issue("date"));
            }
            if let Some(date) = &r.date {
                let m = month(date, &t.calendar).ok_or_else(|| issue("date"))?;
                dates.entry(m).or_default().add(delta);
                let part = contributions
                    .entry(m)
                    .or_default()
                    .entry(group.into())
                    .or_default();
                part.net += delta;
                part.first_rows.entry(index + 1).or_insert(r.row);
            }
            all.add(delta);
            subtotal.add(delta);
            buckets.entry(group.to_owned()).or_default().add(delta);
        }
        sources.push(Source {
            name: t.name,
            digest: t.digest,
            sheet: t.sheet,
            hidden_rows: t.hidden_rows,
            hidden_columns: t.hidden_columns,
            mapping: t.mapping,
            net_micros: subtotal.net(),
            totals: subtotal.figures((index + 1).to_string(), None),
        });
        subtotals.push(subtotal);
    }
    if !verified(subtotals.iter(), &all)
        || !verified(buckets.values(), &all)
        || dated && !verified(dates.values(), &all)
    {
        return Err(Problem("mismatch", None, None));
    }
    if buckets.len() > 2000 || dates.len() > 2000 {
        return Err(Problem("group_limit", None, None));
    }
    let mut groups: Vec<_> = buckets.into_iter().collect();
    groups.sort_by(|a, b| b.1.net().cmp(&a.1.net()).then(a.0.cmp(&b.0)));
    let mut findings = Vec::new();
    if let Some((label, best)) = groups.first() {
        findings.push(format!(
            "按净额排序，{} 个分组中「{}」最高，净额为 {} 美元。",
            groups.len(),
            label,
            money(best.net())
        ));
    }
    let months: Vec<_> = dates
        .iter()
        .map(|(m, v)| v.figures(period(*m), dates.get(&(m - 1))))
        .collect();
    if let Some((current, latest)) = dates.last_key_value() {
        if let Some(last) = dates.get(&(current - 1)) {
            let diff = latest.net() - last.net();
            let details = explain_change(&contributions, *current, diff)?;
            let change = if diff > 0 {
                "增加"
            } else if diff < 0 {
                "减少"
            } else {
                "持平"
            };
            let detail = if diff == 0 {
                String::new()
            } else {
                format!(" {} 美元", money(diff.abs()))
            };
            findings.push(format!(
                "{} 净额较 {} {change}{detail}。{}",
                period(*current),
                period(current - 1),
                if last.net() > 0 {
                    format!("环比 {}。", percentage(diff, last.net()))
                } else {
                    "上月净额不为正，不计算百分比。".into()
                }
            ));
            findings.extend(details);
        } else {
            findings.push("缺少最近月份的上月数据，不计算最新环比。".into());
        }
        if let Some((m, peak)) = dates.iter().max_by_key(|(_, v)| v.net()) {
            findings.push(format!(
                "已提供的月份中，{} 的净额最高，为 {} 美元。",
                period(*m),
                money(peak.net())
            ));
        }
    } else {
        findings.push("未指定日期列，仅按分组合计。".into());
    }
    let report = Report {
        version: 1,
        word_only: false,
        currency: "USD",
        totals: all.figures("总计".into(), None),
        months,
        groups: groups
            .into_iter()
            .map(|(k, v)| v.figures(k, None))
            .collect(),
        sources,
        findings,
    };
    Ok(report)
}

fn problem(Problem(code, source, row): Problem, reused_sources: u32) -> StudioSalesAnalysis {
    StudioSalesAnalysis {
        report: None,
        issue: Some(code.into()),
        source: source.map(|i| i as u32),
        row,
        reused_sources,
    }
}

// The ordinal is display-only. Moving a verified sheet cannot change
// its subtotal or make a different sheet eligible for its receipt.
fn proof(source: &Source) -> Result<String> {
    let f = &source.totals;
    let values = (
        &source.digest,
        &source.sheet,
        &source.mapping,
        f.count,
        &f.positive,
        &f.refund,
        &f.net,
    );
    Ok(work::digest(serde_json::to_vec(&values).map_err(storage)?))
}

pub(crate) async fn analyze(
    handle: String,
    scope: StudioToolScope,
    json: String,
    reserve: Option<SalesOutput>,
    assistant_attempt: Option<String>,
) -> Result<StudioSalesAnalysis> {
    if json.len() > 8 * 1024 * 1024 {
        return Err(failure("SALES_LIMIT"));
    }
    let initial = scope.clone();
    let query_attempt = assistant_attempt.clone();
    let (auth, parent) = local(handle.clone(), move |h, c| {
        let auth = tools::ToolAuthority::capture(h, c, Some(initial.clone()))?;
        let parent = if let Some(token) = query_attempt {
            revisions::parent(c, &initial, &token)?
        } else {
            None
        };
        Ok((auth, parent))
    })
    .await?;
    let (tables, inputs, notes, word_only) = tokio::task::spawn_blocking(move || {
        let (tables, notes, word_only) = market::parse(&json)?;
        if !(1..=8).contains(&tables.len())
            || tables.iter().map(|t| t.rows.len()).sum::<usize>() > 16_000
        {
            return Err(failure("SALES_LIMIT"));
        }
        let inputs = tables
            .iter()
            .map(|t| serde_json::to_vec(t).map(work::digest).map_err(storage))
            .collect::<Result<Vec<_>>>()?;
        Ok((tables, inputs, notes, word_only))
    })
    .await
    .map_err(storage)??;
    let mut keys = HashSet::new();
    if let Some(i) = tables
        .iter()
        .position(|t| !keys.insert((&t.digest, &t.sheet)))
    {
        return Ok(problem(Problem("duplicate", Some(i), None), 0));
    }
    let note_keys = notes
        .iter()
        .map(|n| serde_json::to_vec(n).map(work::digest).map_err(storage))
        .collect::<Result<Vec<_>>>()?;
    let aggregate =
        work::digest(serde_json::to_vec(&(&inputs, &note_keys, word_only)).map_err(storage)?);
    let batch = std::sync::Arc::new(work::Batch::new(work::Tool::Table, inputs.clone())?);
    let mut reused = None;
    let mut attempts = 0;

    // Replan from verified observations after each successful projection.
    // Only local, pure work can run here. Neither a picker nor a write is
    // reachable from the planner, including after process recovery.
    let proofs = loop {
        let batch = batch.clone();
        let grant = auth.clone();
        let origin = scope.clone();
        let (decision, claim) = local(handle.clone(), move |h, c| {
            grant.check(h, c)?;
            let next = batch.decide(c, &origin, &[])?;
            let token = match next.step.action.as_str() {
                "review" => None,
                "check" if attempts < batch.len() => Some(batch.claim(c, &origin, &next.step)?),
                _ => return Err(changed()),
            };
            Ok((next, token))
        })
        .await?;
        let reused =
            *reused.get_or_insert_with(|| decision.verified.iter().flatten().count() as u32);
        let Some(token) = claim else {
            break decision.verified;
        };
        attempts += 1;
        let i = decision.step.slot as usize;
        let t = tables[i].clone();
        let outcome = tokio::task::spawn_blocking(move || calculate(vec![t]))
            .await
            .map_err(storage)?;
        let output = outcome
            .as_ref()
            .ok()
            .map(|r| proof(&r.sources[0]))
            .transpose()?;
        let input = inputs[i].clone();
        let grant = auth.clone();
        let origin = scope.clone();
        local(handle.clone(), move |h, c| {
            grant.check(h, c)?;
            work::settle(
                c,
                &origin,
                work::Tool::Table,
                &input,
                &token,
                output.as_deref(),
            )
        })
        .await?;
        if let Err(Problem(code, _, row)) = outcome {
            return Ok(problem(Problem(code, Some(i), row), reused));
        }
    };

    // Recalculate the combined report from the supplied rows on every
    // review and save. Never materialize an amount from cached metadata.
    let input = aggregate.clone();
    let grant = auth.clone();
    let origin = scope.clone();
    let ticket = local(handle.clone(), move |h, c| {
        grant.check(h, c)?;
        let merge = work::Batch::new(work::Tool::Aggregate, vec![input])?;
        let next = merge.decide(c, &origin, &[])?;
        merge.claim(c, &origin, &next.step)
    })
    .await?;
    let reused_sources = reused.unwrap_or_default();
    let (result, baseline) = tokio::task::spawn_blocking(move || {
        let mut report = match calculate(tables) {
            Ok(r) => r,
            Err(issue) => return Ok((problem(issue, reused_sources), vec![])),
        };
        if report.sources.len() != proofs.len() {
            return Err(failure("SALES_MISMATCH"));
        }
        for (source, expected) in report.sources.iter().zip(proofs) {
            if Some(proof(source)?) != expected {
                return Err(failure("SALES_MISMATCH"));
            }
        }
        let mut baseline = report
            .sources
            .iter()
            .zip(inputs)
            .map(|(s, input)| revisions::basis(s, &input, s.net_micros))
            .collect::<Result<Vec<_>>>()?;
        report.word_only = word_only;
        baseline[0].notes = note_keys;
        if let Some((id, old)) = parent {
            report
                .findings
                .insert(0, revisions::explain(&id, &old, &baseline)?);
        }
        market::append(&notes, &mut report)?;
        let data = serde_json::to_string(&report).map_err(storage)?;
        if data.len() > 2 * 1024 * 1024 {
            return Err(failure("SALES_LIMIT"));
        }
        Ok((
            StudioSalesAnalysis {
                report: Some(data),
                issue: None,
                source: None,
                row: None,
                reused_sources,
            },
            baseline,
        ))
    })
    .await
    .map_err(storage)??;
    local(handle, move |h, c| {
        auth.check(h, c)?;
        let output = result.report.as_ref().map(work::digest);
        work::settle(
            c,
            &scope,
            work::Tool::Aggregate,
            &aggregate,
            &ticket,
            output.as_deref(),
        )?;
        if let (Some(pair), Some(summary)) = (reserve, result.report.as_deref()) {
            receipts::reserve(c, &scope, summary, &pair)?;
            if let Some(attempt) = assistant_attempt {
                tasks::bind_sales(c, &scope, &attempt, &pair.report)?;
                revisions::persist(c, &scope, &pair.report, &baseline)?;
            }
        }
        auth.check(h, c)?;
        Ok(result)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    fn data() -> Table {
        serde_json::from_value(serde_json::json!({
            "name":"monthly.csv","sheet":"CSV","calendar":"csv","digest":"b".repeat(64),
            "hidden_rows":0,"hidden_columns":0,
            "mapping":{"group":"product","amount":"amount","currency":"currency","date":"date"},
            "rows":[
                {"row":2,"group":"fruit","amount":"$1,000.10","currency":"USD","date":"2025-12-01"},
                {"row":3,"group":"fruit","amount":"(0.10)","currency":"USD","date":"2025-12-02"},
                {"row":4,"group":"tea","amount":"1234.567891","currency":"USD","date":"2026-01-31"}
            ]
        }))
        .unwrap()
    }
    #[test]
    fn exact_microdollars_and_consecutive_periods() {
        let report = calculate(vec![data()]).unwrap();
        assert_eq!(report.totals.net, "2234.567891");
        assert_eq!(report.totals.refund, "0.10");
        assert_eq!(report.groups[0].label, "tea");
        assert_eq!(report.months[1].change.as_deref(), Some("234.567891"));
        assert_eq!(report.months[1].rate.as_deref(), Some("23.46%"));
        let mut gap = data();
        gap.rows[2].date = Some("2026年2月".into());
        assert!(calculate(vec![gap]).unwrap().months[1].rate.is_none());
        let mut zero = data();
        zero.rows[0].amount = Some("0.10".into());
        let view = calculate(vec![zero]).unwrap();
        assert_eq!(view.months[1].change.as_deref(), Some("1234.567891"));
        assert!(view.months[1].rate.is_none());
    }
    #[test]
    fn group_changes_are_exact_across_sources_and_gaps() {
        let mut first = data();
        let mut second = data();
        second.digest = "a".repeat(64);
        first.rows.truncate(2);
        second.rows.drain(0..2);
        let report = calculate(vec![first.clone(), second.clone()]).unwrap();
        assert!(
            report
                .findings
                .iter()
                .any(|v| v.contains("下降最多的是「fruit」")
                    && v.contains("1000.00")
                    && v.contains("表1第2行"))
        );
        assert!(
            report
                .findings
                .iter()
                .any(|v| v.contains("增长最多的是「tea」")
                    && v.contains("1234.567891")
                    && v.contains("表2第4行"))
        );
        second.rows[0].date = Some("2026-02-20".into());
        let gap = calculate(vec![first, second]).unwrap();
        assert!(!gap.findings.iter().any(|v| v.contains("来源示例")));
    }
    #[test]
    fn mixed_currencies_duplicate_imports_and_malformed_rows_never_produce_totals() {
        assert_eq!(
            calculate(vec![data(), data()]).err().unwrap().0,
            "duplicate"
        );
        let mut table = data();
        table.rows[2].currency = Some("EUR".into());
        assert!(matches!(
            calculate(vec![table]),
            Err(Problem("currency", Some(0), Some(4)))
        ));
        for bad in [
            " ",
            "$+1,23",
            "$-1--",
            "=1+1",
            "0.0000009",
            "CNY 90",
            "(1.23",
            "-1000000000000000000",
        ] {
            assert!(amount(bad).is_none(), "{bad}");
        }
        assert_eq!(amount("USD 0.000001"), Some(1));
        assert_eq!(amount("1E-06"), Some(1));
        assert_eq!(amount("1.23E+3"), Some(1_230_000_000));
        assert_eq!(amount("10E-7"), Some(1));
        assert!(amount("9E-7").is_none());
        assert_eq!(amount("($1,010.75)"), Some(-1010750000));
    }
    #[test]
    fn calendar_boundaries_and_quantity_times_price() {
        assert_eq!(month("60", "1900"), None);
        assert_eq!(month("61", "1900"), month("1900-03-01", "csv"));
        assert_eq!(month("0", "1904"), month("1904-01", "csv"));
        assert_eq!(month("45292.75", "1900"), month("2024-01-01", "csv"));
        assert_eq!(month("2026-02-29", "csv"), None);
        assert!(month("2024/2/29", "csv").is_some());
        let mut table = data();
        table.mapping.amount = None;
        table.mapping.quantity = Some("qty".into());
        table.mapping.unit = Some("price".into());
        for (row, n) in table.rows.iter_mut().zip(["2", "-1", "3"]) {
            row.amount = None;
            row.quantity = Some(n.into());
            row.unit = Some("0.123456".into());
        }
        assert_eq!(calculate(vec![table]).unwrap().totals.net, "0.493824");
    }
}
