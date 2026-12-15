//! Repair production compiler errors before freezing a real test inventory.
use super::*;
use crate::runner::compiler::{Issue, inspect};

fn suggested(files: &Files, t: &targets::Target, error: &Issue) -> Option<Files> {
    for (at, replacement) in &error.suggestions {
        if at.start <= t.body.start || at.end >= t.body.end {
            continue;
        }
        let mut body = files.get(&t.path)?.get(t.body.clone())?.to_owned();
        body.replace_range(at.start - t.body.start..at.end - t.body.start, replacement);
        if let Some(patch) = t.replace(files, &body, "rust") {
            return Some(patch);
        }
    }
    None
}

pub(super) fn repair(
    initial: &Files,
    baseline: &Outcome,
    mut issues: Vec<Issue>,
    mut trace: Coding,
    start: Instant,
    mut generate: impl FnMut(&str, &targets::Target, &str) -> Result<String>,
) -> Result<Solution> {
    let mut current = initial.clone();
    let mut seen = BTreeSet::from([hashes(initial)]);
    let mut feedback = String::new();
    let mut tries = 0;
    let mut diagnostics = baseline.clone();
    while trace.steps.len() < 12 && tries < 3 && start.elapsed() < Duration::from_secs(240) {
        let list = targets::plan(&current, "rust", &trace.goal, &diagnostics)?;
        let Some((t, issue)) = issues.iter().find_map(|i| {
            list.iter()
                .find(|t| {
                    // E0308 may highlight the declared return type. Accept it only
                    // when rustc also points to a safe edit inside this same body.
                    let in_body = i.span.start >= t.body.start && i.span.end <= t.body.end;
                    let in_signature = i.span.end <= t.body.start
                        && i.span.start >= t.body.end.saturating_sub(t.definition.len())
                        && i.suggestions
                            .iter()
                            .any(|(edit, _)| edit.start > t.body.start && edit.end < t.body.end);
                    t.path == i.path && (in_body || in_signature)
                })
                .map(|t| (t, i))
        }) else {
            break;
        };
        let suggestion = if tries == 0 {
            suggested(&current, t, issue)
        } else {
            None
        };
        let using_compiler = suggestion.is_some();
        let candidate = if using_compiler {
            suggestion
        } else {
            let hint = format!(
                "Fix this compile error first: {}\n{}",
                issue.summary, feedback
            );
            let raw = generate(&trace.goal, t, &hint)?;
            feedback = format!("Previous candidate: {}", clip(&raw, 150));
            t.replace(&current, &raw, "rust")
        };
        let mut step = Trial {
            path: t.path.clone(),
            symbol: t.symbol.clone(),
            method: if using_compiler { "rustc" } else { "model" }.into(),
            state: "rejected".into(),
            passed: None,
        };
        tries += 1;
        if let Some(files) = candidate {
            if !seen.insert(hashes(&files)) {
                step.state = "duplicate".into();
                feedback.push_str("\nUse a different implementation.");
            } else {
                let (out, next) = inspect(&files, "rust")?;
                if next.is_empty() {
                    trace.suite_sha256 = suite(&out)?;
                    step.passed = Some(out.passed);
                    if out.success() {
                        let check = runner::verify(&files, "rust")?;
                        if !check.success() || suite(&check)? != trace.suite_sha256 {
                            return Err("compiler repair did not reproduce".into());
                        }
                        step.state = "verified".into();
                        trace.steps.push(step);
                        return Ok((files, trace, Some(check)));
                    }
                    step.state = "compiled".into();
                    trace.steps.push(step);
                    eprintln!("compilation recovered, {} tests now failing", out.failed);
                    return search_with(&files, "rust", &out, trace, start, generate);
                }
                if next.len() < issues.len() {
                    step.state = "compile_progress".into();
                    current = files;
                    issues = next;
                    diagnostics = out;
                    tries = 0;
                    feedback.clear();
                } else {
                    step.state = "compile_failed".into();
                    feedback.push_str(&format!("\nStill failed: {}", clip(&next[0].summary, 200)));
                }
            }
        }
        eprintln!(
            "compiler trial {} {} {}",
            trace.steps.len() + 1,
            t.key(),
            step.state
        );
        trace.steps.push(step);
    }
    Ok((initial.clone(), trace, None))
}
