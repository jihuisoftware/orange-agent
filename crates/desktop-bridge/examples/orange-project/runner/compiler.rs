//! Parse primary, project-local rustc diagnostics only. Dependency resolution,
//! tool failure, test harness errors and empty suites never count as tests.
use super::*;
use serde_json::Value;
use std::ops::Range;

#[derive(Debug, Clone)]
pub(crate) struct Issue {
    pub path: String,
    pub span: Range<usize>,
    pub summary: String,
    pub suggestions: Vec<(Range<usize>, String)>,
}
#[derive(Debug)]
pub(crate) struct Failure(pub Vec<Issue>, pub(super) &'static str);
impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        writeln!(f, "{}", self.1)?;
        for issue in self.0.iter().take(6) {
            writeln!(f, "{}", issue.summary)?;
        }
        Ok(())
    }
}
impl std::error::Error for Failure {}
impl Failure {
    fn outcome(&self) -> Outcome {
        Outcome {
            passed: 0,
            failed: 0,
            cases: vec![],
            diagnostics: summarize(&self.to_string()),
        }
    }
}
pub(super) fn text(s: &str, limit: usize) -> String {
    s.chars()
        .filter(|c| !c.is_control() && !matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
        .take(limit)
        .collect()
}
fn range(span: &Value, body: &str) -> Option<Range<usize>> {
    let start = usize::try_from(span["byte_start"].as_u64()?).ok()?;
    let end = usize::try_from(span["byte_end"].as_u64()?).ok()?;
    body.get(start..end)?;
    Some(start..end)
}
fn parse(v: &Value, files: &Files) -> Option<Issue> {
    let m = &v["message"];
    if v["reason"] != "compiler-message" || m["level"] != "error" {
        return None;
    }
    let s = m["spans"]
        .as_array()?
        .iter()
        .find(|s| s["is_primary"] == true)?;
    let path = s["file_name"].as_str()?;
    if !supported(path, "rust") {
        return None;
    }
    let file = files.get(path)?;
    let span = range(s, file)?;
    let code = m["code"]["code"].as_str().unwrap_or("rustc");
    let mut summary = format!(
        "{}:{}:{} {} {}",
        path,
        s["line_start"].as_u64()?,
        s["column_start"].as_u64()?,
        text(code, 12),
        text(m["message"].as_str()?, 160)
    );
    if let Some(label) = s["label"].as_str() {
        summary.push_str(&format!(" ({})", text(label, 120)));
    }
    let mut suggestions = vec![];
    for child in m["children"]
        .as_array()?
        .iter()
        .filter(|v| v["level"] == "help")
        .take(3)
    {
        if let Some(msg) = child["message"].as_str() {
            summary.push_str(&format!(" | {}", text(msg, 96)));
        }
        // Paired or placeholder edits cannot safely be split into single edits.
        if let Some([edit]) = child["spans"].as_array().map(Vec::as_slice)
            && edit["file_name"] == path
            && edit["suggestion_applicability"] == "MachineApplicable"
            && let Some(replacement) = edit["suggested_replacement"].as_str()
            && replacement.len() <= 200
            && safe_text(replacement)
            && let Some(at) = range(edit, file)
        {
            suggestions.push((at, replacement.into()));
        }
    }
    Some(Issue {
        path: path.into(),
        span,
        summary,
        suggestions,
    })
}
pub(super) fn diagnose(work: &Path, cargo: &Path, files: &Files) -> Result<Option<Failure>> {
    let run = run(
        work,
        cargo,
        &[
            "test",
            "--workspace",
            "--offline",
            "--frozen",
            "--lib",
            "--tests",
            "--no-run",
            "--message-format=json",
        ],
        true,
    )?;
    if read_tree(work, "rust")? != *files {
        return Err("build changed source snapshot".into());
    }
    if run.ok {
        return Ok(None);
    }
    let mut issues = Vec::new();
    for line in run.log.lines() {
        if let Ok(value) = serde_json::from_str::<Value>(line)
            && let Some(issue) = parse(&value, files)
        {
            issues.push(issue);
        }
    }
    issues.sort_by(|a, b| {
        (&a.path, a.span.start, &a.summary).cmp(&(&b.path, b.span.start, &b.summary))
    });
    issues.dedup_by(|a, b| a.path == b.path && a.span == b.span && a.summary == b.summary);
    if issues.len() > 64 {
        return Err("too many compiler errors; narrow the package first".into());
    }
    Ok((!issues.is_empty()).then_some(Failure(issues, "cargo compilation or execution failed")))
}
pub(crate) fn inspect(files: &Files, lang: &str) -> Result<(Outcome, Vec<Issue>)> {
    match verify(files, lang) {
        Ok(out) => Ok((out, vec![])),
        Err(e) => match e.downcast::<Failure>() {
            Ok(f) => Ok((f.outcome(), f.0)),
            Err(other) => Err(other),
        },
    }
}
