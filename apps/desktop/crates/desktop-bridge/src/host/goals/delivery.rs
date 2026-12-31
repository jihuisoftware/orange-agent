//! Deterministic final-output checks. Only an already reviewed local plan
//! can consume a single correction call, and only after a committed result.
use super::*;
use crate::api::goals::{GoalDelivery, GoalRules};
use serde::de::{self, Deserializer, MapAccess, Visitor};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

fn supported(r: &GoalRules, criterion: &str) -> bool {
    let mut seen = HashSet::new();
    let shape = match r.format.as_str() {
        "text" => r.fields.is_empty(),
        "json" | "markdown" => (1..=6).contains(&r.fields.len()),
        _ => false,
    };
    shape
        && r.minimum_chars <= 512
        && r.forbidden.len() <= 96
        && !r.forbidden.chars().any(char::is_control)
        && r.forbidden.trim() == r.forbidden
        && (r.forbidden.is_empty() || !criterion.contains(&r.forbidden))
        && r.fields.iter().all(|f| {
            !f.is_empty()
                && f.len() <= 48
                && f.trim() == f
                && !f.chars().any(char::is_control)
                && seen.insert(f)
                && (r.forbidden.is_empty() || !f.contains(&r.forbidden))
        })
        && (r.format != "text"
            || !r.forbidden.is_empty()
            || r.minimum_chars > 0
            || !criterion.is_empty())
}

// The required top-level fields cannot rely on a parser's last-key-wins policy.
struct Fields;
impl<'de> Visitor<'de> for Fields {
    type Value = HashMap<String, bool>;
    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("one JSON object")
    }
    fn visit_map<M: MapAccess<'de>>(
        self,
        mut map: M,
    ) -> std::result::Result<Self::Value, M::Error> {
        let mut fields = HashMap::new();
        while let Some((key, value)) = map.next_entry::<String, Value>()? {
            let present = match value {
                Value::Null => false,
                Value::String(s) => !s.trim().is_empty(),
                Value::Array(a) => !a.is_empty(),
                Value::Object(o) => !o.is_empty(),
                Value::Bool(_) | Value::Number(_) => true,
            };
            if fields.insert(key, present).is_some() {
                return Err(de::Error::custom("duplicate top-level field"));
            }
        }
        Ok(fields)
    }
}

fn json_fields(text: &str) -> Option<HashMap<String, bool>> {
    let mut input = serde_json::Deserializer::from_str(text);
    let fields = (&mut input).deserialize_map(Fields).ok()?;
    input.end().ok()?;
    Some(fields)
}

// Require independent ATX sections with non-empty prose. Headings and
// placeholder lines inside a code fence are never evidence of completion.
fn sections(text: &str) -> HashSet<&str> {
    let mut seen = HashSet::new();
    let mut title = None;
    let mut fence: Option<(char, usize)> = None;
    for line in text.lines() {
        let content = line.trim_start_matches(' ');
        if line.len() - content.len() >= 4 || content.starts_with('\t') {
            continue;
        }
        if let Some((symbol, width)) = fence {
            let end = content.trim_end();
            if end.len() >= width && end.chars().all(|c| c == symbol) {
                fence = None;
            }
            continue;
        }
        if let Some(symbol @ ('`' | '~')) = content.chars().next() {
            let width = content.chars().take_while(|c| *c == symbol).count();
            if width >= 3 {
                fence = Some((symbol, width));
                continue;
            }
        }
        let depth = content.bytes().take_while(|b| *b == b'#').count();
        if (1..=6).contains(&depth)
            && (content.len() == depth || content[depth..].starts_with([' ', '\t']))
        {
            title = Some(content[depth..].trim());
        } else if content.chars().any(char::is_alphanumeric)
            && let Some(name) = title.take()
        {
            seen.insert(name);
        }
    }
    seen
}

fn issues(criterion: &str, r: &GoalRules, text: &str) -> Vec<String> {
    let mut out = Vec::new();
    if !text.contains(criterion) {
        out.push("keyword".into());
    }
    if !r.forbidden.is_empty() && text.contains(&r.forbidden) {
        out.push("forbidden".into());
    }
    if text.chars().filter(|c| !c.is_whitespace()).count() < r.minimum_chars as usize {
        out.push("minimum".into());
    }
    match r.format.as_str() {
        "json" => match json_fields(text) {
            None => out.push("json".into()),
            Some(fields) => {
                for (i, field) in r.fields.iter().enumerate() {
                    if fields.get(field) != Some(&true) {
                        out.push(format!("field:{}", i + 1));
                    }
                }
            }
        },
        "markdown" => {
            let found = sections(text);
            for (i, name) in r.fields.iter().enumerate() {
                if !found.contains(name.as_str()) {
                    out.push(format!("section:{}", i + 1));
                }
            }
        }
        _ => {}
    }
    out
}

pub(super) fn valid(g: &Goal) -> bool {
    let Some(d) = &g.delivery else { return true };
    if !supported(&d.rules, &g.criterion) || (g.execution.is_some() && d.rules.repair_once) {
        return false;
    }
    if let Some(first) = &d.original {
        if !d.rules.repair_once
            || !valid_text(first, super::output_bytes(g))
            || g.steps.is_empty()
            || g.outputs.len() + 1 < g.steps.len()
            || d.original_issues.is_empty()
            || d.original_issues != issues(&g.criterion, &d.rules, first)
        {
            return false;
        }
    } else if !d.original_issues.is_empty() {
        return false;
    }
    if !g.steps.is_empty() && g.outputs.len() == g.steps.len() {
        let Some(last) = g.outputs.last() else {
            return false;
        };
        d.issues == issues(&g.criterion, &d.rules, last)
            && (!g.accepted || d.issues.is_empty())
            && (!d.rules.repair_once || d.issues.is_empty() || d.original.is_some())
    } else {
        d.issues.is_empty()
    }
}

pub(crate) async fn configure(
    handle: String,
    id: String,
    revision: String,
    rules: Option<GoalRules>,
) -> Result<Goal> {
    origin::scoped(handle, id, move |c, id| {
        change(c, id, &revision, |goal| {
            if !goal.steps.is_empty()
                || goal.execution.is_some()
                || goal.pending.is_some()
                || goal.accepted
            {
                return Err(conflict());
            }
            if rules
                .as_ref()
                .is_some_and(|r| !supported(r, &goal.criterion))
            {
                return Err(failure("GOAL_RULES_INVALID"));
            }
            goal.delivery = rules.map(|rules| GoalDelivery {
                rules,
                original: None,
                original_issues: vec![],
                issues: vec![],
            });
            Ok(())
        })
    })
    .await
}

pub(super) fn instruction(g: &Goal) -> Result<String> {
    let Some(d) = &g.delivery else {
        return Ok(String::new());
    };
    let r = &d.rules;
    let mut s = match r.format.as_str() {
        "json" => {
            "Return only a JSON object. Nonempty top-level keys in order of checks: ".to_string()
        }
        "markdown" => {
            "Use these exact Markdown headings (## title) with prose in each: ".to_string()
        }
        "text" => String::new(),
        _ => return Err(invalid()),
    };
    if !r.fields.is_empty() {
        s.push_str(&serde_json::to_string(&r.fields).map_err(storage)?);
    }
    if !r.forbidden.is_empty() {
        s.push_str(&format!(
            " Avoid the literal {}.",
            serde_json::to_string(&r.forbidden).map_err(storage)?
        ));
    }
    if r.minimum_chars > 0 {
        s.push_str(&format!(
            " Minimum {} non-space characters.",
            r.minimum_chars
        ));
    }
    if d.original.is_some() {
        s.push_str(&format!(" Repair the previous candidate. Failed checks: {}. Return the complete corrected result.",d.original_issues.join(", ")));
    }
    Ok(format!("\n{s}"))
}

pub(super) fn finish(g: &mut Goal, text: String) {
    if g.steps.len() == g.outputs.len() + 1
        && let Some(d) = &mut g.delivery
    {
        let failures = issues(&g.criterion, &d.rules, &text);
        if !failures.is_empty() && d.rules.repair_once && d.original.is_none() {
            // The original and its evidence commit before the next reservation.
            // A restart cannot issue a correction without an explicit resume.
            d.original = Some(text);
            d.original_issues = failures;
            return;
        }
        d.issues = failures;
    }
    g.outputs.push(text);
}

pub(in crate::host) fn device_report(g: &Goal, text: &str) -> Option<String> {
    let d = g.delivery.as_ref()?;
    let failed = issues(&g.criterion, &d.rules, text);
    Some(if failed.is_empty() {
        "passed".into()
    } else {
        failed.join(",")
    })
}

pub(super) fn status(g: &Goal) -> Option<String> {
    if g.guide
        .as_ref()
        .and_then(|v| v.attempts.last())
        .is_some_and(|a| !matches!(a.state.as_str(), "completed" | "pending"))
    {
        return Some("failed".into());
    }
    let d = g.delivery.as_ref()?;
    if let Some(run) = &g.execution {
        return run.validation.as_ref().map(|v| {
            if v == "passed" {
                "passed".into()
            } else {
                "failed".into()
            }
        });
    }
    if !d.issues.is_empty() {
        return Some("failed".into());
    }
    if g.steps.is_empty() {
        return None;
    }
    if g.outputs.len() == g.steps.len() {
        return Some("passed".into());
    }
    d.original.as_ref().map(|_| "correcting".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn rules() -> GoalRules {
        GoalRules {
            format: "json".into(),
            fields: vec!["total".into(), "currency".into()],
            forbidden: "TBD".into(),
            minimum_chars: 10,
            repair_once: true,
        }
    }
    fn reviewed() -> Goal {
        let root = tempfile::tempdir().unwrap();
        let mut c = db(&root.path().canonicalize().unwrap()).unwrap();
        let mut g = insert(&mut c, "write a summary".into(), "USD".into()).unwrap();
        g.steps = vec!["prepare".into(), "return the totals".into()];
        g.delivery = Some(GoalDelivery {
            rules: rules(),
            issues: vec![],
            original: None,
            original_issues: vec![],
        });
        g
    }
    #[test]
    fn structural_checks_do_not_trust_keywords_or_examples() {
        let mut spec = rules();
        for text in [
            r#"{"total":3,"currency":"USD","total":8}"#,
            r#"{"currency":"USD"} suffix"#,
            r#"["total","USD"]"#,
        ] {
            assert!(issues("USD", &spec, text).contains(&"json".into()));
        }
        assert_eq!(
            issues("USD", &spec, r#"{"total":null,"currency":"USD"}"#),
            ["field:1"]
        );
        assert!(issues("USD", &spec, r#"{"total":0,"currency":"USD"}"#).is_empty());
        assert_eq!(
            issues("USD", &spec, r#"{"total":"TBD","currency":"USD"}"#),
            ["forbidden"]
        );
        assert!(!supported(&spec, "TBD"));
        spec.format = "markdown".into();
        assert_eq!(
            issues("", &spec, "# total\n## currency\nUSD"),
            ["section:1"]
        );
        assert_eq!(
            issues("", &spec, "~~~\n# total\n1\n~~~\n## currency\nUSD"),
            ["section:1"]
        );
        assert!(issues("", &spec, "# total\n1\n## currency\nUSD").is_empty());
        spec.fields.push("total".into());
        assert!(!supported(&spec, ""));
    }
    #[test]
    fn one_correction_survives_reopen_and_cannot_replace_a_pending_request() {
        let mut g = reviewed();
        let model = format!("local-{}", "a".repeat(64));
        let first = key();
        begin(&mut g, &first, model.clone(), false).unwrap();
        let long = "原始数据".repeat(1000);
        super::super::finish(&mut g, &first, long.clone()).unwrap();
        let last = key();
        begin(&mut g, &last, model.clone(), false).unwrap();
        let request = prompt(&g).unwrap();
        assert!(
            request.contains("context shortened")
                && request.contains("currency")
                && request.len() <= 3000
        );
        super::super::finish(&mut g, &last, "USD - no fields".into()).unwrap();
        assert_eq!(status(&g).as_deref(), Some("correcting"));
        assert_eq!(g.outputs, [long.clone()]);
        assert!(prompt(&g).unwrap().contains("Failed checks: json"));
        let restored = serde_json::to_string(&g).unwrap();
        let mut next = decode(&g.id, &g.revision, &restored).unwrap();
        let correction = key();
        begin(&mut next, &correction, model.clone(), false).unwrap();
        assert!(begin(&mut next, &key(), model.clone(), false).is_err());
        let mut failed = next.clone();
        super::super::finish(&mut failed, &correction, "USD plain".into()).unwrap();
        assert_eq!(status(&failed).as_deref(), Some("failed"));
        assert!(begin(&mut failed, &key(), model.clone(), false).is_err());
        failed.accepted = true;
        assert!(validate(&failed).is_err());
        failed.delivery.as_mut().unwrap().issues.clear();
        assert!(validate(&failed).is_err());
        super::super::finish(
            &mut next,
            &correction,
            r#"{"total":1,"currency":"USD"}"#.into(),
        )
        .unwrap();
        assert_eq!(status(&next).as_deref(), Some("passed"));
        next.accepted = true;
        validate(&next).unwrap();
        assert_eq!(next.outputs.first(), Some(&long));
        assert_eq!(
            next.delivery.unwrap().original.as_deref(),
            Some("USD - no fields")
        );
    }
    #[test]
    fn device_checks_never_allow_implicit_correction() {
        let mut g = reviewed();
        g.steps.clear();
        g.proposal = "write totals".into();
        let root = tempfile::tempdir().unwrap();
        let mut c = db(&root.path().canonicalize().unwrap()).unwrap();
        let saved = insert(&mut c, g.objective, g.criterion).unwrap();
        let draft = change(&mut c, &saved.id, &saved.revision, |row| {
            row.proposal = g.proposal;
            row.delivery = g.delivery;
            Ok(())
        })
        .unwrap();
        assert!(device_draft(&c, &draft.id, &draft.revision, 4).is_err());
        let manual = change(&mut c, &saved.id, &draft.revision, |row| {
            row.delivery.as_mut().unwrap().rules.repair_once = false;
            Ok(())
        })
        .unwrap();
        let steps = device_draft(&c, &manual.id, &manual.revision, 4).unwrap();
        assert!(steps[0].text.contains("currency"));
        assert_eq!(
            device_report(&manual, "USD plain").as_deref(),
            Some("minimum,json")
        );
        assert_eq!(
            device_report(&manual, r#"{"total":0,"currency":"USD"}"#).as_deref(),
            Some("passed")
        );
    }
}
