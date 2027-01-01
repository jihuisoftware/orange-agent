//! Versioned sales evidence. Keep a digest and a USD subtotal per input,
//! never rows, names, paths or the OS permission used for reading.
use super::*;
#[derive(Serialize, Deserialize, Clone)]
pub(super) struct Basis {
    origin: String,
    projection: String,
    net: i128,
    #[serde(default)]
    pub(super) notes: Vec<String>,
}
pub(super) fn basis(t: &Source, input: &str, net: i128) -> Result<Basis> {
    Ok(Basis {
        origin: work::digest(serde_json::to_vec(&(&t.name, &t.sheet)).map_err(storage)?),
        projection: input.into(),
        net,
        notes: vec![],
    })
}
pub(super) fn parent(
    c: &Connection,
    scope: &StudioToolScope,
    attempt: &str,
) -> Result<Option<(String, Vec<Basis>)>> {
    let sid = scope.session_id.as_deref().ok_or_else(changed)?;
    let parent=c.query_row("SELECT a.proof FROM assistant_stages_v1 a JOIN assistant_runs_v1 t ON a.run=t.id
        WHERE t.session=? AND a.tool='sales' AND a.phase='started' AND a.attempt=? AND t.revision=?",
        params![sid,attempt,attempt],|r|r.get::<_,Option<String>>(0)).optional().map_err(storage)?.ok_or_else(changed)?;
    let Some(id) = parent else {
        return Ok(None);
    };
    let rows = confirmed(c, sid, &id)?;
    Ok(Some((id, rows)))
}
fn confirmed(c: &Connection, sid: &str, id: &str) -> Result<Vec<Basis>> {
    if !orange_protocol::valid_digest(id) {
        return Err(changed());
    }
    let json=c.query_row("SELECT b.sources FROM assistant_sales_basis_v1 b JOIN studio_sales_outputs_v1 o
        ON b.session=o.session AND b.report=o.report WHERE b.session=? AND b.report=? AND o.confirmed=1",
        params![sid,id],|r|r.get::<_,String>(0)).optional().map_err(storage)?.ok_or_else(changed)?;
    let rows: Vec<Basis> = serde_json::from_str(&json).map_err(storage)?;
    if !(1..=8).contains(&rows.len())
        || rows
            .iter()
            .any(|r| r.net.unsigned_abs() > MAX_MICROS as u128 * 16000)
    {
        return Err(changed());
    }
    Ok(rows)
}

/// Queries may inspect a confirmed local receipt, but never recover a file
/// grant, spreadsheet contents or unconfirmed calculation from an old run.
pub(in crate::host::studio) fn accounting(
    c: &Connection,
    scope: &StudioToolScope,
) -> Result<Vec<(String, u32, String)>> {
    let sid = scope.session_id.as_deref().ok_or_else(changed)?;
    let mut stmt=c.prepare("SELECT a.report,t.version,a.proof FROM assistant_runs_v1 t
        JOIN assistant_stages_v1 a ON a.run=t.id JOIN studio_sales_outputs_v1 r ON r.session=t.session AND a.report=r.report
        WHERE t.session=? AND r.project=? AND r.confirmed=1 AND a.tool='sales' AND a.phase='reserved'
        ORDER BY t.version DESC LIMIT 4").map_err(storage)?;
    let mut out = Vec::new();
    let rows = stmt
        .query_map(params![sid, scope.project_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, u32>(1)?,
                r.get::<_, Option<String>>(2)?,
            ))
        })
        .map_err(storage)?;
    for row in rows {
        let (id, version, prior) = row.map_err(storage)?;
        let amounts = confirmed(c, sid, &id)?;
        let mut detail = format!(
            "已核对 {} 张表，净额 {} 美元。",
            amounts.len(),
            money(amounts.iter().map(|b| b.net).sum())
        );
        if let Some(parent) = prior {
            let base = confirmed(c, sid, &parent)?;
            detail.push_str(&explain(&parent[..12], &base, &amounts)?);
        }
        out.push((id, version, detail));
    }
    Ok(out)
}
pub(super) fn persist(
    c: &Connection,
    scope: &StudioToolScope,
    report: &str,
    rows: &[Basis],
) -> Result<()> {
    let data = serde_json::to_string(rows).map_err(storage)?;
    ensure(
        c.execute(
            "INSERT INTO assistant_sales_basis_v1(session,report,sources) VALUES(?,?,?)",
            params![scope.session_id, report, data],
        )
        .map_err(storage)?,
    )
}
pub(super) fn explain(parent: &str, previous: &[Basis], next: &[Basis]) -> Result<String> {
    let mut old = BTreeMap::new();
    let mut seen = HashSet::new();
    for row in previous {
        if old.insert(&row.origin, row).is_some() {
            return Err(failure("SALES_AMBIGUOUS"));
        }
    }
    let mut notes = vec![];
    let mut delta = 0;
    for (i, row) in next.iter().enumerate() {
        if !seen.insert(&row.origin) {
            return Err(failure("SALES_AMBIGUOUS"));
        }
        let prior = old.remove(&row.origin);
        if prior.is_some_and(|p| p.projection == row.projection && p.net == row.net) {
            continue;
        }
        let diff = row.net - prior.map_or(0, |p| p.net);
        delta += diff;
        let how = if prior.is_some() { "更新" } else { "新增" };
        notes.push(format!("{how}表{}（{} 美元）", i + 1, money(diff)));
    }
    if !old.is_empty() {
        return Err(failure("SALES_BASE_MISSING"));
    }
    let old_refs = &previous.first().ok_or_else(changed)?.notes;
    let new_refs = &next.first().ok_or_else(changed)?.notes;
    if old_refs.len() > new_refs.len() {
        return Err(failure("SALES_MARKET_MISSING"));
    }
    if old_refs != new_refs {
        notes.push("市场资料已更新，未计入销售额".into());
    }
    if notes.is_empty() {
        return Err(failure("SALES_UNCHANGED"));
    }
    let base: i128 = previous.iter().map(|p| p.net).sum();
    if base + delta != next.iter().map(|p| p.net).sum::<i128>() {
        return Err(failure("SALES_MISMATCH"));
    }
    Ok(format!(
        "修订自报告 {}。原净额 {} 美元，本次净额变化 {} 美元。{}。",
        parent,
        money(base),
        money(delta),
        notes.join("、")
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn corrections_require_the_original_inputs_and_explain_microdollars() {
        let base = Basis {
            origin: "month".into(),
            projection: "before".into(),
            net: 10_000_000,
            notes: vec![],
        };
        let changed = Basis {
            projection: "after".into(),
            net: 11_000_000,
            ..base.clone()
        };
        let refund = Basis {
            origin: "refund".into(),
            projection: "refund".into(),
            net: -1_000_001,
            notes: vec![],
        };
        let old = std::slice::from_ref(&base);
        assert!(explain("id", old, old).is_err());
        assert!(explain("id", old, std::slice::from_ref(&refund)).is_err());
        assert!(explain("id", old, &[base.clone(), changed.clone()]).is_err());
        let delta = explain("id", old, &[changed, refund]).unwrap();
        assert!(delta.contains("净额变化 -0.000001 美元"));
        assert!(delta.contains("更新表1") && delta.contains("新增表2"));
    }
}
