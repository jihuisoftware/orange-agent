//! Closed edits for parsers with an early literal case or a byte-length
//! precondition. A literal case retains the original buffer for diagnostics.
use super::*;
use syn::{BinOp, FnArg, ItemFn, Lit, Pat, ReturnType, Type};

#[derive(Clone, Debug)]
pub(super) struct Input {
    variable: String,
    case: Option<(String, Range<usize>)>,
}

fn requested(goal: &str) -> bool {
    let lower = goal.to_ascii_lowercase();
    if [
        "不应",
        "不允许",
        "不要",
        "禁止",
        "不能",
        "不可",
        "不得",
        "保留首尾",
        "保留前后",
        "保留两端",
        "内部空白",
        "每个字段",
        "拆分后",
        "解码后",
        "don't",
        "never",
        "do not",
        "must not",
        "preserve surrounding",
    ]
    .iter()
    .any(|v| lower.contains(v))
    {
        return false;
    }
    if matches!(
        crate::coding::intent::split_hint(goal),
        Some(crate::coding::intent::Trim::Both)
    ) {
        return true;
    }
    (["首尾", "两端", "前后", "头尾"]
        .iter()
        .any(|s| goal.contains(s))
        && (goal.contains("空白") || goal.contains("空格"))
        && ["应与原值等价", "允许", "兼容", "容忍", "接受"]
            .iter()
            .any(|s| goal.contains(s)))
        || [
            "accept surrounding whitespace",
            "allow surrounding spaces",
            "tolerate surrounding whitespace",
        ]
        .iter()
        .any(|s| lower.contains(s))
}

fn method_of(e: &Expr, variable: &str, name: &str) -> bool {
    matches!(e,Expr::MethodCall(m) if m.attrs.is_empty() && m.method==name && m.args.is_empty()
        && m.turbofish.is_none() && matches!(m.receiver.as_ref(),Expr::Path(p) if p.path.is_ident(variable)))
}

impl Input {
    fn parse(target: &Target) -> Option<Self> {
        let f = syn::parse_str::<ItemFn>(&target.definition).ok()?;
        let ReturnType::Type(_, ty) = &f.sig.output else {
            return None;
        };
        if f.sig.inputs.len() != 1
            || !f.sig.generics.params.is_empty()
            || !matches!(ty.as_ref(),Type::Path(p) if p.path.segments.last()?.ident=="Result")
        {
            return None;
        }
        let FnArg::Typed(arg) = f.sig.inputs.first()? else {
            return None;
        };
        let Pat::Ident(p) = arg.pat.as_ref() else {
            return None;
        };
        let Type::Reference(ty) = arg.ty.as_ref() else {
            return None;
        };
        if ty.mutability.is_some()
            || !matches!(ty.elem.as_ref(),Type::Path(path) if path.path.is_ident("str"))
            || !arg.attrs.is_empty()
            || p.by_ref.is_some()
            || p.mutability.is_some()
            || p.subpat.is_some()
            || p.ident.to_string().starts_with("r#")
        {
            return None;
        }
        let variable = p.ident.to_string();
        let Stmt::Expr(Expr::If(branch), _) = f.block.stmts.first()? else {
            return None;
        };
        let Expr::Binary(condition) = branch.cond.as_ref() else {
            return None;
        };
        if branch.else_branch.is_some() || !branch.attrs.is_empty() || !condition.attrs.is_empty() {
            return None;
        }
        let [Stmt::Expr(Expr::Return(ret), _)] = branch.then_branch.stmts.as_slice() else {
            return None;
        };
        let Expr::Call(result) = ret.expr.as_deref()? else {
            return None;
        };
        let Expr::Path(kind) = result.func.as_ref() else {
            return None;
        };
        if kind.path.is_ident("Ok") && matches!(condition.op, BinOp::Eq(_)) {
            let Expr::Path(value) = condition.left.as_ref() else {
                return None;
            };
            let Expr::Lit(expected) = condition.right.as_ref() else {
                return None;
            };
            let Lit::Str(lit) = &expected.lit else {
                return None;
            };
            if !value.path.is_ident(&variable) || !value.attrs.is_empty() || lit.value().is_empty()
            {
                return None;
            }
            let start = f.block.brace_token.span.open().byte_range().start;
            let range = value.span().byte_range();
            return Some(Self {
                variable,
                case: Some((
                    lit.value(),
                    range.start.checked_sub(start)?..range.end.checked_sub(start)?,
                )),
            });
        }
        // All positional reads have to agree on a single slice. Only admit
        // this form for a length guard immediately followed by byte parsing.
        if !kind.path.is_ident("Err")
            || !matches!(condition.op, BinOp::Lt(_) | BinOp::Le(_) | BinOp::Ne(_))
            || !method_of(&condition.left, &variable, "len")
        {
            return None;
        }
        let Stmt::Local(bytes) = f.block.stmts.get(1)? else {
            return None;
        };
        if !method_of(&bytes.init.as_ref()?.expr, &variable, "as_bytes") {
            return None;
        }
        Some(Self {
            variable,
            case: None,
        })
    }

    fn render(&self, body: &str) -> Option<String> {
        let name = &self.variable;
        let mut out = body.to_owned();
        if let Some((_, span)) = &self.case {
            if body.get(span.clone())? != name {
                return None;
            }
            out.replace_range(span.clone(), &format!("{name}.trim()"));
        } else {
            let rest = body.strip_prefix('{')?;
            let space = &rest[..rest.len() - rest.trim_start().len()];
            out.insert_str(1, &format!("{space}let {name} = {name}.trim();"));
        }
        Some(out)
    }
    pub(super) fn replace(&self, t: &Target, files: &Files, answer: &str) -> Option<Files> {
        let expr = syn::parse_str::<Expr>(answer).ok()?;
        if !method_of(&expr, &self.variable, "trim")
            && !matches!(expr,Expr::Path(p) if p.attrs.is_empty() && p.path.is_ident("trim"))
        {
            return None;
        }
        let body = files.get(&t.path)?.get(t.body.clone())?;
        t.replace(files, &self.render(body)?, "rust")
    }
}

// Rebuild and compare the exact approved transformation when checking a
// long body. The model never supplies an arbitrary replacement or range.
pub(in crate::coding) fn authorized(t: &Target, old: &str, new: &str) -> bool {
    Input::parse(t).and_then(|e| e.render(old)).as_deref() == Some(new)
}

impl Edit {
    pub(in crate::coding) fn normalizes_input(&self) -> bool {
        matches!(self.focus, Focus::Normalize(_))
    }

    pub(in crate::coding) fn padded_input(
        target: &Target,
        goal: &str,
        samples: &BTreeSet<String>,
    ) -> Option<Self> {
        if samples.is_empty() || !requested(&target.task(goal)) {
            return None;
        }
        let input = Input::parse(target)?;
        if let Some((value, _)) = &input.case
            && (samples.len() != 1 || !samples.contains(value))
        {
            return None;
        }
        let var = &input.variable;
        let prompt = format!(
            "Variable: {var}: &str\nRequired type: &str\nTask: remove whitespace from both ends of the input, preserving interior whitespace. Select the correct Rust method from trim_start, trim_end, trim. Return only the expression using {var}.\nOriginal expression: {var}\nCorrected expression:"
        );
        Some(Self {
            span: 0..0,
            original: var.clone(),
            variables: BTreeSet::new(),
            prompt,
            focus: Focus::Normalize(input),
        })
    }
}

#[cfg(test)]
mod tests {
    use crate::{
        Files, Outcome,
        coding::targets::{all, body_changes_only},
    };

    const TASK: &str = "Accept surrounding whitespace. Preserve internal spaces.";
    const LOG: &str = "thread 'edge' (35) panicked at tests/input.rs:2:5:\nassertion `left == right` failed\n  left: Err(NotFound)\n right: Ok(3)";
    fn fixture(src: &str) -> (Files, Outcome) {
        let files = Files::from([
            (
                "Cargo.toml".into(),
                "[package]\nname='labels'\nversion='1.0.0'".into(),
            ),
            (
                "src/lib.rs".into(),
                "mod unit; mod ignored; pub use self::unit::{read as parse};".into(),
            ),
            ("src/unit.rs".into(), src.into()),
            ("src/ignored.rs".into(), src.into()),
            (
                "tests/input.rs".into(),
                "#[test] fn edge(){\n    assert_eq!(labels::parse(\" N \"),Ok(3));\n}".into(),
            ),
        ]);
        let out = Outcome {
            passed: 0,
            failed: 1,
            cases: vec![("tests/input.rs::edge".into(), false)],
            diagnostics: LOG.into(),
        };
        (files, out)
    }
    const EXACT: &str =
        "pub fn read(key:&str)->Result<i32,()> {if key==\"N\" {return Ok(3)} Err(())}";
    #[test]
    fn literal_case_is_local_and_bound_to_provenance() {
        let (files, out) = fixture(EXACT);
        let plan = all(&files, "rust", TASK, &out).unwrap();
        let focused: Vec<_> = plan.iter().filter(|t| t.expression.is_some()).collect();
        assert_eq!(focused.len(), 1);
        let t = focused[0];
        assert_eq!(t.path, "src/unit.rs");
        let edit = t.expression.as_ref().unwrap();
        for invalid in [
            "other.trim()",
            "key.trim_end()",
            "key.trim_start()",
            "key.trim().to_string()",
            "key.trim(); exit(0)",
            "trim(\u{22}N\u{22})",
        ] {
            assert!(edit.replace(t, &files, invalid).is_none());
        }
        let after = edit.replace(t, &files, "key.trim()").unwrap();
        assert_eq!(
            after["src/unit.rs"],
            EXACT.replace("if key==", "if key.trim()==")
        );
        assert_eq!(after["src/ignored.rs"], EXACT);
    }
    #[test]
    fn no_focus_without_the_observed_edge() {
        for (old, new) in [
            (" N ", "N"),
            (" N ", " Y "),
            ("labels::parse", "foreign::parse"),
            ("Ok(3)", "Err(())"),
            ("    assert", "   assert"),
        ] {
            let (mut files, out) = fixture(EXACT);
            let test = files.get_mut("tests/input.rs").unwrap();
            *test = test.replace(old, new);
            assert!(
                all(&files, "rust", TASK, &out)
                    .unwrap()
                    .iter()
                    .all(|t| t.expression.is_none()),
                "{new}"
            );
        }
        let (files, out) = fixture(EXACT);
        for task in [
            "Explain whitespace",
            "Do not trim surrounding whitespace",
            "保留首尾空白",
            "Trim trailing whitespace only.",
        ] {
            assert!(
                all(&files, "rust", task, &out)
                    .unwrap()
                    .iter()
                    .all(|t| t.expression.is_none())
            );
        }
    }
    #[test]
    fn large_byte_parser_accepts_only_the_normalization() {
        let src = format!(
            "pub fn read(item:&str)->Result<u8,()> {{\n    if item.len()<1 {{return Err(())}}\n    let bytes=item.as_bytes();\n    // {}\n    Ok(bytes[0])\n}}",
            "x".repeat(2100)
        );
        let (files, out) = fixture(&src);
        let plan = all(&files, "rust", "去除首尾空白", &out).unwrap();
        assert_eq!(plan.len(), 1);
        let t = &plan[0];
        let edit = t.expression.as_ref().unwrap();
        assert!(edit.prompt.len() < 350);
        let next = edit.replace(t, &files, "item.trim()").unwrap();
        let after = &next[&t.path];
        assert_eq!(
            *after,
            src.replace("    if item", "    let item = item.trim();\n    if item")
        );
        assert!(!body_changes_only(
            &t.path,
            &src,
            &after.replace("Ok(bytes[0])", "Ok(3)"),
            "rust",
            |_| true
        ));
    }
}
