//! Request one method name for an observed text-processing failure.
//! Source and argument ranges come exclusively from a verified local call.
use super::*;
use std::collections::BTreeMap;
use syn::{ExprMethodCall, FnArg, ItemFn, Lit, Pat, Type};

#[derive(Clone, Debug)]
struct Replacement {
    range: Range<usize>,
    before: String,
    after: String,
}

#[derive(Clone, Debug)]
pub(super) struct Plan {
    changes: Vec<Replacement>,
    choice: &'static str,
    first: String,
    task: String,
}

fn name(e: &Expr) -> Option<String> {
    match e {
        Expr::Path(p) if p.attrs.is_empty() && p.qself.is_none() => {
            Some(p.path.get_ident()?.to_string())
        }
        _ => None,
    }
}
fn plain(p: &Pat) -> Option<String> {
    let Pat::Ident(n) = p else { return None };
    if !n.attrs.is_empty() || n.by_ref.is_some() || n.mutability.is_some() || n.subpat.is_some() {
        return None;
    }
    Some(n.ident.to_string())
}
fn call(expr: &Expr) -> Option<&ExprMethodCall> {
    let Expr::MethodCall(m) = expr else {
        return None;
    };
    (m.attrs.is_empty() && m.turbofish.is_none()).then_some(m)
}

fn tail(block: &syn::Block) -> Option<&Expr> {
    match block.stmts.as_slice() {
        [Stmt::Expr(Expr::Return(ret), _)] => ret.expr.as_deref(),
        [Stmt::Expr(v, None)] => Some(v),
        _ => None,
    }
}

fn strings(f: &ItemFn) -> BTreeMap<String, usize> {
    f.sig
        .inputs
        .iter()
        .enumerate()
        .filter_map(|(i, arg)| {
            let FnArg::Typed(arg) = arg else { return None };
            let Type::Reference(r) = arg.ty.as_ref() else {
                return None;
            };
            if !arg.attrs.is_empty()
                || r.mutability.is_some()
                || !matches!(r.elem.as_ref(),Type::Path(p) if p.path.is_ident("str"))
            {
                return None;
            }
            Some((plain(&arg.pat)?, i))
        })
        .collect()
}

fn change(src: &str, start: usize, range: Range<usize>, after: String) -> Option<Replacement> {
    let before = src.get(range.clone())?;
    if before.contains("//") || before.contains("/*") || before.len() > 400 {
        return None;
    }
    Some(Replacement {
        range: range.start.checked_sub(start)?..range.end.checked_sub(start)?,
        before: before.into(),
        after,
    })
}

fn any(s: &str, words: &[&str]) -> bool {
    words.iter().any(|w| s.contains(w))
}

impl Plan {
    // Only substitute the adapter on a direct &str argument. A whole group
    // of matching sibling arguments must keep its type, order and arity.
    fn adapters(f: &ItemFn, src: &str, task: &str, observed: &BTreeSet<usize>) -> Option<Self> {
        if observed.is_empty()
            || !any(
                task,
                &["unicode", "字符", "码点", "标量", "code point", "utf-8"],
            )
            || !any(task, &["byte", "字节"])
            || any(
                task,
                &[
                    "grapheme",
                    "字素",
                    "禁止",
                    "不要改",
                    "保留字节",
                    "preserve byte",
                    "keep byte",
                    "must not",
                    "do not change",
                ],
            )
        {
            return None;
        }
        let Expr::Call(wrapper) = tail(&f.block)? else {
            return None;
        };
        if !matches!(&*wrapper.func, Expr::Path(_)) || wrapper.args.len() > 12 {
            return None;
        }
        let params = strings(f);
        let mut used = BTreeSet::new();
        let mut changes = Vec::new();
        let start = f.block.brace_token.span.open().byte_range().start;
        let mut first = None;
        let mut choice = None;
        for arg in &wrapper.args {
            if let Expr::Path(p) = arg {
                if p.path
                    .get_ident()
                    .is_some_and(|id| params.contains_key(&id.to_string()))
                {
                    return None;
                }
                continue;
            }
            if matches!(arg, Expr::Lit(_)) {
                continue;
            }
            let m = call(arg)?;
            let param = name(&m.receiver)?;
            let idx = *params.get(&param)?;
            if !m.args.is_empty() || !used.insert(idx) {
                return None;
            }
            let next = if m.method == "bytes" {
                "chars"
            } else if m.method == "chars" {
                "bytes"
            } else {
                return None;
            };
            if choice.replace(next).is_some_and(|old| old != next) {
                return None;
            }
            first.get_or_insert(param);
            changes.push(change(
                src,
                start,
                m.method.span().byte_range(),
                next.into(),
            )?);
        }
        if used.is_disjoint(observed) || used.len() != params.len() {
            return None;
        }
        Some(Self {
            changes,
            choice: choice?,
            first: first?,
            task: task.into(),
        })
    }

    // The closure receives one &str from split_whitespace. Reordering two
    // pure operations must return owned text even when trimming comes last.
    fn pipeline(f: &ItemFn, src: &str, task: &str, observed: &BTreeSet<usize>) -> Option<Self> {
        if !any(task, &["trim", "strip", "两端", "首尾", "边缘"])
            || !any(task, &["replace", "remove", "清除", "移除", "去掉", "去除"])
            || !any(task, &["before", "first", "先", "之前"])
            || any(task, &["do not", "never", "不要", "禁止"])
        {
            return None;
        }
        let mut node = call(tail(&f.block)?)?;
        if node.method == "filter" {
            node = call(&node.receiver)?;
        }
        if node.method != "map" || node.args.len() != 1 {
            return None;
        }
        let split = call(&node.receiver)?;
        if !matches!(
            split.method.to_string().as_str(),
            "split_whitespace" | "split_ascii_whitespace"
        ) || !split.args.is_empty()
            || !observed.contains(strings(f).get(&name(&split.receiver)?)?)
        {
            return None;
        }
        let Expr::Closure(c) = node.args.first()? else {
            return None;
        };
        if c.inputs.len() != 1 || c.asyncness.is_some() || !c.attrs.is_empty() {
            return None;
        }
        let first = plain(c.inputs.first()?)?;
        let result = match c.body.as_ref() {
            Expr::Block(b) if b.label.is_none() => tail(&b.block)?,
            e => e,
        };
        let outer = call(result)?;
        let inner = call(&outer.receiver)?;
        if outer.method != "replace"
            || outer.args.len() != 2
            || !pattern(&outer.args[0])
            || !matches!(&outer.args[1],Expr::Lit(l) if matches!(&l.lit,Lit::Str(s) if s.value().is_empty()))
            || name(&inner.receiver)? != first
            || inner.args.len() != 1
            || !pattern(&inner.args[0])
            || !matches!(
                inner.method.to_string().as_str(),
                "trim_matches" | "trim_start_matches" | "trim_end_matches"
            )
        {
            return None;
        }
        let start = f.block.brace_token.span.open().byte_range().start;
        let left = inner.method.span().byte_range().start..inner.span().byte_range().end;
        let right = outer.method.span().byte_range().start..outer.span().byte_range().end;
        let a = src.get(left.clone())?;
        let b = src.get(right.clone())?;
        let changes = vec![
            change(src, start, left, b.into())?,
            change(src, start, right, format!("{a}.to_owned()"))?,
        ];
        Some(Self {
            changes,
            choice: "replace",
            first,
            task: task.into(),
        })
    }

    fn prompt(&self) -> String {
        let question = if self.choice == "replace" {
            "For each word, replace removes all matching punctuation. trim_matches strips selected characters only at the edges. Which operation should happen FIRST? Reply with just one method name: trim_matches or replace."
        } else {
            "Choose a Rust str iterator for the requested unit of comparison. bytes yields UTF-8 bytes. chars yields Unicode scalar values. Return only the method name: bytes or chars."
        };
        format!("Requirement: {}\n{question}", self.task)
    }

    pub(super) fn retry(&self) -> String {
        if self.choice == "replace" {
            format!(
                "Task: {}\nChoose which to do first on a single word. Remove punctuation with replace or trim the ends with trim_matches? Answer only replace or trim_matches.",
                self.task
            )
        } else {
            format!(
                "Task: {}\nVariable: {}: &str. Choose the requested Rust iterator method. Answer only {}.chars() or {}.bytes().",
                self.task, self.first, self.first, self.first
            )
        }
    }

    pub(super) fn apply(&self, t: &Target, files: &Files, text: &str) -> Option<Files> {
        let choice = self.choice;
        if text != choice
            && text != format!("{choice}()")
            && !(choice != "replace" && text == format!("{}.{choice}()", self.first))
        {
            return None;
        }
        let mut body = files.get(&t.path)?.get(t.body.clone())?.to_owned();
        for op in self.changes.iter().rev() {
            if body.get(op.range.clone())? != op.before {
                return None;
            }
            body.replace_range(op.range.clone(), &op.after);
        }
        t.replace(files, &body, "rust")
    }
}

fn pattern(expr: &Expr) -> bool {
    match expr {
        Expr::Lit(l) => matches!(l.lit, Lit::Str(_) | Lit::Char(_)),
        Expr::Reference(r) if r.mutability.is_none() && r.attrs.is_empty() => {
            let Expr::Index(i) = r.expr.as_ref() else {
                return false;
            };
            matches!(&*i.index,Expr::Range(range) if range.start.is_none() && range.end.is_none())
                && name(&i.expr).is_some_and(|n| {
                    n.bytes()
                        .all(|b| b.is_ascii_uppercase() || b == b'_' || b.is_ascii_digit())
                })
        }
        _ => false,
    }
}

impl Edit {
    pub(in crate::coding) fn text_flow(
        t: &Target,
        goal: &str,
        observed: &BTreeSet<usize>,
        non_ascii: &BTreeSet<usize>,
    ) -> Option<Self> {
        let task = t.task(goal).to_lowercase();
        let source = &t.definition;
        let f = syn::parse_str::<ItemFn>(source).ok()?;
        let plan = Plan::adapters(&f, source, &task, non_ascii)
            .or_else(|| Plan::pipeline(&f, source, &task, observed))?;
        Some(Self {
            span: 0..0,
            original: plan.first.clone(),
            variables: BTreeSet::new(),
            prompt: plan.prompt(),
            focus: Focus::TextFlow(plan),
        })
    }
}

#[cfg(test)]
mod tests {
    use crate::coding::targets::{Target, plan};
    use crate::{Files, Outcome};

    const REQUIREMENT: &str = "Count Unicode characters instead of byte lengths.";
    const SCORE: &str =
        "pub fn score(x:&str,y:&str,w:Weights)->usize {dist(x.bytes(),y.bytes(),w)}";
    fn example(source: &str, actual: &str) -> (Files, Outcome) {
        let files = Files::from([
            (
                "Cargo.toml".into(),
                "[package]\nname='sample'\nversion='0.1.0'".into(),
            ),
            (
                "src/lib.rs".into(),
                "mod math;mod other;pub use math::*;".into(),
            ),
            (
                "src/math.rs".into(),
                "mod ops;pub use self::ops::{score as count};".into(),
            ),
            (
                "src/math/ops.rs".into(),
                format!("pub struct Weights;impl Weights{{pub fn new()->Self{{Self}}}}\n{source}"),
            ),
            ("src/other.rs".into(), source.into()),
            (
                "tests/words.rs".into(),
                format!("#[test] fn length(){{\n    assert_eq!({actual},1);\n}}"),
            ),
        ]);
        let outcome=Outcome{passed:0,failed:1,cases:vec![("tests/words.rs::length".into(),false)],
            diagnostics:"thread 'length' panicked at tests/words.rs:2:5:\nassertion `left == right` failed\n  left: 3\n right: 1".into()};
        (files, outcome)
    }
    fn edits(f: &Files, g: &str, r: &Outcome) -> Vec<Target> {
        plan(f, "rust", g, r)
            .unwrap()
            .into_iter()
            .filter(|t| t.expression.is_some())
            .collect()
    }
    #[test]
    fn failed_outer_call_beats_nested_builder_across_public_exports() {
        let (files, r) = example(SCORE, r#"sample::count("","字",Weights::new())"#);
        let all = plan(&files, "rust", REQUIREMENT, &r).unwrap();
        assert_eq!(all[0].path, "src/math/ops.rs");
        assert_eq!(all[0].symbol, "score");
        let matched = edits(&files, REQUIREMENT, &r);
        assert_eq!(matched.len(), 1);
        let t = &matched[0];
        let op = t.expression.as_ref().unwrap();
        for rejected in [
            "bytes",
            "chars;exit(1)",
            "z.chars()",
            "x.chars().count()",
            "chars(x)",
            "chars().rev()",
        ] {
            assert!(op.replace(t, &files, rejected).is_none());
        }
        let next = op.replace(t, &files, "chars").unwrap();
        assert!(next[&t.path].ends_with("dist(x.chars(),y.chars(),w)}"));
        assert_eq!(next["src/other.rs"], SCORE);
        assert_eq!(next["tests/words.rs"], files["tests/words.rs"]);
    }
    #[test]
    fn no_text_plan_for_foreign_shadowed_or_unobserved_calls() {
        for expr in [
            r#"foreign::count("文","",Weights::new())"#,
            r#"sample::count("ascii","",Weights::new())"#,
            r#"other(sample::count("文","",Weights::new()))"#,
        ] {
            let (f, r) = example(SCORE, expr);
            assert!(edits(&f, REQUIREMENT, &r).is_empty());
        }
        let (mut f, mut r) = example(SCORE, r#"sample::count("文","",Weights::new())"#);
        assert!(edits(&f, "Keep bytes unchanged for Unicode strings", &r).is_empty());
        r.diagnostics = r.diagnostics.replace(":2:5:", ":2:8:");
        assert!(edits(&f, REQUIREMENT, &r).is_empty());
        r.diagnostics = r.diagnostics.replace(":2:8:", ":2:5:");
        f.insert(
            "src/other.rs".into(),
            "pub fn count(s:&str)->u32 {0}".into(),
        );
        f.get_mut("src/lib.rs")
            .unwrap()
            .push_str("pub use other::*;");
        assert!(edits(&f, REQUIREMENT, &r).is_empty());
    }
    #[test]
    fn swap_is_limited_to_a_pure_word_chain() {
        let task = "Remove punctuation before trimming the edges.";
        let code = r#"pub fn score(s:&str)->impl Iterator<Item=String>+'_ {
            s.split_whitespace().map(|term| term.trim_matches('-').replace(',', ""))
        }"#;
        let call = r#"sample::count(",-a-,").collect::<Vec<_>>()"#;
        let (files, r) = example(code, call);
        let items = edits(&files, task, &r);
        assert_eq!(items.len(), 1);
        let t = &items[0];
        let e = t.expression.as_ref().unwrap();
        assert!(e.replace(t, &files, "replace(untrusted,\"\")").is_none());
        let next = e.replace(t, &files, "replace").unwrap();
        assert!(next[&t.path].contains(r#"term.replace(',', "").trim_matches('-').to_owned()"#));
        for edit in [
            code.replace("'-'", "predicate()"),
            code.replace("term.trim", "other.trim"),
            code.replace("split_whitespace", "external"),
            code.replace("\"\"", "\"!\""),
        ] {
            let (files, r) = example(&edit, call);
            assert!(edits(&files, task, &r).is_empty());
        }
    }
}
