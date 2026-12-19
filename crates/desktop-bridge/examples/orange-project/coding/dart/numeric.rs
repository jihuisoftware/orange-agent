//! Alternative evaluation orders for small, pure Dart double expressions.
//! Only an observed non-finite result permits search. The assertion supplies
//! a witness, never the replacement. The ordinary suite and approval still run.
use super::{Files, Outcome, name, targets::Target};
use std::collections::{BTreeMap, BTreeSet};
use syn::{BinOp, Expr, Lit, UnOp};

const MAX_TERMS: usize = 16;
const MAX_DEGREE: usize = 6;

#[derive(Clone)]
struct Term {
    sign: i32,
    factors: Vec<String>,
}

fn scalar(e: &Expr) -> Option<f64> {
    let v = match e {
        Expr::Lit(l) if l.attrs.is_empty() => match &l.lit {
            Lit::Float(n) if n.suffix().is_empty() => n.base10_parse().ok()?,
            Lit::Int(n) if n.suffix().is_empty() => n.base10_parse().ok()?,
            _ => return None,
        },
        Expr::Unary(u) if u.attrs.is_empty() && matches!(u.op, UnOp::Neg(_)) => -scalar(&u.expr)?,
        _ => return None,
    };
    v.is_finite().then_some(v)
}

// Evaluate the source grouping and expand a symbolic copy in the same walk.
// Repeated factors and signs are retained. No calls, getters, division,
// dynamic dispatch, assignments or integer variables are permitted.
fn expand(e: &Expr, values: &BTreeMap<String, f64>, depth: u8) -> Option<(f64, Vec<Term>)> {
    let next = depth.checked_sub(1)?;
    match e {
        Expr::Paren(p) if p.attrs.is_empty() => expand(&p.expr, values, next),
        Expr::Path(p) if p.attrs.is_empty() && p.qself.is_none() => {
            let key = p.path.get_ident()?.to_string();
            Some((
                *values.get(&key)?,
                vec![Term {
                    sign: 1,
                    factors: vec![key],
                }],
            ))
        }
        Expr::Lit(l) if l.attrs.is_empty() => {
            let v = scalar(e)?;
            let token = match &l.lit {
                Lit::Float(n) => n.to_string(),
                Lit::Int(n) if v <= 1.0 => format!("{}.0", n.base10_digits()),
                _ => return None,
            };
            Some((
                v,
                vec![Term {
                    sign: 1,
                    factors: if v == 1.0 { vec![] } else { vec![token] },
                }],
            ))
        }
        Expr::Unary(u) if u.attrs.is_empty() && matches!(u.op, UnOp::Neg(_)) => {
            let (v, mut terms) = expand(&u.expr, values, next)?;
            for t in &mut terms {
                t.sign = -t.sign
            }
            Some((-v, terms))
        }
        Expr::Binary(b) if b.attrs.is_empty() => {
            let (x, mut left) = expand(&b.left, values, next)?;
            let (y, mut right) = expand(&b.right, values, next)?;
            match b.op {
                BinOp::Add(_) | BinOp::Sub(_) => {
                    if left.len() + right.len() > MAX_TERMS {
                        return None;
                    }
                    let minus = matches!(b.op, BinOp::Sub(_));
                    if minus {
                        for t in &mut right {
                            t.sign = -t.sign
                        }
                    }
                    left.append(&mut right);
                    Some((if minus { x - y } else { x + y }, left))
                }
                BinOp::Mul(_) => {
                    if left.len() * right.len() > MAX_TERMS {
                        return None;
                    }
                    let mut terms = vec![];
                    for a in left {
                        for b in &right {
                            if a.factors.len() + b.factors.len() > MAX_DEGREE {
                                return None;
                            }
                            let mut factors = a.factors.clone();
                            factors.extend(b.factors.iter().cloned());
                            terms.push(Term {
                                sign: a.sign * b.sign,
                                factors,
                            });
                        }
                    }
                    Some((x * y, terms))
                }
                _ => None,
            }
        }
        _ => None,
    }
}

fn canonical(terms: &[Term]) -> Vec<(i32, Vec<String>)> {
    let mut entries = terms
        .iter()
        .map(|t| {
            let mut sorted = t.factors.clone();
            sorted.sort();
            (t.sign, sorted)
        })
        .collect::<Vec<_>>();
    entries.sort();
    entries
}

fn render(terms: &[Term]) -> String {
    let mut s = String::new();
    for t in terms {
        match (s.is_empty(), t.sign < 0) {
            (true, true) => s.push('-'),
            (true, false) => (),
            (false, true) => s.push_str(" - "),
            (false, false) => s.push_str(" + "),
        }
        if t.factors.is_empty() {
            s.push_str("1.0")
        } else {
            s.push_str(&t.factors.join(" * "))
        }
    }
    s
}

fn variants(terms: &[Term], values: &BTreeMap<String, f64>) -> Vec<String> {
    let mut candidates = vec![];
    for variable in values.keys() {
        let (mut grouped, mut other): (Vec<_>, Vec<_>) = terms
            .iter()
            .cloned()
            .partition(|t| t.factors.contains(variable));
        if grouped.len() < 2 {
            continue;
        }
        for t in &mut grouped {
            let index = t
                .factors
                .iter()
                .position(|f| f == variable)
                .expect("partitioned factor");
            t.factors.remove(index);
        }
        other.insert(
            0,
            Term {
                sign: 1,
                factors: vec![variable.clone(), format!("({})", render(&grouped))],
            },
        );
        candidates.push(render(&other));
    }
    candidates.push(render(terms));
    candidates
}

fn parse(body: &str) -> Option<Expr> {
    if body.len() > 384
        || !body
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_+-*(). \r\n\t".contains(&b))
        || ["--", "++", "**", "/*"].iter().any(|s| body.contains(s))
    {
        return None;
    }
    syn::parse_str(body).ok()
}

fn parameters(t: &Target) -> Option<Vec<String>> {
    let (head, rest) = t.definition.split_once('(')?;
    if head.split_whitespace().collect::<Vec<_>>() != ["double", t.symbol.as_str()] {
        return None;
    }
    let params = rest
        .split_once(')')?
        .0
        .split(',')
        .map(|p| {
            let parts = p.split_whitespace().collect::<Vec<_>>();
            let ["double", id] = parts.as_slice() else {
                return None;
            };
            name(id).then(|| id.to_string())
        })
        .collect::<Option<Vec<_>>>()?;
    (params.len() <= 8 && params.iter().collect::<BTreeSet<_>>().len() == params.len())
        .then_some(params)
}

// An unqualified test call can be matched only through a single direct local
// package import, or a part explicitly declared by that library. Paths here
// are keys in the approved snapshot, never OS paths to open.
fn linked(files: &Files, test: &str, t: &Target) -> Option<()> {
    let package = files
        .get("pubspec.yaml")?
        .lines()
        .find_map(|l| l.strip_prefix("name:"))?
        .trim();
    if !name(package) {
        return None;
    }
    let mut local = test
        .lines()
        .map(str::trim)
        .filter_map(|l| l.strip_prefix("import '")?.strip_suffix("';"))
        .filter_map(|v| v.strip_prefix(&format!("package:{package}/")));
    let path = local.next()?;
    if local.next().is_some() {
        return None;
    }
    let source = format!("lib/{path}");
    let text = files.get(&source)?;
    if source == t.path {
        return Some(());
    }
    let parent = source.rsplit_once('/')?.0;
    let rel = t.path.strip_prefix(&format!("{parent}/"))?;
    text.lines()
        .any(|line| line.trim() == format!("part '{rel}';"))
        .then_some(())
}

fn witness(
    files: &Files,
    t: &Target,
    out: &Outcome,
    params: &[String],
) -> Option<(BTreeMap<String, f64>, f64)> {
    for (path, ok) in &out.cases {
        if *ok || !path.starts_with("test/") || !path.ends_with("_test.dart") {
            continue;
        }
        let test = files.get(path)?;
        if linked(files, test, t).is_none() {
            continue;
        }
        let prefix = format!("'file://<project>/{path}': Failed assertion: line ");
        for line in out
            .diagnostics
            .lines()
            .filter_map(|l| l.strip_prefix(&prefix))
        {
            let (n, rest) = line.split_once(" pos ")?;
            let (col, reason) = rest.split_once(": '")?;
            let row = test.lines().nth(n.parse::<usize>().ok()?.checked_sub(1)?)?;
            let assertion = row.trim().strip_prefix("assert(")?.strip_suffix(");")?;
            if assertion.len() > 480
                || !reason.starts_with(&format!("{assertion}':"))
                || col.parse::<usize>().ok()? != row.len() - row.trim_start().len() + 8
            {
                continue;
            }
            let Some((lhs, rhs)) = assertion.split_once("==") else {
                continue;
            };
            let Some(Expr::Call(call)) = parse_call(lhs) else {
                continue;
            };
            if !matches!(call.func.as_ref(), Expr::Path(p) if p.path.is_ident(&t.symbol))
                || call.args.len() != params.len()
            {
                continue;
            }
            let args = call.args.iter().map(scalar).collect::<Option<Vec<_>>>()?;
            let expected = scalar(&parse(rhs)?)?;
            return Some((params.iter().cloned().zip(args).collect(), expected));
        }
    }
    None
}

fn parse_call(input: &str) -> Option<Expr> {
    if !input
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b"_(),. -+\t".contains(&b))
    {
        return None;
    }
    syn::parse_str(input).ok()
}

pub(in crate::coding) fn repair(
    t: &Target,
    files: &Files,
    out: &Outcome,
    goal: &str,
) -> Option<Files> {
    let goal = goal.to_lowercase();
    if ![
        "overflow",
        "non-finite",
        "numerical stability",
        "溢出",
        "数值稳定",
        "非有限",
    ]
    .iter()
    .any(|w| goal.contains(w))
    {
        return None;
    }
    let (values, expected) = witness(files, t, out, &parameters(t)?)?;
    let body = files.get(&t.path)?.get(t.body.clone())?;
    let (original, terms) = expand(&parse(body)?, &values, 16)?;
    if original.is_finite() {
        return None;
    }
    let canonical_source = canonical(&terms);
    for candidate in variants(&terms, &values) {
        let Some((value, check)) = parse(&candidate).and_then(|e| expand(&e, &values, 16)) else {
            continue;
        };
        if value != expected || canonical(&check) != canonical_source {
            continue;
        }
        // The regrouped order may itself overflow on other finite inputs,
        // for instance when extrapolating with very large equal endpoints.
        // All operands are pure doubles, so guarded re-evaluation is safe.
        let guarded = format!("({candidate}).isFinite ? {candidate} : {}", body.trim());
        if let Some(edited) = t.replace(files, &guarded, "dart") {
            return Some(edited);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::coding::targets::index_source;

    fn example(body: &str, call: &str) -> (Files, Target, Outcome) {
        let path = "lib/units.dart";
        let source = format!("double measure(double x, double y, double gain) => {body};");
        let mut targets = Vec::new();
        index_source(path, &source, "dart", &mut targets);
        let files = Files::from([
            ("pubspec.yaml".into(), "name: sensor\n".into()),
            (path.into(), source),
            (
                "test/check_test.dart".into(),
                format!(
                    "import 'package:sensor/units.dart';\nvoid main(){{\n  assert({call});\n}}\n"
                ),
            ),
        ]);
        let out = Outcome {
            passed: 0,
            failed: 1,
            cases: vec![("test/check_test.dart".into(), false)],
            diagnostics: format!(
                "FAIL test/check_test.dart\n'file://<project>/test/check_test.dart': Failed assertion: line 3 pos 10: '{call}': is not true.\n"
            ),
        };
        (files, targets.remove(0), out)
    }
    #[test]
    fn expands_independent_overflow_without_changing_the_equation() {
        let (files, t, r) = example("(x + y) * gain", "measure(1e308,1e308,0.5)==1e308");
        let result = repair(&t, &files, &r, "Prevent overflow in scaling").unwrap();
        assert!(result[&t.path].ends_with(
            "=> (x * gain + y * gain).isFinite ? x * gain + y * gain : (x + y) * gain;"
        ));
        assert_eq!(
            files["test/check_test.dart"],
            result["test/check_test.dart"]
        );
        assert!(t.repeats_dart_body(&files, "(x + y) * gain"));
        assert!(!t.repeats_dart_body(&files, "run(); return 2;"));
        assert!(!t.repeats_dart_body(&files, "gain * x + gain * y"));
    }
    #[test]
    fn factors_and_preserves_all_signed_monomials() {
        let (files, t, r) = example("x * gain - y * gain", "measure(1e308,1e308,4.0)==0.0");
        let result = repair(&t, &files, &r, "避免溢出").unwrap();
        assert!(
            result[&t.path]
                .ends_with("=> (gain * (x - y)).isFinite ? gain * (x - y) : x * gain - y * gain;")
        );
        let vars = BTreeMap::from([("x".into(), 3.0), ("y".into(), 0.5), ("z".into(), 2.0)]);
        for body in [
            "x + y*(z-x)",
            "x*x - x*z",
            "(x+y)*(x-z)",
            "-x*(y-z) + 0.5*z",
        ] {
            let (v, terms) = expand(&parse(body).unwrap(), &vars, 16).unwrap();
            for next in variants(&terms, &vars) {
                let (other, check) = expand(&parse(&next).unwrap(), &vars, 16).unwrap();
                assert_eq!(canonical(&terms), canonical(&check));
                assert_eq!(v, other);
            }
        }
    }
    #[test]
    fn must_prove_the_specific_failed_input_and_import() {
        let (mut files, t, mut r) = example("(x + y) * gain", "measure(1e308,1e308,0.5)==1e308");
        assert!(repair(&t, &files, &r, "change a display label").is_none());
        let baseline = r.diagnostics.clone();
        for (old, new) in [
            ("line 3", "line 2"),
            ("pos 10", "pos 9"),
            ("1e308", "1e307"),
            ("check_test", "other_test"),
        ] {
            r.diagnostics = baseline.replace(old, new);
            assert!(repair(&t, &files, &r, "overflow").is_none());
        }
        r.diagnostics = baseline;
        r.cases[0].1 = true;
        assert!(repair(&t, &files, &r, "overflow").is_none());
        r.cases[0].1 = false;
        let test = files.get_mut("test/check_test.dart").unwrap();
        *test = test.replace("sensor/", "foreign/");
        assert!(repair(&t, &files, &r, "overflow").is_none());
        for bad in [
            "measure(1e308,1e308,0.5)==123",
            "measure(2,2,0.5)==2",
            "measure(f(),1e308,0.5)==1e308",
        ] {
            let (files, t, r) = example("(x + y) * gain", bad);
            assert!(repair(&t, &files, &r, "overflow").is_none());
        }
    }
    #[test]
    fn an_unchanged_repair_gets_at_most_one_feedback_round() {
        use crate::coding::{Coding, MODEL, search_with, suite};
        let (files, _, out) = example("x + y + gain", "measure(1,2,3)==0");
        let trace = Coding {
            goal: "Explain the incorrect result.".into(),
            model_sha256: MODEL.into(),
            created: Default::default(),
            suite_sha256: suite(&out).unwrap(),
            steps: vec![],
        };
        let mut advice = Vec::new();
        let (after, record, verified) = search_with(
            &files,
            "dart",
            &out,
            trace,
            std::time::Instant::now(),
            |_, t, hint| {
                assert_eq!(t.symbol, "measure");
                advice.push(hint.to_owned());
                Ok("x + y + gain".into())
            },
        )
        .unwrap();
        assert_eq!(files, after);
        assert!(verified.is_none());
        assert_eq!(advice.len(), 2);
        assert_ne!(advice[0], advice[1]);
        assert!(
            record
                .steps
                .iter()
                .all(|step| step.method == "model_echo" && step.state == "rejected")
        );
    }
    #[test]
    fn denies_effects_excess_work_and_partial_arithmetic() {
        let vars = BTreeMap::from([("x".into(), 3.0), ("y".into(), 2.0)]);
        for source in [
            "x / y",
            "x.abs()",
            "env() * x",
            "x--",
            "x+z",
            "x+0.5; exit(0)",
            "x /* ignore */ + y",
            "x * x * x * x * x * x * x",
            "(x+y)*(x+y)*(x+y)*(x+y)*(x+y)",
            "x/0.0",
        ] {
            assert!(
                parse(source)
                    .and_then(|expr| expand(&expr, &vars, 16))
                    .is_none(),
                "{source}"
            );
        }
    }
}
