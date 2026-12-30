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
    edits_in(files, failed, None)
}

fn edits_in<'a>(
    files: &'a Files,
    failed: &BTreeSet<&str>,
    approved: Option<&[scope::Replacement]>,
) -> Vec<Edit<'a>> {
    let production = coding::targets::production(files);
    let mut groups = vec![];
    for (name, body) in files {
        if !is_editable(name, body) || name.ends_with(".rs") && !production.contains(name) {
            continue;
        }
        let allowed = approved.map(|items| suggestion_lines(name, body, items));
        if allowed.as_ref().is_some_and(BTreeSet::is_empty) {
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
            if allowed.as_ref().is_some_and(|sites| !sites.contains(&base)) {
                continue;
            }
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
                            let edit = Edit {
                                path: name,
                                at: base + pos,
                                old,
                                new,
                            };
                            list.push(edit);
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
    let (candidate, attempts, observed) = isolated(initial, lang, suite, items)?;
    Ok((candidate, attempts, observed.filter(Outcome::success)))
}

fn isolated(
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
    Ok((candidate, 1, Some(verified)))
}

/// Transport only a one-to-one mapping over the original unmodified suite.
/// Colliding leaf names are deliberately not used as repair evidence.
pub(super) fn case_delta(
    lang: &str,
    original: &Outcome,
    candidate: &Outcome,
) -> Result<Vec<wire::CaseDelta>> {
    if coding::suite(original)? != coding::suite(candidate)? {
        return Err("test selection changed".into());
    }
    if original.cases.len() > wire::MAX_CASE_HINTS {
        return Ok(vec![]);
    }
    let rows = candidate
        .cases
        .iter()
        .map(|(name, ok)| (name, *ok))
        .collect::<BTreeMap<_, _>>();
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for (name, before) in &original.cases {
        let id = wire::case_id(lang, name);
        if !seen.insert(id.clone()) {
            return Ok(vec![]);
        }
        out.push(wire::CaseDelta {
            id,
            before: *before,
            after: rows[name],
        });
    }
    Ok(out)
}

// Compute allowed line offsets once, before enumerating operators. If
// several lines now look alike none of them is safe to select by text.
fn suggestion_lines(name: &str, body: &str, items: &[scope::Replacement]) -> BTreeSet<usize> {
    let key = digest(name);
    items
        .iter()
        .filter(|item| item.key == key)
        .filter_map(|item| {
            let value = item.after.as_str();
            if value.contains(['\n', '\r']) || value.is_empty() {
                return None;
            }
            let pos = body.find(value)?;
            let end = pos + value.len();
            (body.rfind(value) == Some(pos)
                && (pos == 0 || body[..pos].ends_with('\n'))
                && (end == body.len()
                    || body[end..].starts_with('\n')
                    || body[end..].starts_with("\r\n")))
            .then_some(pos)
        })
        .collect()
}

/// A manual patch always gets just its requested test. The Codex path can
/// use one more search round only after a strictly improving first trial.
/// All variants start from that same seed. No device calls or source writes.
pub(super) fn refine(
    initial: &Files,
    lang: &str,
    baseline: &Outcome,
    items: &[scope::Replacement],
) -> Result<(Files, u32, Option<Outcome>)> {
    let suite = coding::suite(baseline)?;
    let started = std::time::Instant::now();
    let mut budget = TrialBudget::default();
    if !budget.take_trial() {
        return Err("trial budget".into());
    }
    let (seed, mut attempts, out) = isolated(initial, lang, Some(&suite), items)?;
    let Some(observed) = out else {
        return Ok((seed, attempts, None));
    };
    if observed.success()
        || !budget.revise(
            baseline.passed,
            observed.passed,
            maintains_passing_tests(&observed, baseline),
        )
    {
        return Ok((seed, attempts, Some(observed)));
    }
    let initial_failures = observed.cases.clone();
    let failed = initial_failures
        .iter()
        .filter(|(_, ok)| !*ok)
        .map(|(name, _)| name.as_str())
        .collect();
    let mut seen = BTreeSet::from([hashes(initial), hashes(&seed)]);
    let mut best = (seed.clone(), observed);
    for edit in edits_in(&seed, &failed, Some(items)) {
        if attempts >= wire::RETEST_LIMIT || started.elapsed().as_secs() >= 140 {
            break;
        }
        let mut candidate = seed.clone();
        edit.apply(&mut candidate)?;
        if !patch::allowed(lang, edit.path, &initial[edit.path], &candidate[edit.path])
            || !seen.insert(hashes(&candidate))
        {
            continue;
        }
        desk::guard()?;
        if !budget.take_trial() {
            break;
        }
        attempts += 1;
        let trial = match runner::verify(&candidate, lang) {
            Ok(report) => report,
            Err(e) if e.is::<runner::compiler::Failure>() => continue,
            Err(e) => return Err(e),
        };
        if coding::suite(&trial)? != suite {
            return Err("test selection changed".into());
        }
        if trial.passed > best.1.passed && maintains_passing_tests(&trial, &best.1) {
            best = (candidate, trial);
            if best.1.success() {
                break;
            }
        }
    }
    Ok((best.0, attempts, Some(best.1)))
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
    fn review_scope_is_filtered_before_spending_the_trial_budget() {
        let mut tree = Files::new();
        for n in 0..48 {
            tree.insert(
                format!("src/decoy{n}.py"),
                "def other(a,b):\n    return a + b\n".into(),
            );
        }
        tree.insert(
            "src/price.py".into(),
            format!(
                "{}def cost(x,y):\n    return x + y\n",
                "    return 1 + 2\n".repeat(26)
            ),
        );
        let approvals = [scope::Replacement {
            key: digest("src/price.py"),
            before: "    return x".into(),
            after: "    return x + y".into(),
        }];
        let options = edits_in(&tree, &BTreeSet::new(), Some(&approvals));
        assert_eq!(options.len(), 3);
        assert!(
            options
                .iter()
                .all(|e| e.path == "src/price.py" && e.at > 400)
        );
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn approved_two_file_seed_gets_an_isolated_followup_only_on_improvement() {
        let files = Files::from([
            (
                "Cargo.toml".into(),
                "[package]\nname=\"orange_trial\"\nversion=\"0.1.0\"\nedition=\"2021\"\n".into(),
            ),
            (
                "Cargo.lock".into(),
                "version = 4\n\n[[package]]\nname = \"orange_trial\"\nversion = \"0.1.0\"\n".into(),
            ),
            (
                "src/lib.rs".into(),
                "pub mod amount;\npub mod net;\n".into(),
            ),
            (
                "src/amount.rs".into(),
                "pub fn amount(a:i32,b:i32) -> i32 { a }\n".into(),
            ),
            (
                "src/net.rs".into(),
                "pub fn net(x:i32,y:i32) -> i32 { x }\n".into(),
            ),
            (
                "tests/price.rs".into(),
                concat!(
                    "use orange_trial::{amount::amount,net::net};\n",
                    "#[test]\nfn correct_amount(){assert_eq!(amount(3,5),15);}\n",
                    "#[test]\nfn correct_net(){assert_eq!(net(7,2),5);}\n",
                    "#[test]\nfn zero_discount(){assert_eq!(net(4,0),4);}\n",
                )
                .into(),
            ),
        ]);
        let original = files.clone();
        let baseline = runner::verify(&files, "rust").unwrap();
        assert_eq!((baseline.passed, baseline.failed), (1, 2));
        let change = |name: &str, expr: &str| {
            let path = format!("src/{name}.rs");
            let before = files[&path].trim().to_owned();
            let after = format!("{}{{ {expr} }}", before.split_once('{').unwrap().0);
            scope::Replacement {
                key: digest(&path),
                before,
                after,
            }
        };
        let both = [change("amount", "a * b"), change("net", "x + y")];
        let (_, manual, verified) = reviewed(
            &files,
            "rust",
            Some(&coding::suite(&baseline).unwrap()),
            &both,
        )
        .unwrap();
        assert!(verified.is_none() && manual == 1);
        let (fixed, trials, observed) = refine(&files, "rust", &baseline, &both).unwrap();
        let actual = observed.unwrap();
        assert!(actual.success() && (2..=wire::RETEST_LIMIT).contains(&trials));
        assert_eq!(
            case_delta("rust", &baseline, &actual)
                .unwrap()
                .iter()
                .filter(|v| !v.before && v.after)
                .count(),
            2
        );
        assert!(fixed["src/net.rs"].contains("x - y"));
        assert!(fixed["src/amount.rs"].contains("a * b"));
        assert_eq!(fixed["tests/price.rs"], original["tests/price.rs"]);
        assert_eq!(files, original);
        let (_, trials, observed) =
            refine(&files, "rust", &baseline, &[change("net", "x * y")]).unwrap();
        assert_eq!(trials, 1);
        let bad = observed.unwrap();
        assert!(
            case_delta("rust", &baseline, &bad)
                .unwrap()
                .iter()
                .any(|v| v.before && !v.after)
        );
    }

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
