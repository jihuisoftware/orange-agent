//! Only the reviewed SDK analyzer and compiler can produce diagnostics.
//! Never parse application stdout as a location or an edit instruction.
use super::*;
use compiler::{Failure, Issue};
use serde_json::Value;
use std::ops::Range;

fn point(source: &str, line: usize, column: usize, offset: Option<usize>) -> Option<usize> {
    if line == 0 || column == 0 {
        return None;
    }
    let (mut row, mut col, mut units) = (1, 1, 0);
    for (pos, ch) in source.char_indices() {
        if row == line && col == column {
            return offset.is_none_or(|n| n == units).then_some(pos);
        }
        units += ch.len_utf16();
        match ch {
            '\n' => {
                row += 1;
                col = 1;
            }
            _ => col += ch.len_utf16(),
        }
    }
    (row == line && col == column && offset.is_none_or(|n| n == units)).then_some(source.len())
}
fn number(v: &Value) -> Result<usize> {
    Ok(usize::try_from(
        v.as_u64().ok_or("missing diagnostic position")?,
    )?)
}
fn locate(s: &str, v: &Value) -> Result<usize> {
    point(
        s,
        number(&v["line"])?,
        number(&v["column"])?,
        Some(number(&v["offset"])?),
    )
    .ok_or("inconsistent Dart diagnostic span".into())
}
fn issue(
    path: &str,
    span: Range<usize>,
    line: usize,
    column: usize,
    code: &str,
    detail: &str,
) -> Result<Issue> {
    if !supported(path, "dart")
        || !path.ends_with(".dart")
        || span.start > span.end
        || code.is_empty()
        || code.len() > 96
        || !code
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
    {
        return Err("invalid Dart diagnostic".into());
    }
    let message = super::compiler::text(detail, 180);
    Ok(Issue {
        path: path.into(),
        span,
        summary: format!("{path}:{line}:{column} {code} {message}"),
        suggestions: vec![],
    })
}
fn parse(log: &str, status: Option<i32>, files: &Files) -> Result<Vec<Issue>> {
    let result: Value = serde_json::from_str(log)
        .map_err(|_| "Dart analyzer did not return structured diagnostics")?;
    if result["version"] != 1 {
        return Err("unrecognized Dart analyzer protocol".into());
    }
    let mut faults = vec![];
    for d in result["diagnostics"]
        .as_array()
        .ok_or("missing Dart diagnostics")?
    {
        match d["severity"].as_str() {
            Some("WARNING" | "INFO") => continue,
            Some("ERROR") => (),
            _ => return Err("unrecognized analyzer severity".into()),
        }
        let location = &d["location"];
        let path = location["file"]
            .as_str()
            .and_then(|s| s.strip_prefix("<project>/"))
            .ok_or("non-project Dart diagnostic")?;
        let body = files.get(path).ok_or("unknown diagnostic source")?;
        let range = &location["range"];
        let start = &range["start"];
        let span = locate(body, start)?..locate(body, &range["end"])?;
        faults.push(issue(
            path,
            span,
            number(&start["line"])?,
            number(&start["column"])?,
            d["code"].as_str().ok_or("missing analyzer code")?,
            d["problemMessage"].as_str().ok_or("missing diagnostic")?,
        )?);
        if faults.len() > 64 {
            return Err("too many Dart diagnostics".into());
        }
    }
    if status != Some(if faults.is_empty() { 0 } else { 3 }) {
        return Err("inconsistent Dart analyzer status".into());
    }
    Ok(faults)
}

fn kernel(log: &str, files: &Files) -> Result<Vec<Issue>> {
    let mut out = vec![];
    for line in log.lines() {
        let Some((site, message)) = line.split_once(": Error: ") else {
            continue;
        };
        let mut parts = site.rsplitn(3, ':');
        let column = parts.next().ok_or("missing column")?.parse()?;
        let row = parts.next().ok_or("missing row")?.parse()?;
        let path = parts.next().ok_or("missing source")?;
        let path = path.strip_prefix("<project>/").unwrap_or(path);
        let source = files.get(path).ok_or("unknown kernel diagnostic source")?;
        let start = point(source, row, column, None).ok_or("invalid kernel diagnostic position")?;
        let end = start + source[start..].chars().next().map_or(0, char::len_utf8);
        out.push(issue(
            path,
            start..end,
            row,
            column,
            "kernel_error",
            message,
        )?);
        if out.len() > 64 {
            return Err("too many compiler errors".into());
        }
    }
    if out.is_empty() {
        return Err("Dart compiler failed without a source location".into());
    }
    Ok(out)
}

pub(super) fn preflight(
    work: &Path,
    dart: &Path,
    entries: &[&String],
    files: &Files,
) -> Result<()> {
    let result = run(
        work,
        dart,
        &["analyze", "--format=json", "--no-fatal-warnings", "."],
        false,
    )?;
    let mut issues = parse(&result.log, result.status, files)?;
    if read_tree(work, "dart")? != *files {
        return Err("analyzer changed the input".into());
    }
    // A diagnostic suppression in a source file must not make an invalid
    // entrypoint look runnable. Compile every test before executing any test.
    if issues.is_empty() {
        for (index, path) in entries.iter().enumerate() {
            let output = format!("entry-{index}.dill");
            let build = run(
                work,
                dart,
                &[
                    "compile",
                    "kernel",
                    "--no-link-platform",
                    "--no-embed-sources",
                    "-o",
                    &output,
                    path,
                ],
                false,
            )?;
            if read_tree(work, "dart")? != *files {
                return Err("compiler changed the input".into());
            }
            if !build.ok {
                issues.extend(kernel(&build.log, files)?);
            } else {
                let target = work.join(&output);
                let m = target.symlink_metadata()?;
                if !m.is_file() || m.nlink() != 1 || m.len() == 0 {
                    return Err("missing Dart kernel output".into());
                }
                fs::remove_file(target)?;
            }
        }
    }
    issues.sort_by(|a, b| {
        (&a.path, a.span.start, &a.summary).cmp(&(&b.path, b.span.start, &b.summary))
    });
    issues.dedup_by(|a, b| a.path == b.path && a.span == b.span && a.summary == b.summary);
    if issues.len() > 64 {
        return Err("too many Dart errors".into());
    }
    if issues.is_empty() {
        Ok(())
    } else {
        Err(Box::new(Failure(
            issues,
            "dart analysis or compilation failed",
        )))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn spans_count_utf16_units_and_reject_surrogate_halves() {
        let s = "// 🍊\r\nString label(String value) => '橙🍊' + value.whatever();\r\n";
        let start = s.find("whatever").unwrap();
        let offset = s[..start].encode_utf16().count();
        let column = s[..start]
            .rsplit_once('\n')
            .unwrap()
            .1
            .encode_utf16()
            .count()
            + 1;
        assert_eq!(point(s, 2, column, Some(offset)), Some(start));
        assert_eq!(point(s, 1, 5, None), None);
        assert_eq!(point(s, 2, column, Some(offset + 1)), None);
        assert_eq!(point(s, 0, column, None), None);
    }
    #[test]
    fn only_trusted_local_offsets_and_exit_status_are_accepted() {
        let files = Files::from([("lib/x.dart".into(), "int x()=>true;".into())]);
        let mut v = json!({"version":1,"diagnostics":[{"severity":"ERROR","code":"return_of_invalid_type",
            "location":{"file":"<project>/lib/x.dart","range":{"start":{"offset":9,"line":1,"column":10},"end":{"offset":13,"line":1,"column":14}}},
            "problemMessage":"type mismatch"}]});
        let s = v.to_string();
        assert_eq!(parse(&s, Some(3), &files).unwrap()[0].span, 9..13);
        for code in [Some(0), None, Some(1)] {
            assert!(parse(&s, code, &files).is_err());
        }
        for bad in [
            s.replace("lib/x.dart", "../lib/x.dart"),
            s.replace("lib/x.dart", "lib/y.dart"),
            s.replace("ERROR", "UNKNOWN"),
            s.replace("offset\":9", "offset\":13"),
        ] {
            assert!(parse(&bad, Some(3), &files).is_err());
        }
        v["diagnostics"] = json!([]);
        assert!(parse(&v.to_string(), Some(3), &files).is_err());
        assert!(parse("fake analyzer", Some(0), &files).is_err());
        assert!(kernel("out of memory", &files).is_err());
        assert!(kernel("test/foreign.dart:1:1: Error: fake", &files).is_err());
    }
}
