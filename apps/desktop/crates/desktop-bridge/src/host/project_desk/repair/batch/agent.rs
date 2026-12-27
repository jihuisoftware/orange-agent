//! Test-directed planning. The paired runner supplies fingerprints, never
//! instructions. Resolve them against the same re-opened suite and draft.
use super::*;

fn name(line: &str) -> Option<&str> {
    let (prefix, _) = line.split_once('(')?;
    let (ty, name) = prefix.trim().rsplit_once(' ')?;
    (!ty.is_empty()
        && !name.is_empty()
        && name.bytes().all(|c| c == b'_' || c.is_ascii_alphanumeric()))
    .then_some(name)
}

// Restrict evidence to a single conventional test declaration. In particular
// never borrow an assertion from a following test when the first one is empty.
fn test_rows(text: &str) -> impl Iterator<Item = (&str, &str)> {
    text.split_inclusive('\n')
        .scan(0usize, |offset, line| {
            let start = *offset;
            *offset += line.len();
            Some((line, start))
        })
        .filter_map(|(line, at)| {
            let line = line.trim_start();
            if !line.starts_with("test(") && !line.starts_with("testWidgets(") {
                return None;
            }
            let tail = &text[at..];
            let tail = &tail[..tail.floor_char_boundary(4096)];
            let (block, _) = tail.split_once("});")?;
            if block.lines().skip(1).any(|row| {
                row.trim_start().starts_with("test(")
                    || row.trim_start().starts_with("testWidgets(")
            }) {
                return None;
            }
            test_row(block)
        })
}

fn test_row(row: &str) -> Option<(&str, &str)> {
    let row = row.trim();
    let test = row
        .strip_prefix("test(")
        .or_else(|| row.strip_prefix("testWidgets("))?
        .trim_start();
    let quote = test.chars().next().filter(|c| matches!(c, '\'' | '"'))?;
    let (title, body) = test[1..].split_once(quote)?;
    let body = body.trim_start().strip_prefix(',')?;
    if title.is_empty()
        || title.len() > 100
        || !safe_text(title)
        || sensitive(title)
        || !body.contains("expect(")
    {
        return None;
    }
    Some((title, body))
}

fn calls(body: &str, symbol: &str) -> bool {
    body.match_indices(symbol).any(|(pos, _)| {
        !body[..pos].ends_with(|c: char| c.is_alphanumeric() || c == '_')
            && body[pos + symbol.len()..].trim_start().starts_with('(')
    })
}

/// Only suggest uniquely identifiable declarations directly referenced by a
/// test or the user's objective. The editable preview carries no authority.
pub(super) fn plan(files: &Files, objective: &str) -> Result<View> {
    if !goal_valid(objective) {
        return Err(invalid());
    }
    let tests: Vec<_> = files
        .iter()
        .filter(|(p, _)| scope::test(p))
        .flat_map(|(_, body)| test_rows(body))
        .take(512)
        .collect();
    let mut choices = vec![];
    for (path, body) in files
        .iter()
        .filter(|(p, b)| scope::editable(p) && b.len() <= project_schema::FILE_LIMIT)
    {
        let mut matches = vec![];
        for line in declarations(body) {
            let Some(symbol) = name(line) else { continue };
            if body.matches(line).count() != 1 {
                continue;
            }
            let explicit = objective
                .split(|c: char| !c.is_alphanumeric() && c != '_')
                .any(|w| w == symbol);
            let evidence = tests.iter().filter(|(_, row)| calls(row, symbol)).count();
            if explicit || evidence > 0 {
                matches.push((explicit, line));
            }
        }
        let explicit = matches.iter().any(|m| m.0);
        matches.retain(|m| m.0 == explicit);
        if matches.len() > 1 {
            return Err(failure("AGENT_AMBIGUOUS"));
        }
        if let Some((_, line)) = matches.first() {
            choices.push(Choice {
                path: path.clone(),
                sha256: digest(body),
                before: line.to_string(),
                goal: objective.to_string(),
            });
        }
    }
    if choices.is_empty() || choices.len() > MAX {
        return Err(failure("AGENT_SCOPE"));
    }
    Batch::new(String::new(), String::new(), &choices, files)?.view(String::new(), files, false)
}

// No strings, calls, imports, member access, assignment, comments or new
// identifiers in automatically tested expressions. Other drafts stay manual.
pub(super) fn bounded(before: &str, after: &str) -> bool {
    let Some((signature, _)) = before.split_once(')') else {
        return false;
    };
    let Some((_, params)) = signature.split_once('(') else {
        return false;
    };
    let Some((head, expr)) = after.split_once("=>") else {
        return false;
    };
    if head.trim_end().strip_suffix(')') != Some(signature)
        || after.len() > 512
        || !safe_text(after)
    {
        return false;
    }
    let mut allowed = BTreeSet::from(["true", "false", "null"]);
    if !params.trim().is_empty() {
        for p in params.split(',') {
            let mut parts = p.split_whitespace();
            if !matches!(parts.next(), Some("int" | "num" | "bool" | "double")) {
                return false;
            }
            let Some(param) = parts.next() else {
                return false;
            };
            if parts.next().is_some() || !block::ident(param) || !allowed.insert(param) {
                return false;
            }
        }
    }
    expr.trim()
        .strip_suffix(';')
        .is_some_and(|s| expression(s, &allowed))
}

// Recognize an operand followed by zero or more operator/operand pairs.
// Parentheses can begin a group only where a value is expected. A colon
// must close a conditional in the same group. The compiler checks types.
pub(in crate::host::project_desk::repair) fn expression(
    mut rest: &str,
    allowed: &BTreeSet<&str>,
) -> bool {
    if !rest.is_ascii()
        || ["++", "--", "//", "/*", "*/", "=>"]
            .iter()
            .any(|s| rest.contains(s))
    {
        return false;
    }
    let mut questions = vec![0usize];
    let mut need_value = true;
    loop {
        rest = rest.trim_start_matches(' ');
        let Some(&first) = rest.as_bytes().first() else {
            return !need_value && questions == [0];
        };
        if need_value {
            match first {
                b'(' => questions.push(0),
                b'-' | b'!' | b'~' => (),
                b'0'..=b'9' => {
                    rest = rest.trim_start_matches(|c: char| c.is_ascii_digit());
                    if let Some(fraction) = rest.strip_prefix('.') {
                        rest = fraction.trim_start_matches(|c: char| c.is_ascii_digit());
                        if rest == fraction {
                            return false;
                        }
                    }
                    need_value = false;
                    continue;
                }
                _ => {
                    let end = rest
                        .find(|c: char| !c.is_ascii_alphanumeric() && c != '_')
                        .unwrap_or(rest.len());
                    if end == 0 || !allowed.contains(&rest[..end]) {
                        return false;
                    }
                    rest = &rest[end..];
                    need_value = false;
                    continue;
                }
            }
            rest = &rest[1..];
        } else if first == b')' {
            if questions.len() == 1 || questions.pop() != Some(0) {
                return false;
            }
            rest = &rest[1..];
        } else {
            let Some(op) = [
                ">>>", "<<", ">>", "~/", "==", "!=", ">=", "<=", "&&", "||", "??", "+", "-", "*",
                "/", "%", "<", ">", "|", "&", "^", "?", ":",
            ]
            .into_iter()
            .find(|op| rest.starts_with(op)) else {
                return false;
            };
            let level = questions.len() - 1;
            match op {
                "?" => questions[level] += 1,
                ":" if questions[level] > 0 => questions[level] -= 1,
                ":" => return false,
                _ => (),
            }
            rest = &rest[op.len()..];
            need_value = true;
        }
    }
}

pub(super) fn automated(view: &View) -> Result<()> {
    if view.steps.iter().any(|s| {
        s.candidate
            .as_deref()
            .is_none_or(|v| !bounded(&s.choice.before, &block::canonical(v)))
    }) {
        return Err(failure("AGENT_MANUAL_REVIEW"));
    }
    Ok(())
}

// A compact, checked hint for small local models. Use it only when the
// failed assertion has literal integer inputs, the name agrees with the
// arithmetic, and the original declaration has the corresponding shape.
fn hint(before: &str, title: &str, assertion: &str) -> Option<String> {
    let form = block::canonical(before);
    let before = form.as_ref();
    let symbol = name(before)?;
    let (params, old) = before.split_once('(')?.1.split_once(')')?;
    let (left, right) = params.split_once(',')?;
    let left = left.trim().strip_prefix("int ")?;
    let right = right.trim().strip_prefix("int ")?;
    let (call, expected) = assertion
        .trim()
        .strip_prefix(symbol)?
        .strip_prefix('(')?
        .split_once(')')?;
    let (x, y) = call.split_once(',')?;
    let x = x.trim().parse::<i64>().ok()?;
    let y = y.trim().parse::<i64>().ok()?;
    let expected = expected
        .trim()
        .strip_prefix(',')?
        .trim()
        .parse::<i64>()
        .ok()?;
    let operations = [
        ("+", "sum", x.checked_add(y)),
        ("-", "difference", x.checked_sub(y)),
        ("*", "product", x.checked_mul(y)),
    ];
    let label = title.split_once(": ").map_or(title, |(prefix, _)| prefix);
    let (_, term, _) = operations
        .iter()
        .find(|(_, term, value)| label.eq_ignore_ascii_case(term) && *value == Some(expected))?;
    let (_, prior, _) = operations
        .iter()
        .find(|(op, _, _)| old.trim() == format!("=> {left} {op} {right};"))?;
    if term == prior {
        return None;
    }
    Some(format!(
        "Return the {term} of {left} and {right}, not the {prior}."
    ))
}

pub(super) fn feedback(view: &View, report: &Report, files: &Files) -> Result<(usize, String)> {
    automated(view)?;
    let mut edits: Vec<scope::Replacement> =
        serde_json::from_str(view.draft.as_deref().ok_or_else(stale)?).map_err(storage)?;
    for e in &mut edits {
        e.key = digest(&e.key);
    }
    let patch = scope::Patch {
        snapshot: scope::snapshot(&report.files),
        edits,
    };
    let proof = digest(serde_json::to_vec(&patch).map_err(storage)?);
    if report.phase != "unresolved" {
        return Err(stale());
    }
    let cases = report
        .baseline
        .diagnostics
        .strip_prefix(&format!("candidate rejected\norange-test {proof} "))
        .and_then(|s| s.lines().next())
        .ok_or_else(|| failure("AGENT_AMBIGUOUS"))?;
    resolve_failures(view, files, cases)
}

// Resolve the full set before reserving a single model call. Re-test the
// entire candidate after each change instead of applying a stale second fix.
fn resolve_failures(view: &View, files: &Files, cases: &str) -> Result<(usize, String)> {
    let ambiguous = || failure("AGENT_AMBIGUOUS");
    let ordered: Vec<_> = cases.split(',').collect();
    let ids: BTreeSet<_> = ordered.iter().copied().collect();
    if ids.len() != ordered.len()
        || ids.len() > scope::MAX_TESTS
        || ids.iter().any(|id| !orange_protocol::valid_digest(id))
    {
        return Err(ambiguous());
    }
    let mut found = BTreeMap::new();
    for (path, text) in files.iter().filter(|(p, _)| scope::test(p)) {
        for (title, body) in test_rows(text) {
            let id = digest(format!("{path}::{title}"));
            if !ids.contains(id.as_str()) {
                continue;
            }
            if found.contains_key(&id) || body.matches("expect(").count() != 1 {
                return Err(ambiguous());
            }
            let mut matching =
                view.steps.iter().enumerate().filter(|(_, s)| {
                    name(&s.choice.before).is_some_and(|symbol| calls(body, symbol))
                });
            let (i, step) = matching.next().ok_or_else(ambiguous)?;
            if matching.next().is_some() {
                return Err(ambiguous());
            }
            let symbol = name(&step.choice.before).ok_or_else(stale)?;
            let assertion = body
                .split_once("expect(")
                .and_then(|(_, s)| s.split_once(");"))
                .map(|pair| pair.0)
                .filter(|s| s.len() <= 140 && safe_text(s) && !sensitive(s) && calls(s, symbol))
                .ok_or_else(ambiguous)?;
            let goal = hint(&step.choice.before, title, assertion).unwrap_or_else(|| {
                format!("Repair the function for this failed assertion: expect({assertion});")
            });
            found.insert(id, (i, goal));
        }
    }
    let mut repairs = BTreeMap::new();
    let mut first = None;
    for id in ordered {
        let (i, goal) = found.remove(id).ok_or_else(ambiguous)?;
        if view.steps[i].attempts >= 2 {
            return Err(failure("PROJECT_GOAL_BUDGET"));
        }
        if repairs.get(&i).is_some_and(|old| old != &goal) {
            return Err(ambiguous());
        }
        first.get_or_insert(i);
        repairs.insert(i, goal);
    }
    if repairs.len() as u32 > view.budget.saturating_sub(view.used) {
        return Err(failure("PROJECT_GOAL_BUDGET"));
    }
    let i = first.ok_or_else(ambiguous)?;
    Ok((i, repairs.remove(&i).ok_or_else(ambiguous)?))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn independent_failures_require_complete_evidence_and_remaining_budget() {
        let files=BTreeMap::from([
            ("lib/add.dart".into(),"int add(int x, int y) => x - y;".into()),
            ("lib/mul.dart".into(),"int mul(int x, int y) => x + y;".into()),
            ("test/both_test.dart".into(),"test('sum', () { expect(add(4, 2), 6); });\ntest('product', () { expect(mul(4, 2), 8); });".into())
        ]);
        let mut view = plan(&files, "repair").unwrap();
        let first = digest("test/both_test.dart::sum");
        let second = digest("test/both_test.dart::product");
        let both = format!("{second},{first}");
        view.used = 2;
        for step in &mut view.steps {
            step.attempts = 1;
        }
        assert_eq!(resolve_failures(&view, &files, &both).unwrap().0, 1);
        assert_eq!(resolve_failures(&view, &files, &first).unwrap().0, 0);
        for bad in [
            format!("{first},{first}"),
            format!("{first},{}", digest("wrong")),
            "multiple".into(),
        ] {
            assert_eq!(
                resolve_failures(&view, &files, &bad).unwrap_err().code,
                "AGENT_AMBIGUOUS"
            );
        }
        view.used = 3;
        assert_eq!(
            resolve_failures(&view, &files, &both).unwrap_err().code,
            "PROJECT_GOAL_BUDGET"
        );
        view.steps[1].attempts = 2;
        assert!(resolve_failures(&view, &files, &second).is_err());
    }
    #[test]
    fn unsupported_or_conflicting_hints_do_not_override_the_test() {
        let function = "int compute(int x, int y) => x + y;";
        assert_eq!(
            hint(function, "difference", "compute(8, 3), 5").as_deref(),
            Some("Return the difference of x and y, not the sum.")
        );
        assert_eq!(hint(function, "sum", "compute(8, 3), 5"), None);
        assert!(hint(function, "product: signed inputs", "compute(-2, 4), -8").is_some());
        assert!(hint(function, "product: signed inputs", "compute(-2, 4), 2").is_none());
        assert_eq!(hint(function, "difference", "compute(a, b), 5"), None);
    }
    #[test]
    fn multiline_cases_do_not_cross_test_boundaries() {
        let cases =
            "test('empty', () {\n});\ntest(\n  'identity', () {\n  expect(value(1), 1);\n});";
        let actual = test_rows(cases).collect::<Vec<_>>();
        assert_eq!(actual.len(), 1);
        assert_eq!(actual[0].0, "identity");
        assert!(calls(actual[0].1, "value"));
        assert_eq!(
            test_rows("test('a', () {\n test('b', () { expect(f(1), 1); });").count(),
            1
        );
    }
    #[test]
    fn automatic_execution_is_expression_only() {
        let before = "int value(int a, int b) => a - b;";
        for body in [
            "a + b",
            "a > b ? a : b",
            "a == b ? 0 : 1",
            "(a + b) ~/ 2",
            "(a > b && b != 0) ? (a - b) : -(b + 1)",
            "a == 0 ? 0 : (b < 0 ? -b : b)",
            "a * (b + (3 - a))",
        ] {
            assert!(bounded(
                before,
                &format!("int value(int a, int b) => {body};")
            ));
        }
        for body in [
            "run()",
            "a++",
            "a = 2",
            "newValue",
            "a.call()",
            "a; x",
            "a /* b",
            "'a'",
            "exit(0)",
            "a(b)",
            "(a)(b)",
            "a! (b)",
            "(a + b)()",
            "a ( b )",
            "a + ()",
            "a ? (b : a)",
            "a : b",
            "a ? b",
            "a +",
            "(a +) b",
            "a b",
            "a &&= b",
            "a - (b",
            "1.0.toInt()",
            "1..2",
        ] {
            assert!(!bounded(
                before,
                &format!("int value(int a, int b) => {body};")
            ));
        }
        assert!(!bounded(before, "int other(int a, int b) => a + b;"));
        assert!(bounded(
            "double cost(double a) => a;",
            "double cost(double a) => (a * 0.25) + 1.75;"
        ));
        assert!(bounded("int count() => 1;", "int count() => 2;"));
    }
    #[test]
    fn preview_follows_actual_calls_and_stops_on_ambiguity() {
        let mut files = BTreeMap::from([
            ("lib/a.dart".into(), "int add(int a, int b) => a-b;".into()),
            (
                "test/a_test.dart".into(),
                "test('sum', () { expect(add(1, 2), 3); });".into(),
            ),
        ]);
        assert_eq!(plan(&files, "fix failing tests").unwrap().steps.len(), 1);
        assert!(!calls("expect(badadd(1), 1)", "add"));
        files
            .get_mut("lib/a.dart")
            .unwrap()
            .push_str("\nint other(int a) => a+1;");
        files
            .get_mut("test/a_test.dart")
            .unwrap()
            .push_str("\ntest('other', () { expect(other(1), 1); });");
        assert!(plan(&files, "fix failing tests").is_err());
        assert_eq!(plan(&files, "fix add").unwrap().steps.len(), 1);
    }
}
