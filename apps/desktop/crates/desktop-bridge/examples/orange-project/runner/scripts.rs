//! Fixed terminal profiles for trusted, dependency-free Python and TypeScript
//! projects. Never run a manifest script, install a package or accept argv.
use super::*;
use std::collections::BTreeSet;

const DRIVER: &str = r#"
import json,os,sys,unittest
sys.path.insert(0,os.path.join(os.getcwd(),'src'))
suite=unittest.defaultTestLoader.discover('tests',pattern='test_*.py')
class Results(unittest.TextTestResult):
    rows=[]
    def startTest(self,test):
        self.rows.append(test.id())
        super().startTest(test)
run=unittest.TextTestRunner(resultclass=Results,verbosity=2).run(suite)
if run.skipped or run.expectedFailures or run.unexpectedSuccesses or len(run.rows)!=run.testsRun or run.testsRun<1:
    sys.exit(2)
failed={t.id() for t,_ in run.failures+run.errors}
if not failed.issubset(set(run.rows)) or any(t.startswith("unittest.loader._FailedTest") for t in run.rows):
    sys.exit(2)
print(sys.argv[1],json.dumps([[name,name not in failed] for name in run.rows]))
sys.exit(int(not run.wasSuccessful()))
"#;

pub(super) fn diagnostic(
    path: &str,
    row: usize,
    col: usize,
    code: &str,
    message: &str,
    files: &Files,
) -> Option<compiler::Issue> {
    let text = files.get(path)?;
    let line = text.split_inclusive('\n').nth(row.checked_sub(1)?)?;
    let offset = (line.as_ptr() as usize).checked_sub(text.as_ptr() as usize)?;
    if col == 0 {
        return None;
    }
    let summary = format!(
        "{path}:{row}:{col}: {code} {}",
        compiler::text(message, 160)
    );
    Some(compiler::Issue {
        path: path.into(),
        span: offset..offset + line.len(),
        summary,
        suggestions: vec![],
    })
}

// Compile exactly the selected files before allowing discovery or imports.
// No bytecode caches and no application-controlled syntax diagnostics.
const SYNTAX: &str = r#"
import json,sys
issues=[]
for path in sys.argv[1:]:
    with open(path, "rb") as f:
        try:
            compile(f.read(),path,"exec",dont_inherit=True)
        except SyntaxError as problem:
            issues.append([path,problem.lineno or 1,max(1,problem.offset or 1),problem.msg[:160]])
            if len(issues)==6:
                break
if issues:
    print(json.dumps(issues))
    sys.exit(3)
"#;
fn python(work: &Path, files: &Files) -> Result<Outcome> {
    let python = tool("ORANGE_PYTHON", "python3.12")?;
    let mut args = vec!["-I", "-B", "-S", "-c", SYNTAX];
    args.extend(
        files
            .keys()
            .filter(|p| p.ends_with(".py"))
            .map(String::as_str),
    );
    let syntax = run(work, &python, &args, false)?;
    if syntax.status == Some(3) {
        let errors: Vec<(String, usize, usize, String)> = serde_json::from_str(&syntax.log)?;
        if !(1..=6).contains(&errors.len()) {
            return Err("invalid syntax error count".into());
        }
        let issues = errors
            .iter()
            .map(|(name, line, col, detail)| {
                diagnostic(name, *line, *col, "SyntaxError", detail, files)
                    .ok_or("invalid syntax error")
            })
            .collect::<std::result::Result<Vec<_>, _>>()?;
        return Err(Box::new(compiler::Failure(
            issues,
            "python compilation failed",
        )));
    }
    if !syntax.ok {
        return Err("python compiler unavailable".into());
    }
    let tag = format!("oa-{}", uuid::Uuid::new_v4());
    let r = run(
        work,
        &python,
        &["-I", "-B", "-S", "-c", DRIVER, &tag],
        false,
    )?;
    let marker = format!("{tag} ");
    let mut lines = r.log.lines();
    let data = lines
        .next_back()
        .and_then(|l| l.strip_prefix(&marker))
        .ok_or("incomplete unittest report")?;
    let cases: Vec<(String, bool)> = serde_json::from_str(data)?;
    let report = lines.collect::<Vec<_>>().join("\n");
    checked(cases, r.status, &report)
}

fn typescript(work: &Path, files: &Files) -> Result<Outcome> {
    let node = tool("ORANGE_NODE", "node")?;
    super::typescript::check(work, &node, files)?;
    let mut args = vec![
        "--no-warnings",
        "--experimental-strip-types",
        "--test",
        "--test-concurrency=1",
        "--test-reporter=tap",
    ];
    args.extend(
        files
            .keys()
            .filter(|p| p.starts_with("tests/") && p.ends_with(".test.ts"))
            .map(String::as_str),
    );
    if args.len() <= 5 || args.len() > 13 {
        return Err("select 1-8 TypeScript tests".into());
    }
    let r = run(work, &node, &args, false)?;
    tap(&r)
}

fn tap(run: &Run) -> Result<Outcome> {
    let mut cases = vec![];
    let mut count = None;
    for row in run.log.lines() {
        if let Some(n) = row.strip_prefix("1..") {
            if count.replace(n.parse::<usize>()?).is_some() {
                return Err("duplicate test plan".into());
            }
        }
        if row.starts_with("    # Subtest:")
            || row.contains("# SKIP")
            || row.contains("# TODO")
            || row.contains("failureType: 'testCodeFailure'")
                && row.contains("ERR_UNKNOWN_FILE_EXTENSION")
        {
            return Err("nested or skipped test".into());
        }
        let (ok, body) = if let Some(s) = row.strip_prefix("ok ") {
            (true, s)
        } else if let Some(s) = row.strip_prefix("not ok ") {
            (false, s)
        } else {
            continue;
        };
        let (id, name) = body.split_once(" - ").ok_or("missing test name")?;
        if id.parse::<usize>()? != cases.len() + 1 || name.ends_with(".test.ts") {
            return Err("unexpected test identity".into());
        }
        cases.push((name.to_owned(), ok));
    }
    if count != Some(cases.len()) {
        return Err("missing tests".into());
    }
    let result = checked(cases, run.status, &run.log)?;
    let expected = [
        ("tests", result.passed + result.failed),
        ("pass", result.passed),
        ("fail", result.failed),
        ("cancelled", 0),
        ("skipped", 0),
        ("todo", 0),
    ];
    for (label, n) in expected {
        let row = format!("# {label} {n}");
        if run.log.lines().filter(|l| *l == row).count() != 1 {
            return Err("test count mismatch".into());
        }
    }
    Ok(result)
}

fn checked(cases: Vec<(String, bool)>, status: Option<i32>, log: &str) -> Result<Outcome> {
    let mut seen = BTreeSet::new();
    if cases.is_empty()
        || cases.len() > 256
        || cases.iter().any(|(name, _)| {
            name.is_empty() || name.len() > 512 || !safe_text(name) || !seen.insert(name)
        })
    {
        return Err("expected 1-256 distinct tests".into());
    }
    let passed = cases.iter().filter(|(_, ok)| *ok).count() as u32;
    let failed = cases.len() as u32 - passed;
    if status != Some(i32::from(failed != 0)) {
        return Err("inconsistent process exit".into());
    }
    Ok(Outcome {
        passed,
        failed,
        diagnostics: summarize(log),
        cases,
    })
}

pub(super) fn test(work: &Path, files: &Files, lang: &str) -> Result<Outcome> {
    let result = match lang {
        "python" => python(work, files)?,
        "typescript" => typescript(work, files)?,
        _ => return Err("unsupported language".into()),
    };
    if read_tree(work, lang)? != *files {
        return Err("test changed the selected source snapshot".into());
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reject_partial_or_skipped_terminal_results() {
        let log = "TAP version 13\nok 1 - sum\n1..1\n# tests 1\n# pass 1\n# fail 0\n# cancelled 0\n# skipped 0\n# todo 0\n";
        let parse = |s: String| {
            tap(&Run {
                status: Some(0),
                ok: true,
                log: s,
            })
        };
        assert!(parse(log.to_string()).is_ok());
        for bad in [
            log.replace("1..1", "1..2"),
            log.replace("sum", "sum # SKIP"),
            log.replace("# pass 1", ""),
            log.replace("sum", "broken.test.ts"),
        ] {
            assert!(parse(bad).is_err());
        }
        assert!(checked(vec![], Some(0), "").is_err());
        assert!(checked(vec![("a".into(), true), ("a".into(), true)], Some(0), "").is_err());
    }
}
