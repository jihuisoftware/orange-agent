//! Restrict edits to one parser input, a literal comparison or the slice
//! used by a byte parser. Numeric conversions retain the original buffer
//! for other branches, including diagnostic offsets.
use super::*;
use syn::{BinOp, FnArg, ItemFn, Lit, Pat, ReturnType, Type};

#[derive(Clone, Debug)]
pub(super) struct Input {
    variable: String,
    site: Site,
}

#[derive(Clone, Debug)]
enum Site {
    Literal(String, Range<usize>),
    Number(String, Range<usize>),
    ByteGuard,
}

// Match explicit primitive conversions only. The input must be exactly the
// immutable function argument and have a single eligible conversion site.
struct Conversions<'a> {
    input: &'a syn::Ident,
    shadowed: bool,
    found: Vec<(String, Range<usize>)>,
}
impl Conversions<'_> {
    fn record(&mut self, receiver: &Expr, ty: &syn::Ident) {
        if matches!(receiver,Expr::Path(p) if p.attrs.is_empty() && p.qself.is_none() && p.path.is_ident(self.input))
        {
            self.found
                .push((ty.to_string(), receiver.span().byte_range()));
        }
    }
}
impl<'a> Visit<'a> for Conversions<'_> {
    fn visit_item(&mut self, _: &'a syn::Item) {}
    fn visit_expr_closure(&mut self, _: &'a syn::ExprClosure) {}
    fn visit_expr_async(&mut self, _: &'a syn::ExprAsync) {}
    fn visit_arm(&mut self, arm: &'a syn::Arm) {
        // An arm's bindings cannot shadow the scrutinee or its siblings.
        // Keep any ambiguity that affects an actual conversion in this arm.
        let outer = self.shadowed;
        let start = self.found.len();
        syn::visit::visit_arm(self, arm);
        if self.found.len() == start {
            self.shadowed = outer;
        }
    }
    fn visit_pat_ident(&mut self, p: &'a syn::PatIdent) {
        self.shadowed |= p.ident == *self.input;
        syn::visit::visit_pat_ident(self, p)
    }
    fn visit_expr_method_call(&mut self, call: &'a syn::ExprMethodCall) {
        if call.method == "parse"
            && call.args.is_empty()
            && call.attrs.is_empty()
            && let Some(params) = &call.turbofish
            && params.args.len() == 1
            && let Some(syn::GenericArgument::Type(Type::Path(p))) = params.args.first()
            && p.qself.is_none()
            && let Some(ty) = p.path.get_ident()
        {
            self.record(&call.receiver, ty);
        }
        syn::visit::visit_expr_method_call(self, call)
    }
    fn visit_expr_call(&mut self, call: &'a syn::ExprCall) {
        if call.args.len() == 1
            && call.attrs.is_empty()
            && let Expr::Path(p) = &*call.func
            && p.qself.is_none()
            && p.path.leading_colon.is_none()
            && p.path.segments.len() == 2
            && p.path.segments.iter().all(|v| v.arguments.is_empty())
            && p.path.segments[1].ident == "from_str"
        {
            self.record(&call.args[0], &p.path.segments[0].ident);
        }
        syn::visit::visit_expr_call(self, call)
    }
}

fn fits(ty: &str, value: &str) -> bool {
    macro_rules! integers {
        ($($n:ty),+) => {
            match ty {
                $(stringify!($n)=>value.parse::<$n>().is_ok(),)+
                "f32"=>value.parse::<f32>().is_ok_and(f32::is_finite),
                "f64"=>value.parse::<f64>().is_ok_and(f64::is_finite),
                _=>false,
            }
        }
    }
    integers!(
        u8, u16, u32, u64, u128, usize, i8, i16, i32, i64, i128, isize
    )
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
        crate::coding::intent::parser_hint(goal),
        Some(crate::coding::intent::Trim::Both)
    ) {
        return true;
    }
    ["首尾", "两端", "前后", "头尾"]
        .iter()
        .any(|s| goal.contains(s))
        && (goal.contains("空白") || goal.contains("空格"))
        && ["应与原值等价", "允许", "兼容", "容忍", "接受"]
            .iter()
            .any(|s| goal.contains(s))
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
            || !matches!(ty.as_ref(),Type::Path(p) if matches!(p.path.segments.last()?.ident.to_string().as_str(),"Result"|"Option"))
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
        let mut conversions = Conversions {
            input: &p.ident,
            shadowed: false,
            found: Vec::new(),
        };
        conversions.visit_block(&f.block);
        if conversions.shadowed || conversions.found.len() > 1 {
            return None;
        }
        if let Some((ty, span)) = conversions.found.pop() {
            if !fits(&ty, "0") {
                return None;
            }
            let start = f.block.brace_token.span.open().byte_range().start;
            return Some(Self {
                variable,
                site: Site::Number(
                    ty,
                    span.start.checked_sub(start)?..span.end.checked_sub(start)?,
                ),
            });
        }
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
                site: Site::Literal(
                    lit.value(),
                    range.start.checked_sub(start)?..range.end.checked_sub(start)?,
                ),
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
            site: Site::ByteGuard,
        })
    }

    fn render(&self, body: &str) -> Option<String> {
        let name = &self.variable;
        let mut out = body.to_owned();
        if let Site::Literal(_, span) | Site::Number(_, span) = &self.site {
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
        match &input.site {
            Site::Literal(value, _) if samples.len() != 1 || !samples.contains(value) => {
                return None;
            }
            Site::Number(ty, _) if !samples.iter().all(|s| fits(ty, s)) => return None,
            _ => (),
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
    fn unit(declaration: &str, nested: bool) -> (Files, Outcome) {
        let (mut files, mut out) = fixture(declaration);
        files.remove("tests/input.rs");
        let module = if nested { "unit::checks" } else { "unit" };
        let (open, close) = if nested {
            ("#[cfg(test)] mod checks { use super::*;", "}")
        } else {
            ("", "")
        };
        files.insert("src/unit.rs".into(),format!("{declaration}\n{open} #[test] fn pasted() {{\n    assert_eq!(read(\" 42 \"), Some(42));\n}}{close}"));
        out.cases = vec![(format!("unittests src/lib.rs::{module}::pasted"), false)];
        out.diagnostics = format!(
            "thread '{module}::pasted' (9) panicked at src/unit.rs:3:5:\nassertion `left == right` failed\n  left: None\n right: Some(42)"
        );
        (files, out)
    }

    #[test]
    fn both_inline_and_module_tests_select_only_the_number_receiver() {
        for (code, needle) in [
            (
                "fn read(v:&str)->Option<u32>{if let Ok(n)=v.parse::<u32>(){return Some(n)}fallback(v)}",
                "v.parse",
            ),
            (
                "fn read(v:&str)->Option<u8>{v.parse::<u8>().ok().filter(|x|*x>0)}",
                "v.parse",
            ),
            (
                "fn read(v:&str)->Option<usize>{usize::from_str(v).ok()}",
                "_str(v)",
            ),
        ] {
            for nested in [true, false] {
                let (files, r) = unit(code, nested);
                let list = all(
                    &files,
                    "rust",
                    "Trim leading and trailing whitespace before parsing integers.",
                    &r,
                )
                .unwrap();
                let focused: Vec<_> = list.iter().filter(|t| t.expression.is_some()).collect();
                assert_eq!(focused.len(), 1);
                let t = focused[0];
                assert_eq!(t.path, "src/unit.rs");
                let e = t.expression.as_ref().unwrap();
                assert!(e.replace(t, &files, "v.trim().parse()").is_none());
                let edited = e.replace(t, &files, "v.trim()").unwrap();
                let change = if needle == "v.parse" {
                    "v.trim().parse"
                } else {
                    "_str(v.trim())"
                };
                assert_eq!(
                    edited["src/unit.rs"],
                    files["src/unit.rs"].replacen(needle, change, 1)
                );
                assert_eq!(edited["src/ignored.rs"], code);
            }
        }
    }

    #[test]
    fn conversion_in_match_input_is_outside_arm_bindings() {
        let code = "fn read(v:&str)->Option<u32>{ match v.parse::<u32>() { Ok(0)=>None, Ok(v)=>Some(v), Err(_)=>fallback(v) } }";
        let (files, observation) = unit(code, false);
        for verb in ["Allow", "Accept", "Tolerate"] {
            for noun in ["whitespace", "spaces"] {
                let goal = format!("{verb} surrounding {noun}. Preserve zero validation.");
                let candidates = all(&files, "rust", &goal, &observation).unwrap();
                let t = candidates.iter().find(|t| t.expression.is_some()).unwrap();
                let changed = t
                    .expression
                    .as_ref()
                    .unwrap()
                    .replace(t, &files, "v.trim()")
                    .unwrap();
                assert_eq!(
                    changed["src/unit.rs"],
                    files["src/unit.rs"].replacen("v.parse", "v.trim().parse", 1)
                );
            }
        }
        for goal in [
            "Disallow surrounding whitespace",
            "Never allow surrounding spaces",
            "Allow surrounding spaces after splitting",
            "Allow surrounding whitespace but preserve leading spaces",
            "Accept surrounding spaces. Trim trailing whitespace only.",
        ] {
            assert!(!super::requested(goal), "{goal}");
        }
    }

    #[test]
    fn ambiguous_receiver_shadow_and_non_numeric_values_are_not_focused() {
        for body in [
            "let v = other(); v.parse::<u32>().ok()",
            "match other() { Some(v) => v.parse::<u32>().ok(), None=>None }",
            "match other() { Some(v) if v.parse::<u32>().is_ok()=>Some(1), _=>None }",
            "match other() { Some(v) => v.parse::<u32>().ok(), None=>v.parse::<u32>().ok() }",
            "let _=v.parse::<u8>(); v.parse::<u32>().ok()",
            "let later=||v.parse::<u32>(); later().ok()",
            "other(v).parse::<u32>().ok()",
            "v.parse::<Custom>().ok()",
        ] {
            let (f, o) = unit(&format!("fn read(v:&str)->Option<u32>{{{body}}}"), true);
            assert!(
                all(&f, "rust", TASK, &o)
                    .unwrap()
                    .iter()
                    .all(|t| t.expression.is_none())
            );
        }
        let code = "fn read(v:&str)->Option<u8>{v.parse::<u8>().ok()}";
        for (from, to) in [
            (" 42 ", " 256 "),
            (" 42 ", " 4 2 "),
            ("use super::*;", "use other::*;"),
            ("use super::*;", "fn read(x:&str)->Option<u8>{None}"),
            ("Some(42)", "None"),
        ] {
            let (mut f, o) = unit(code, true);
            let source = f.get_mut("src/unit.rs").unwrap();
            *source = source.replace(from, to);
            assert!(
                all(&f, "rust", TASK, &o)
                    .unwrap()
                    .iter()
                    .all(|t| t.expression.is_none()),
                "{to}"
            );
        }
        let (f, mut o) = unit(code, true);
        o.cases[0].0 = "unittests src/lib.rs::ignored::checks::pasted".into();
        assert!(
            all(&f, "rust", TASK, &o)
                .unwrap()
                .iter()
                .all(|t| t.expression.is_none())
        );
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
