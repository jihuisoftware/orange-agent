//! Small, bounded, test-guided edits to existing production expressions.
//! No test, manifest, dependency, script, or model-supplied command can change.
use super::diagnosis_policy::{MAX_TRIALS, TrialBudget};
use super::*;
use std::collections::BTreeSet;

const TRIALS: usize = MAX_TRIALS as usize;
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
        if name.ends_with(".dart") {
            rules.push(&["min(", "max("])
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

/// A linked defect may need several changes before a single failing test
/// turns green. Diagonal enumeration keeps the trial budget shared across
/// file counts rather than spending it on one large source file.
fn plans(items: &[Edit<'_>], remaining: usize) -> Vec<Vec<usize>> {
    fn extend(
        items: &[Edit<'_>],
        ceil: usize,
        current: &mut Vec<usize>,
        groups: &mut [Vec<Vec<usize>>],
    ) {
        if current.len() >= groups.len() {
            return;
        }
        for i in (0..ceil).rev() {
            if current.iter().any(|&j| items[j].path == items[i].path) {
                continue;
            }
            current.push(i);
            let bucket = &mut groups[current.len() - 1];
            if bucket.len() < TRIALS {
                bucket.push(current.clone());
            }
            extend(items, i, current, groups);
            current.pop();
        }
    }
    let mut buckets = vec![vec![]; remaining.min(4)];
    // Prefer the lowest-ranked (earliest) source and operator in each group.
    if buckets.is_empty() {
        return vec![];
    }
    for i in 0..items.len().min(TRIALS) {
        buckets[0].push(vec![i]);
        extend(items, i, &mut vec![i], &mut buckets);
    }
    let mut result = vec![];
    let mut iterators: Vec<_> = buckets.into_iter().map(Vec::into_iter).collect();
    while result.len() < TRIALS {
        let mut added = false;
        for &width in &[0, 0, 1, 2, 3, 1] {
            if let Some(choice) = iterators.get_mut(width).and_then(Iterator::next) {
                result.push(choice);
                added = true;
                if result.len() == TRIALS {
                    return result;
                }
            }
        }
        if !added {
            break;
        }
    }
    result
}

/// The owner has selected exact substitutions, not an approval to write.
/// Recompute them here rather than accepting modified files from the client.
pub(super) fn reviewed(
    initial: &Files,
    lang: &str,
    suite: Option<&str>,
    items: &[scope::Replacement],
) -> Result<(Files, u32, Option<Outcome>)> {
    let candidate = patch::replace(initial, lang, items).ok_or("unsupported source patch")?;
    let production =
        coding::targets::production(if suite.is_none() { &candidate } else { initial });
    for (path, old) in initial {
        let new = &candidate[path];
        if old != new && (!is_editable(path, old) || lang == "rust" && !production.contains(path)) {
            return Err("unsupported source patch".into());
        }
    }
    desk::guard()?;
    let verified = match runner::verify(&candidate, lang) {
        Ok(out) => out,
        Err(e) if e.is::<runner::compiler::Failure>() => return Ok((candidate, 1, None)),
        Err(e) => return Err(e),
    };
    if suite.is_some_and(|expected| coding::suite(&verified).as_deref().ok() != Some(expected)) {
        return Err("test selection changed".into());
    }
    Ok((candidate, 1, verified.success().then_some(verified)))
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
    search_with_budget(initial, lang, baseline, None)
}

pub(super) fn guided(
    initial: &Files,
    lang: &str,
    baseline: &Outcome,
) -> Result<(Files, u32, Option<Outcome>)> {
    search_with_budget(initial, lang, baseline, Some(TrialBudget::default()))
}

fn search_with_budget(
    initial: &Files,
    lang: &str,
    baseline: &Outcome,
    mut budget: Option<TrialBudget>,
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
        for plan in plans(&options, remaining) {
            if attempts >= TRIALS as u32 || start.elapsed().as_secs() >= 150 {
                break;
            }
            let mut candidate = files.clone();
            for &i in &plan {
                options[i].apply(&mut candidate)?;
            }
            if plan.iter().any(|&i| {
                let key = options[i].path;
                !patch::allowed(lang, key, &files[key], &candidate[key])
            }) {
                continue;
            }
            if !seen.insert(hashes(&candidate)) {
                continue;
            }
            if let Some(budget) = &mut budget {
                if !budget.take_trial() {
                    break;
                }
                desk::guard()?;
            }
            attempts += 1;
            let verified = match runner::verify(&candidate, lang) {
                Ok(out) => out,
                Err(e) if e.is::<runner::compiler::Failure>() => continue,
                Err(e) => return Err(e),
            };
            eprintln!(
                "trial {attempts} edits={} passed={} failed={}",
                plan.len(),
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
                if let Some(budget) = &mut budget {
                    if !budget.revise(best.passed, verified.passed, true) {
                        continue;
                    }
                    eprintln!(
                        "diagnosis revision=1 preserved=true passed={} next={} used={attempts}",
                        best.passed, verified.passed
                    );
                }
                remaining -= plan.len();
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
        assert!(plans(&items, 2).iter().any(|v| v.len() == 2));
        assert!(plans(&items, 1).iter().all(|v| v.len() == 1));
    }
    #[test]
    fn coupled_choices_cover_four_files_and_keep_the_total_bounded() {
        let entries = Files::from_iter((0..4).map(|i| {
            (
                format!("src/price{i}.py"),
                "def f(a,b):\n    return a + b\n".into(),
            )
        }));
        let items = edits(&entries, &BTreeSet::new());
        let choices = plans(&items, 4);
        assert!(choices.iter().any(|v| v.len() == 4));
        assert_eq!(choices.len(), TRIALS);
        for plan in choices {
            let touched = plan.iter().map(|&i| items[i].path).collect::<BTreeSet<_>>();
            assert_eq!(plan.len(), touched.len());
        }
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
