//! Resolve structured disagreements without changing a model receipt, issuing
//! another request, or granting permission to use the result outside this plan.
use super::*;
use std::collections::BTreeMap;

const MAX_FIELDS: usize = 32;
const MAX_OPTIONS: usize = 128;

fn ambiguous() -> BridgeError {
    failure("MISSION_MERGE_AMBIGUOUS")
}
fn parse(line: &str) -> Option<(String, &str)> {
    let (field, value) = line.split_once(['=', ':', '：'])?;
    let name = field.trim().to_lowercase();
    if name.is_empty()
        || name.len() > 64
        || !name
            .chars()
            .all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | ' '))
    {
        return None;
    }
    Some((name, value.trim()))
}

// A single GPU may execute independent writers sequentially. The dependency
// graph, not the scheduling order, decides whether they are comparable.
fn disagreements(m: &Mission) -> Vec<MissionField> {
    let mut all: BTreeMap<String, BTreeMap<usize, Vec<MissionOption>>> = BTreeMap::new();
    let mut ancestors = vec![BTreeSet::new(); m.progress.len()];
    for (i, (a, p)) in m.plan.assignments.iter().zip(&m.progress).enumerate() {
        for parent in input_indices(m, i).unwrap_or_default() {
            let (earlier, current) = ancestors.split_at_mut(i);
            current[0].insert(parent);
            current[0].extend(earlier[parent].iter().copied());
        }
        if a.role != "writer" || p.state != "passed" {
            continue;
        }
        for (line, row) in p.output.as_deref().unwrap_or_default().lines().enumerate() {
            let Some((name, value)) = parse(row) else {
                continue;
            };
            if value.is_empty() {
                continue;
            }
            let source = MissionPick {
                field: name.clone(),
                slot: a.slot.clone(),
                line: (line + 1) as u32,
            };
            all.entry(name)
                .or_default()
                .entry(i)
                .or_default()
                .push(MissionOption {
                    source,
                    value: value.to_owned(),
                });
        }
    }
    let mut out = vec![];
    for (name, by_writer) in all {
        let mut participating = BTreeSet::new();
        for (&i, earlier) in &by_writer {
            for (&j, later) in by_writer.range((i + 1)..) {
                // Preserve the previous check for every parallel plan.
                if m.plan.parallel != Some(true) && ancestors[j].contains(&i) {
                    continue;
                }
                if earlier
                    .iter()
                    .chain(later)
                    .any(|v| v.value != earlier[0].value)
                {
                    participating.extend([i, j]);
                }
            }
        }
        if participating.is_empty() {
            continue;
        }
        let options = by_writer
            .into_iter()
            .filter(|(i, _)| participating.contains(i))
            .flat_map(|(_, v)| v)
            .collect();
        out.push(MissionField {
            name,
            options,
            current: None,
        });
    }
    out
}
pub(super) fn summaries(m: &Mission) -> Vec<String> {
    let groups = disagreements(m);
    let mut labels: Vec<_> = groups
        .iter()
        .take(MAX_FIELDS)
        .map(|g| {
            let mut slots: Vec<&str> = g.options.iter().map(|v| v.source.slot.as_str()).collect();
            slots.dedup();
            format!("{} · {}", g.name, slots.join(" / "))
        })
        .collect();
    if groups.len() > MAX_FIELDS {
        labels.push(format!(
            "另有 {} 项分歧，请逐项核对原文",
            groups.len() - MAX_FIELDS
        ));
    }
    labels
}
fn original(m: &Mission) -> Result<&str> {
    m.progress
        .last()
        .and_then(|p| p.output.as_deref())
        .ok_or_else(conflict)
}
fn choices(m: &Mission) -> Result<Vec<MissionField>> {
    let mut groups = disagreements(m);
    if groups.is_empty() {
        return Err(conflict());
    }
    if groups.len() > MAX_FIELDS
        || groups.iter().map(|g| g.options.len()).sum::<usize>() > MAX_OPTIONS
    {
        return Err(ambiguous());
    }
    for line in original(m)?.lines() {
        if let Some((field, value)) = parse(line)
            && let Some(g) = groups.iter_mut().find(|g| g.name == field)
            && g.current.replace(value.to_string()).is_some()
        {
            return Err(ambiguous());
        }
    }
    Ok(groups)
}

fn resolve(m: &Mission, rev: &str, picks: &[MissionPick]) -> Result<MissionResolution> {
    if picks.is_empty() || picks.len() > MAX_FIELDS || Uuid::parse_str(rev).is_err() {
        return Err(conflict());
    }
    let groups = choices(m)?;
    if picks.len() != groups.len() {
        return Err(conflict());
    }
    let mut values = BTreeMap::new();
    for (g, pick) in groups.iter().zip(picks) {
        let option = g
            .options
            .iter()
            .find(|v| v.source == *pick)
            .ok_or_else(conflict)?;
        let value = option.value.as_str();
        if value.chars().any(|c| {
            c.is_control()
                || matches!(c,'\u{2028}'|'\u{2029}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
        }) {
            return Err(ambiguous());
        }
        values.insert(g.name.as_str(), value);
    }
    let original = original(m)?;
    let mut output = String::new();
    for row in original.split_inclusive('\n') {
        let Some((name, old)) = parse(row) else {
            output.push_str(row);
            continue;
        };
        let Some(new) = values.remove(name.as_str()) else {
            output.push_str(row);
            continue;
        };
        // Preserve the editor's spelling, separator, indentation and line endings.
        let body = row.trim_end_matches(['\n', '\r']);
        let start = body.trim_end().len() - old.len();
        output.push_str(&body[..start]);
        output.push_str(new);
        output.push_str(&row[start + old.len()..]);
    }
    for (name, value) in values {
        if !output.ends_with('\n') {
            output.push('\n');
        }
        output.push_str(name);
        output.push_str(" = ");
        output.push_str(value);
    }
    if !text(&output, 16384) || unmet(m, m.progress.len() - 1, &output).is_some() {
        return Err(failure("MISSION_MERGE_RULE"));
    }
    let digest = orange_protocol::request_digest(
        "personal-mission-merge-v1",
        &(&m.id, rev, &m.approval, &m.progress, picks, &output),
    )
    .map_err(storage)?;
    Ok(MissionResolution {
        review_revision: rev.to_string(),
        picks: picks.to_vec(),
        output,
        digest,
    })
}

pub(super) fn verify(m: &Mission) -> Result<()> {
    if let Some(r) = &m.resolution {
        if m.state != "accepted"
            || r.review_revision == m.revision
            || resolve(m, &r.review_revision, &r.picks)? != *r
        {
            return Err(invalid());
        }
    }
    Ok(())
}

fn reviewable(m: &Mission) -> Result<()> {
    if m.state != "review" || m.resolution.is_some() {
        return Err(conflict());
    }
    Ok(())
}
pub(crate) async fn fields(handle: String, id: String, rev: String) -> Result<Vec<MissionField>> {
    origin::scoped(handle, id.clone(), move |_, c| {
        let m = read_at(c, &id, Some(&rev))?;
        reviewable(&m)?;
        choices(&m)
    })
    .await
}
pub(crate) async fn preview(
    handle: String,
    id: String,
    rev: String,
    picks: Vec<MissionPick>,
) -> Result<MissionResolution> {
    origin::scoped(handle, id.clone(), move |_, c| {
        let m = read_at(c, &id, Some(&rev))?;
        reviewable(&m)?;
        resolve(&m, &rev, &picks)
    })
    .await
}
pub(crate) async fn accept(
    handle: String,
    id: String,
    rev: String,
    picks: Vec<MissionPick>,
    approval: String,
) -> Result<Mission> {
    origin::scoped(handle, id.clone(), move |_, c| {
        change(c, &id, &rev, |m| {
            reviewable(m)?;
            let resolution = resolve(m, &rev, &picks)?;
            if resolution.digest != approval {
                return Err(conflict());
            }
            m.resolution = Some(resolution);
            m.state = "accepted".into();
            Ok(())
        })
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::super::tests::{active, plan, step};
    use super::*;

    #[test]
    fn serial_independent_writers_keep_original_receipts_and_checked_merged_text() {
        let mut m = active(plan());
        for result in [
            "ok outline",
            "ok draft\nCost: 12",
            "ok critique",
            "ok other\ncost = 34",
            "ok report\r\nCost: 12",
        ] {
            step(&mut m, result);
        }
        let groups = choices(&m).unwrap();
        assert_eq!(groups.len(), 1);
        let pick = groups[0].options[1].source.clone();
        assert_eq!(pick.slot, "other");
        let mut forged = pick.clone();
        forged.line = 1;
        assert!(resolve(&m, &m.revision, &[forged]).is_err());
        let proposal = resolve(&m, &m.revision, &[pick]).unwrap();
        assert_eq!(proposal.output, "ok report\r\nCost: 34");
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let mut c = db(&root).unwrap();
        insert(&c, &m).unwrap();
        let result = change(&mut c, &m.id, &m.revision, |current| {
            current.state = "accepted".into();
            current.resolution = Some(proposal.clone());
            Ok(())
        })
        .unwrap();
        drop(c);
        let reloaded = read_at(&db(&root).unwrap(), &result.id, Some(&result.revision)).unwrap();
        assert_eq!(original(&reloaded).unwrap(), "ok report\r\nCost: 12");
        assert_eq!(reloaded.resolution.as_ref(), Some(&proposal));
        assert_eq!(reloaded.spent, m.spent);
        let mut stale = reloaded;
        stale.progress[3].output = Some("ok other\ncost = 50".into());
        assert!(validate(&stale).is_err());
    }
}
