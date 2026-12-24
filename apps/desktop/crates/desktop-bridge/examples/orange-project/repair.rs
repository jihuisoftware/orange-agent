//! Small, bounded, test-guided edits to existing production expressions.
//! No test, manifest, dependency, script, or model-supplied command can change.
use super::*;
use std::collections::BTreeSet;

const TRIALS: usize = 24;
#[derive(Clone, Debug)]
struct Edit<'a> {
    path: &'a str,
    at: usize,
    old: &'static str,
    new: &'static str,
}
impl Edit<'_> {
    fn apply(&self, files: &mut Files) -> Result<()> {
        let source = files.get_mut(self.path).ok_or("missing repair input")?;
        let range = self.at..self.at + self.old.len();
        if source.get(range.clone()) != Some(self.old) {
            return Err("source changed".into());
        }
        source.replace_range(range, self.new);
        Ok(())
    }
}

fn edits<'a>(files: &'a Files, failed: &BTreeSet<&str>) -> Vec<Edit<'a>> {
    let production = coding::targets::production(files);
    let mut groups = vec![];
    for (name, body) in files {
        if !is_editable(name, body) || name.ends_with(".rs") && !production.contains(name) {
            continue;
        }
        let mut rules: Vec<&[&'static str]> = vec![
            &[" + ", " - ", " * ", " / "],
            &[" == ", " != "],
            &[" < ", " <= ", " > ", " >= "],
        ];
        if name.ends_with(".py") {
            rules.extend([&["min(", "max("][..], &[" and ", " or "][..]])
        }
        if name.ends_with(".ts") {
            rules.extend([&["Math.min(", "Math.max("][..], &[" === ", " !== "][..]])
        }
        if name.ends_with(".rs") {
            rules.push(&[".min(", ".max("])
        }
        if !name.ends_with(".py") {
            rules.push(&[" && ", " || "])
        }
        let mut list = vec![];
        let mut start = 0;
        for line in body.split_inclusive('\n') {
            let base = start;
            start += line.len();
            let trimmed = line.trim_start();
            if trimmed.starts_with(['#', '/', '*', '@'])
                || line.contains(['\'', '"', '`'])
                || line.contains("//")
                || line.contains("/*")
                || line.contains('#')
                || line.contains("assert")
                || script_source(name)
                    && !(trimmed.starts_with("return ")
                        || line.contains("=> ")
                        || trimmed.starts_with("if "))
            {
                continue;
            }
            for ops in &rules {
                for &old in *ops {
                    for (pos, _) in line.match_indices(old) {
                        if old.ends_with('(')
                            && !old.starts_with('.')
                            && pos > 0
                            && line[..pos]
                                .ends_with(|c: char| c.is_alphanumeric() || c == '_' || c == '.')
                        {
                            continue;
                        }
                        for &new in *ops {
                            if old == new {
                                continue;
                            }
                            list.push(Edit {
                                path: name,
                                at: base + pos,
                                old,
                                new,
                            });
                            if list.len() == TRIALS {
                                break;
                            }
                        }
                        if list.len() == TRIALS {
                            break;
                        }
                    }
                    if list.len() == TRIALS {
                        break;
                    }
                }
                if list.len() == TRIALS {
                    break;
                }
            }
            if list.len() == TRIALS {
                break;
            }
        }
        if !list.is_empty() {
            let stem = Path::new(name)
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("");
            let rank = failed.iter().filter(|s| s.contains(stem)).count();
            groups.push((std::cmp::Reverse(rank), list));
        }
    }
    groups.sort_by_key(|g| g.0);
    // Round robin: a large file cannot consume every available test attempt.
    let mut result = vec![];
    for row in 0..TRIALS {
        for (_, group) in &groups {
            if let Some(edit) = group.get(row) {
                result.push(edit.clone());
                if result.len() == TRIALS {
                    return result;
                }
            }
        }
    }
    result
}

fn plans(items: &[Edit<'_>], remaining: usize) -> Vec<(usize, Option<usize>)> {
    let mut pairs = vec![];
    if remaining > 1 {
        // Try coupled fixes even when neither change on its own fixes a test.
        'outer: for right in 1..items.len() {
            for left in 0..right {
                if items[left].path != items[right].path {
                    pairs.push((left, Some(right)));
                    if pairs.len() == 8 {
                        break 'outer;
                    }
                }
            }
        }
    }
    let singles = TRIALS - pairs.len();
    (0..items.len().min(singles))
        .map(|i| (i, None))
        .chain(pairs)
        .collect()
}

fn maintains_passing_tests(out: &Outcome, prior: &Outcome) -> bool {
    prior
        .cases
        .iter()
        .filter(|(_, ok)| *ok)
        .all(|case| out.cases.contains(case))
}

pub(super) fn search(
    initial: &Files,
    lang: &str,
    baseline: &Outcome,
) -> Result<(Files, u32, Option<Outcome>)> {
    let mut files = initial.clone();
    let suite = coding::suite(baseline)?;
    let mut best = baseline.clone();
    let mut attempts = 0;
    let mut seen = BTreeSet::from([hashes(initial)]);
    let start = std::time::Instant::now();
    let mut remaining = 4;
    while remaining > 0 {
        let failed = best
            .cases
            .iter()
            .filter(|(_, ok)| !*ok)
            .map(|(id, _)| id.as_str())
            .collect();
        let options = edits(&files, &failed);
        let mut improvement = None;
        for (i, other) in plans(&options, remaining) {
            if attempts >= TRIALS as u32 || start.elapsed().as_secs() >= 150 {
                break;
            }
            let mut candidate = files.clone();
            options[i].apply(&mut candidate)?;
            if let Some(j) = other {
                options[j].apply(&mut candidate)?
            }
            if !seen.insert(hashes(&candidate)) {
                continue;
            }
            attempts += 1;
            let verified = match runner::verify(&candidate, lang) {
                Ok(out) => out,
                Err(e) if e.is::<runner::compiler::Failure>() => continue,
                Err(e) => return Err(e),
            };
            eprintln!(
                "trial {attempts} edits={} passed={} failed={}",
                1 + usize::from(other.is_some()),
                verified.passed,
                verified.failed
            );
            if coding::suite(&verified)? != suite || !maintains_passing_tests(&verified, &best) {
                continue;
            }
            if verified.success() {
                return Ok((candidate, attempts, Some(verified)));
            }
            if verified.passed > best.passed {
                remaining -= 1 + usize::from(other.is_some());
                improvement = Some((candidate, verified));
                break;
            }
        }
        let Some((next, verified)) = improvement else {
            break;
        };
        files = next;
        best = verified;
    }
    Ok((initial.clone(), attempts, None))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mixes_files_without_editing_tests_literals_or_comments() {
        let tree = Files::from([
            (
                "src/a.py".into(),
                "def a(n):\n    return min(0, n)\n".into(),
            ),
            ("src/b.py".into(), "def b(n):\n    return n - n\n".into()),
            ("tests/test_b.py".into(), "    return n - n\n".into()),
            (
                "src/config.py".into(),
                "    # return n + n\n    return 'min(a + b)'\n".into(),
            ),
        ]);
        let items = edits(&tree, &BTreeSet::from(["test_b"]));
        assert_eq!(items.len(), 4);
        assert_eq!(items[0].path, "src/b.py");
        assert!(plans(&items, 2).iter().any(|v| v.1.is_some()));
        assert!(plans(&items, 1).iter().all(|v| v.1.is_none()));
    }
    #[test]
    fn a_higher_count_cannot_hide_a_regression() {
        let make = |a, b, c| Outcome {
            passed: 0,
            failed: 0,
            diagnostics: String::new(),
            cases: vec![("old".into(), a), ("new".into(), b), ("other".into(), c)],
        };
        assert!(!maintains_passing_tests(
            &make(false, true, true),
            &make(true, false, false)
        ));
    }
}
