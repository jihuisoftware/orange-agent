//! Focus a machine-reported unsigned overflow on its exact expression.
//! The model only selects a method. It cannot supply either operand.
use super::*;
use crate::coding::Outcome;

#[derive(Clone, Debug)]
pub(super) struct Arithmetic {
    method: &'static str,
    replacement: String,
}

impl Arithmetic {
    pub(super) fn accepts(&self, reply: &str) -> Option<&str> {
        let selection = syn::parse_str::<Expr>(reply).ok()?;
        let selected = match selection {
            Expr::Path(e) => e.attrs.is_empty() && e.path.is_ident(self.method),
            Expr::MethodCall(e) => {
                e.method == self.method
                    && e.attrs.is_empty()
                    && e.turbofish.is_none()
                    && e.args.len() == 1
                    && matches!(&*e.receiver,Expr::Path(x) if x.attrs.is_empty() && x.path.is_ident("left"))
                    && matches!(e.args.first(),Some(Expr::Path(x)) if x.attrs.is_empty() && x.path.is_ident("right"))
            }
            _ => false,
        };
        selected.then_some(self.replacement.as_str())
    }
}

struct Site {
    span: Range<usize>,
    method: &'static str,
    op: &'static str,
    left: Range<usize>,
    right: Range<usize>,
}

struct Products<'s> {
    file: &'s str,
    path: &'s str,
    start: usize,
    failures: &'s Outcome,
    hits: Vec<Site>,
}

impl<'a> Visit<'a> for Products<'_> {
    fn visit_item(&mut self, _: &'a syn::Item) {}
    fn visit_expr_closure(&mut self, _: &'a syn::ExprClosure) {}
    fn visit_expr_async(&mut self, _: &'a syn::ExprAsync) {}
    fn visit_expr_binary(&mut self, e: &'a syn::ExprBinary) {
        syn::visit::visit_expr_binary(self, e);
        let (word, method, op) = match e.op {
            syn::BinOp::Mul(_) => ("multiply", "saturating_mul", "*"),
            syn::BinOp::Add(_) => ("add", "saturating_add", "+"),
            _ => return,
        };
        let span = e.span().byte_range();
        let Some(prefix) = self.file.get(..self.start + span.start) else {
            return;
        };
        let row = prefix.bytes().filter(|b| *b == b'\n').count() + 1;
        let col = prefix.rsplit('\n').next().unwrap_or("").chars().count() + 1;
        let suffix = format!(" panicked at {}:{row}:{col}:", self.path);
        let message = format!("attempt to {word} with overflow");
        let mut lines = self.failures.diagnostics.lines().peekable();
        while let Some(line) = lines.next() {
            let Some((name, tail)) = line
                .strip_prefix("thread '")
                .and_then(|s| s.split_once('\''))
            else {
                continue;
            };
            if !tail.ends_with(&suffix) || lines.peek() != Some(&message.as_str()) {
                continue;
            }
            let Some(pid) = tail.strip_suffix(&suffix) else {
                continue;
            };
            if !pid.is_empty()
                && !pid
                    .strip_prefix(" (")
                    .and_then(|s| s.strip_suffix(')'))
                    .is_some_and(|s| s.parse::<u64>().is_ok())
            {
                continue;
            }
            if !self
                .failures
                .cases
                .iter()
                .any(|(id, ok)| !ok && id.split_once("::").is_some_and(|(_, case)| case == name))
            {
                continue;
            }
            self.hits.push(Site {
                span,
                method,
                op,
                left: e.left.span().byte_range(),
                right: e.right.span().byte_range(),
            });
            break;
        }
    }
}

impl Edit {
    pub(in crate::coding) fn arithmetic(
        t: &Target,
        file: &str,
        observed: &Outcome,
        goal: &str,
    ) -> Option<Self> {
        let task = t.task(goal);
        let lower = task.to_ascii_lowercase();
        if !literals::bound_requested(&task)
            || [
                "not saturat",
                "avoid saturat",
                "reject overflow",
                "return an error",
                "return none",
                "wrapping arithmetic",
                "不饱和",
                "不封顶",
                "保持报错",
                "拒绝超限",
            ]
            .iter()
            .any(|word| lower.contains(word))
            || !observed.diagnostics.contains("with overflow")
        {
            return None;
        }
        let mut widths = ["u8", "u16", "u32", "u64", "u128", "usize"]
            .into_iter()
            .filter(|ty| {
                task.match_indices(&format!("{ty}::MAX"))
                    .any(|(pos, text)| {
                        let part = |c: char| c.is_ascii_alphanumeric() || c == '_';
                        !task[..pos].ends_with(part) && !task[pos + text.len()..].starts_with(part)
                    })
            });
        let ty = widths.next()?;
        if widths.next().is_some() {
            return None;
        }
        let body = file.get(t.body.clone())?;
        let block = syn::parse_str::<syn::Block>(body).ok()?;
        let mut finder = Products {
            file,
            path: &t.path,
            start: t.body.start,
            failures: observed,
            hits: vec![],
        };
        finder.visit_block(&block);
        if finder.hits.len() != 1 {
            return None;
        }
        let Site {
            span,
            method,
            op,
            left: a,
            right: b,
        } = finder.hits.pop()?;
        let original = body.get(span.clone())?;
        if original.contains(['\r', '\n', '/', '#', '!'])
            || original.len() > 200
            || body.get(a.end..b.start)?.trim() != op
        {
            return None;
        }
        let left = body.get(a)?;
        let right = body.get(b)?;
        let replacement = format!("::core::primitive::{ty}::{method}({left}, {right})");
        Some(Self {
            span,
            original: original.into(),
            variables: BTreeSet::new(),
            focus: Focus::Arithmetic(Arithmetic {
                method,
                replacement,
            }),
            prompt: format!(
                "Variables: left: {ty}, right: {ty}\nTask: avoid overflow. Choose the correct method from saturating_add, saturating_sub, saturating_mul. Use left and right. Return only one expression of the form left.method(right).\nOriginal expression: left {op} right\nCorrected expression:"
            ),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::coding::targets::index_source;
    #[test]
    fn distinguish_sum_from_product_and_skip_ambiguous_chains() {
        let outcome = Outcome {
            passed: 1,
            failed: 1,
            cases: vec![("tests/input.rs::large".into(), false)],
            diagnostics: "thread 'large' panicked at src/lib.rs:2:5:\nattempt to add with overflow"
                .into(),
        };
        for (sum, allowed) in [("x + y", true), ("x * y", false), ("x + y + y", false)] {
            let src = format!("fn sum(x:u32,y:u32)->u32{{\n    {sum}\n}}");
            let mut items = vec![];
            index_source("src/lib.rs", &src, "rust", &mut items);
            let goal = "Saturate at u32::MAX";
            let found = Edit::arithmetic(&items[0], &src, &outcome, goal);
            assert_eq!(found.is_some(), allowed);
            if let Some(edit) = found {
                let t = &items[0];
                let files = Files::from([(t.path.clone(), src.clone())]);
                assert!(edit.replace(t, &files, "saturating_mul").is_none());
                let changed = edit
                    .replace(t, &files, "left.saturating_add(right)")
                    .unwrap();
                assert_eq!(
                    changed[&t.path],
                    src.replace(sum, "::core::primitive::u32::saturating_add(x, y)")
                );
            }
        }
    }

    #[test]
    fn require_exact_failure_site_type_and_operands() {
        let src =
            "// measured\nfn count(a:&str,b:u64)->Result<u64,E>{\n    Ok(u64::from_str(a)? * b)\n}";
        let mut items = vec![];
        index_source("src/lib.rs", src, "rust", &mut items);
        let t = &items[0];
        let files = Files::from([(t.path.clone(), src.to_string())]);
        let msg =
            "thread 'large' (3) panicked at src/lib.rs:3:8:\nattempt to multiply with overflow";
        let task = "乘积溢出时饱和到 u64::MAX";
        let at = |diagnostics: &str, goal: &str| {
            Edit::arithmetic(
                t,
                src,
                &Outcome {
                    passed: 0,
                    failed: 1,
                    diagnostics: diagnostics.into(),
                    cases: vec![("unittests src/lib.rs::large".into(), false)],
                },
                goal,
            )
        };
        let edit = at(msg, task).unwrap();
        let answer = edit
            .replace(t, &files, "left.saturating_mul(right)")
            .unwrap();
        assert_eq!(
            answer[&t.path],
            src.replace(
                "u64::from_str(a)? * b",
                "::core::primitive::u64::saturating_mul(u64::from_str(a)?, b)"
            )
        );
        for text in [
            "left.wrapping_mul(right)",
            "right.saturating_mul(left)",
            "left.saturating_mul(100)",
            "saturating_add",
            "saturating_mul; panic!()",
        ] {
            assert!(edit.replace(t, &files, text).is_none());
        }
        for goal in [
            "do not saturate at u64::MAX",
            "u64::MAX",
            "饱和到 u64::MAX 或 u32::MAX",
            "cap to my_u64::MAX",
        ] {
            assert!(at(msg, goal).is_none());
        }
        for (a, b) in [
            ("large", "other"),
            ("3:8", "3:9"),
            ("lib.rs", "other.rs"),
            ("multiply", "add"),
        ] {
            assert!(at(&msg.replace(a, b), task).is_none());
        }
    }
}
