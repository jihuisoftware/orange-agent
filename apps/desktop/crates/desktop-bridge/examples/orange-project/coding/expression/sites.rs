//! Evidence-directed changes to related Rust expressions. Neither a diagnostic
//! nor a model answer ever chooses a file, offset, macro, or replacement body.
use super::*;
use syn::{BinOp, FnArg, ItemFn, Pat, Type, visit};

#[derive(Clone, Debug, Eq, PartialEq, Ord, PartialOrd)]
enum Kind {
    Add(String),   // the same unsigned bound on the right
    Field(String), // the same optional formatting pattern
}

#[derive(Clone, Debug)]
struct Site {
    range: Range<usize>,
    original: String,
    input: String,
}

#[derive(Clone, Debug)]
pub(super) struct Group {
    kind: Kind,
    sites: Vec<Site>,
}

#[derive(Default)]
struct Index {
    numbers: BTreeSet<String>,
    strings: BTreeSet<String>,
    shadowed: BTreeSet<String>,
    found: std::collections::BTreeMap<Kind, Vec<Site>>,
}

fn ident(e: &Expr) -> Option<String> {
    let Expr::Path(p) = e else { return None };
    (p.qself.is_none() && p.attrs.is_empty()).then_some(p.path.get_ident()?.to_string())
}

fn simple(e: &Expr) -> bool {
    match e {
        Expr::Field(f) => f.attrs.is_empty() && simple(&f.base),
        _ => ident(e).is_some(),
    }
}

struct Collect<'a> {
    src: &'a str,
    start: usize,
    index: Index,
}

impl Collect<'_> {
    fn push(&mut self, kind: Kind, e: &Expr, input: String) {
        let range = e.span().byte_range();
        let Some(original) = fragment(self.src, e) else {
            return;
        };
        if range.start < self.start || original.contains(['/', '\n', '\r']) {
            return;
        }
        self.index.found.entry(kind).or_default().push(Site {
            range: range.start - self.start..range.end - self.start,
            original,
            input,
        });
    }

    // Do not rewrite general arithmetic. Admit only unsigned bounds in
    // min/max clamps or a repeated parameter used as a doubled window.
    fn bounded_add(&mut self, e: &Expr, clamp: bool) {
        let Expr::Binary(b) = e else { return };
        if !matches!(b.op, BinOp::Add(_)) || !b.attrs.is_empty() || !simple(&b.left) {
            return;
        }
        if let Some(rhs) = ident(&b.right)
            && self.index.numbers.contains(&rhs)
            && (clamp || ident(&b.left).as_ref() == Some(&rhs))
            && let Some(lhs) = fragment(self.src, b.left.as_ref())
        {
            self.push(Kind::Add(rhs), e, lhs);
        }
    }

    fn field(&mut self, e: &Expr) {
        let Expr::Macro(m) = e else { return };
        if !m.attrs.is_empty() || !m.mac.path.is_ident("format") {
            return;
        }
        let Ok(args) = m
            .mac
            .parse_body_with(syn::punctuated::Punctuated::<Expr, syn::Token![,]>::parse_terminated)
        else {
            return;
        };
        if args.len() != 2 {
            return;
        }
        let Expr::Lit(pattern) = &args[0] else { return };
        let syn::Lit::Str(s) = &pattern.lit else {
            return;
        };
        let Some(input) = ident(&args[1]) else { return };
        let fmt = s.value();
        if self.index.strings.contains(&input) && decoration(&fmt).is_some() {
            self.push(Kind::Field(fmt), e, input);
        }
    }
}

fn decoration(pattern: &str) -> Option<&str> {
    let value = pattern
        .strip_suffix("{}")
        .or_else(|| pattern.strip_prefix("{}"))?;
    (!value.is_empty()
        && value.len() <= 8
        && value.chars().all(|c| {
            c == '\t' || c == ' ' || (c.is_ascii_punctuation() && !matches!(c, '{' | '}'))
        }))
    .then_some(value)
}

impl<'ast> Visit<'ast> for Collect<'_> {
    fn visit_item(&mut self, _: &'ast syn::Item) {}
    fn visit_expr_closure(&mut self, _: &'ast syn::ExprClosure) {}
    fn visit_pat_ident(&mut self, p: &'ast syn::PatIdent) {
        self.index.shadowed.insert(p.ident.to_string());
        visit::visit_pat_ident(self, p);
    }
    fn visit_local(&mut self, local: &'ast syn::Local) {
        if local.attrs.is_empty()
            && let Some(init) = &local.init
            && init.diverge.is_none()
        {
            self.field(&init.expr);
            self.bounded_add(&init.expr, false);
        }
        visit::visit_local(self, local);
    }
    fn visit_expr_call(&mut self, c: &'ast syn::ExprCall) {
        if c.attrs.is_empty()
            && c.args.len() == 2
            && matches!(ident(&c.func).as_deref(), Some("min" | "max"))
        {
            for arg in &c.args {
                self.bounded_add(arg, true);
            }
        }
        visit::visit_expr_call(self, c);
    }
}

fn groups(t: &Target) -> Vec<Group> {
    let Ok(f) = syn::parse_str::<ItemFn>(&t.definition) else {
        return vec![];
    };
    let mut v = Collect {
        src: &t.definition,
        start: f.block.brace_token.span.open().byte_range().start,
        index: Index::default(),
    };
    for arg in &f.sig.inputs {
        let FnArg::Typed(arg) = arg else { continue };
        let Pat::Ident(p) = arg.pat.as_ref() else {
            continue;
        };
        if p.mutability.is_some() || p.by_ref.is_some() || p.subpat.is_some() {
            continue;
        }
        match arg.ty.as_ref() {
            Type::Path(ty) if ty.path.is_ident("usize") => {
                v.index.numbers.insert(p.ident.to_string());
            }
            Type::Reference(ty)
                if ty.mutability.is_none()
                    && matches!(ty.elem.as_ref(),Type::Path(p) if p.path.is_ident("str")) =>
            {
                v.index.strings.insert(p.ident.to_string());
            }
            _ => (),
        }
    }
    v.visit_block(&f.block);
    let mut results = Vec::new();
    for (kind, mut sites) in v.index.found {
        if sites.is_empty() || sites.len() > 8 {
            continue;
        }
        if let Kind::Add(vr) = &kind
            && v.index.shadowed.contains(vr)
        {
            continue;
        }
        if sites.iter().any(|s| v.index.shadowed.contains(&s.input)) {
            continue;
        }
        sites.sort_by_key(|s| s.range.start);
        if sites
            .windows(2)
            .any(|pair| pair[0].range.end > pair[1].range.start)
        {
            continue;
        }
        results.push(Group { kind, sites });
    }
    results
}

/// Bind a separator mismatch to an actual failing assertion. Ignore panic
/// messages, stringified code and tests from unrelated packages. Only a
/// direct call to this crate's root API is currently attributable here.
pub(in crate::coding) type Failures =
    std::collections::BTreeMap<(String, String), Vec<(String, String)>>;

fn asserted_call(expr: &Expr) -> Option<&syn::ExprCall> {
    match expr {
        Expr::Call(c) => Some(c),
        Expr::Index(i) => asserted_call(&i.expr),
        Expr::MethodCall(m) if m.args.is_empty() => asserted_call(&m.receiver),
        Expr::Paren(p) => asserted_call(&p.expr),
        _ => None,
    }
}

fn failing_call(files: &Files, panic: &str, outcome: &crate::Outcome) -> Option<(String, String)> {
    let rest = panic.strip_prefix("thread '")?;
    let (name, tail) = rest.split_once('\'')?;
    let (_, location) = tail.split_once(" panicked at ")?;
    let mut coordinates = location.strip_suffix(':')?.rsplitn(3, ':');
    let col = coordinates.next()?.parse::<usize>().ok()?.checked_sub(1)?;
    let row = coordinates.next()?.parse::<usize>().ok()?.checked_sub(1)?;
    let path = coordinates.next()?;
    if !outcome
        .cases
        .iter()
        .any(|(case, ok)| !ok && case == &format!("{path}::{name}"))
    {
        return None;
    }
    let local = crate::cargo_layout::relative(path)?;
    if !local.starts_with("tests/") {
        return None;
    }
    let base = path.strip_suffix(local)?;
    let manifest = files
        .get(&format!("{base}Cargo.toml"))?
        .parse::<toml::Table>()
        .ok()?;
    let library = manifest
        .get("lib")
        .and_then(|v| v.get("name"))
        .or_else(|| manifest.get("package")?.get("name"))?
        .as_str()?
        .replace('-', "_");
    let source = files.get(path)?;
    let ast = syn::parse_file(source).ok()?;
    for item in ast.items {
        let syn::Item::Fn(f) = item else {
            continue;
        };
        if f.sig.ident != name || !f.attrs.iter().any(|a| a.path().is_ident("test")) {
            continue;
        }
        for stmt in &f.block.stmts {
            let m = match stmt {
                Stmt::Macro(s) => &s.mac,
                Stmt::Expr(Expr::Macro(s), _) => &s.mac,
                _ => continue,
            };
            let start = m.path.span().start();
            if !m.path.is_ident("assert_eq") || start.line != row + 1 || start.column != col {
                continue;
            }
            let args = m
                .parse_body_with(
                    syn::punctuated::Punctuated::<Expr, syn::Token![,]>::parse_terminated,
                )
                .ok()?;
            let call = asserted_call(args.first()?)?;
            let Expr::Path(func) = call.func.as_ref() else {
                return None;
            };
            if func.qself.is_some() || func.path.segments.len()!=2 || func.path.segments[0].ident!=library
                || !call.args.iter().any(|a|matches!(a,Expr::Lit(l) if matches!(&l.lit,syn::Lit::Str(s) if s.value().is_empty()))) {
                return None;
            }
            return Some((
                format!("{base}src/lib.rs"),
                func.path.segments[1].ident.to_string(),
            ));
        }
    }
    None
}

pub(in crate::coding) fn failed_assertions(files: &Files, outcome: &crate::Outcome) -> Failures {
    let lines = outcome.diagnostics.lines().collect::<Vec<_>>();
    let mut cases = Failures::new();
    for w in lines.windows(4) {
        if !w[1].starts_with("assertion \x60left == right\x60 failed") {
            continue;
        }
        if let (Some(lhs), Some(rhs)) = (
            w[2].trim().strip_prefix("left: "),
            w[3].trim().strip_prefix("right: "),
        ) && let (Ok(a), Ok(b)) = (
            serde_json::from_str::<String>(lhs),
            serde_json::from_str::<String>(rhs),
        ) && let Some(key) = failing_call(files, w[0], outcome)
        {
            cases.entry(key).or_default().push((a, b));
        }
    }
    cases
}

fn missing_literal(failures: &Failures, t: &Target, extra: &str) -> bool {
    failures
        .get(&(t.path.clone(), t.symbol.clone()))
        .is_some_and(|pairs| {
            pairs.iter().any(|(a, b)| {
                a.len() == b.len() + extra.len()
                    && a.match_indices(extra).any(|(offset, _)| {
                        b.get(..offset) == Some(&a[..offset])
                            && b.get(offset..) == Some(&a[offset + extra.len()..])
                    })
            })
        })
}

fn overflow_at(file: &str, path: &str, offset: usize, log: &str) -> bool {
    let Some(prefix) = file.get(..offset) else {
        return false;
    };
    let line = 1 + prefix.bytes().filter(|c| *c == b'\n').count();
    let col = 1 + prefix.rsplit('\n').next().unwrap_or("").chars().count();
    let marker = format!(" panicked at {path}:{line}:{col}:");
    let mut lines = log.lines().peekable();
    while let Some(row) = lines.next() {
        if row.starts_with("thread '")
            && row.ends_with(&marker)
            && lines.peek() == Some(&"attempt to add with overflow")
        {
            return true;
        }
    }
    false
}

impl Group {
    pub(super) fn retry_prompt(&self) -> String {
        let site = &self.sites[0];
        match &self.kind {
            Kind::Add(bound) => format!(
                "Select the Rust method for {} + {bound} with no panic. An overflowing sum must stay at usize::MAX. Return just the method name: wrapping_add, saturating_add, or checked_add.",
                site.input
            ),
            Kind::Field(_) => format!(
                "Select a Rust method for {}: &str. Skip the delimiter for zero length. Reply with just the bool method name, one of: is_empty, is_ascii, ends_with.",
                site.input
            ),
        }
    }

    fn render(&self, body: &str, checked: bool) -> Option<String> {
        let mut changed = body.to_owned();
        for site in self.sites.iter().rev() {
            if body.get(site.range.clone())? != site.original {
                return None;
            }
            let value = match &self.kind {
                Kind::Add(bound) if checked => {
                    format!("{}.checked_add({bound}).unwrap_or(usize::MAX)", site.input)
                }
                Kind::Add(bound) => format!("{}.saturating_add({bound})", site.input),
                Kind::Field(_) => format!(
                    "if {}.is_empty() {{ String::new() }} else {{ {} }}",
                    site.input, site.original
                ),
            };
            changed.replace_range(site.range.clone(), &value);
        }
        Some(changed)
    }

    pub(super) fn replace(&self, t: &Target, files: &Files, text: &str) -> Option<Files> {
        let expr = syn::parse_str::<Expr>(text).ok()?;
        let first = self.sites.first()?;
        let checked = match &expr {
            Expr::Path(_) => ident(&expr).as_deref() == Some("checked_add"),
            Expr::MethodCall(call) => call.method == "checked_add",
            _ => false,
        };
        let valid = match (&self.kind, &expr) {
            (Kind::Add(_), Expr::Path(_)) => {
                checked || ident(&expr).as_deref() == Some("saturating_add")
            }
            (Kind::Field(_), Expr::Path(_)) => ident(&expr).as_deref() == Some("is_empty"),
            (Kind::Add(bound), Expr::MethodCall(call)) => {
                call.attrs.is_empty()
                    && (checked || call.method == "saturating_add")
                    && call.turbofish.is_none()
                    && call.args.len() == 1
                    && ident(&call.args[0]).as_ref() == Some(bound)
                    && simple(&call.receiver)
                    && fragment(text, call.receiver.as_ref())? == first.input
            }
            (Kind::Field(_), Expr::MethodCall(call)) => {
                call.attrs.is_empty()
                    && call.method == "is_empty"
                    && call.turbofish.is_none()
                    && call.args.is_empty()
                    && ident(&call.receiver).as_ref() == Some(&first.input)
            }
            _ => false,
        };
        if !valid {
            return None;
        }
        let body = files.get(&t.path)?.get(t.body.clone())?;
        t.replace(files, &self.render(body, checked)?, "rust")
    }
}

pub(in crate::coding) fn authorized(t: &Target, old: &str, new: &str) -> bool {
    groups(t).iter().any(|g| {
        [true, false]
            .into_iter()
            .any(|checked| g.render(old, checked).as_deref() == Some(new))
    })
}

impl Edit {
    pub(in crate::coding) fn at_failure(
        t: &Target,
        source: &str,
        log: &str,
        failures: &Failures,
        goal: &str,
    ) -> Option<Self> {
        let lower = goal.to_lowercase();
        for g in groups(t) {
            let first = g.sites.first()?;
            let prompt = match &g.kind {
                Kind::Add(bound)
                    if g.sites.iter().any(|s| {
                        overflow_at(source, &t.path, t.body.start + s.range.start, log)
                    }) && ["溢出", "最大", "overflow", "maximum"]
                        .iter()
                        .any(|s| lower.contains(s)) =>
                {
                    format!(
                        "Variables: {}: usize, {bound}: usize\nRequired type: usize\nTask: prevent overflow in addition using a saturating integer method. Preserve both operands in order. Do not subtract or wrap.\nRequirement: {goal}\nOriginal expression: {}\nCorrected Rust expression:",
                        first.input, first.original
                    )
                }
                Kind::Field(fmt)
                    if missing_literal(failures, t, decoration(fmt)?)
                        && ["空", "empty", "omit", "blank"]
                            .iter()
                            .any(|s| lower.contains(s)) =>
                {
                    format!(
                        "Variable: {}: &str\nRequired type: bool\nTask: return true if the string has length zero. Use one method on the original variable. No if, no formatting.\nRequirement: {goal}\nExpression checking whether {} is empty:",
                        first.input, first.input
                    )
                }
                _ => continue,
            };
            return Some(Self {
                span: first.range.clone(),
                original: first.original.clone(),
                variables: BTreeSet::new(),
                prompt,
                focus: Focus::Related(g),
            });
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Outcome;
    use crate::coding::targets::{body_changes_only, plan};

    fn task(source: &str, test: &str, log: &str) -> (Files, Outcome) {
        let files = Files::from([
            (
                "Cargo.toml".into(),
                "[package]\nname='inventory'\nversion='1.0.0'".into(),
            ),
            ("src/lib.rs".into(), source.into()),
            ("tests/layout.rs".into(), test.into()),
        ]);
        let out = Outcome {
            cases: vec![("tests/layout.rs::missing".into(), false)],
            passed: 0,
            failed: 1,
            diagnostics: log.into(),
        };
        (files, out)
    }

    #[test]
    fn long_functions_expose_only_the_approved_group() {
        let source = format!(
            "pub fn window(k:usize, from:usize, end:usize)->usize {{\n// {}\nlet other=from + k;\nlet size=k + k;\nmin(from + k, end)\n}}",
            "x".repeat(2010)
        );
        let log = "thread 'missing' panicked at src/lib.rs:4:10:\nattempt to add with overflow";
        let (files, out) = task(&source, "", log);
        let goals = plan(&files, "rust", "Clamp on overflow", &out).unwrap();
        assert_eq!(goals.len(), 1);
        let target = &goals[0];
        let edit = target.expression.as_ref().unwrap();
        assert!(edit.prompt.len() < 500);
        for invalid in [
            "k.wrapping_add(k)",
            "k.checked_add(end)",
            "other.saturating_add(k)",
            "exit(0)",
            "checked_add; k",
        ] {
            assert!(edit.replace(target, &files, invalid).is_none(), "{invalid}");
        }
        let changed = edit.replace(target, &files, "checked_add").unwrap();
        let next = &changed["src/lib.rs"];
        assert!(next.contains("let other=from + k;"));
        assert_eq!(
            next.matches("checked_add(k).unwrap_or(usize::MAX)").count(),
            2
        );
        assert!(!body_changes_only(
            "src/lib.rs",
            &source,
            &next.replace("let other=from", "let other=end"),
            "rust",
            |_| true
        ));
        let mut stale = out.clone();
        stale.diagnostics = log.replace(":4:10", ":5:10");
        assert!(
            plan(&files, "rust", "Clamp on overflow", &stale)
                .unwrap()
                .is_empty()
        );
        assert!(
            plan(&files, "rust", "Only rename the title", &out)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn actual_assertion_position_and_package_must_match_the_optional_field() {
        let src = r#"pub fn display(unit:&str)->String {let suffix=format!(" {}",unit); suffix}"#;
        let test = "#[test]\nfn missing() {\n    assert_eq!(inventory::display(\"\"), \"\");\n}";
        let log = "thread 'missing' (111) panicked at tests/layout.rs:3:5:\nassertion \x60left == right\x60 failed\n  left: \"茶 \"\n right: \"茶\"";
        let (files, out) = task(src, test, log);
        let proposals = plan(&files, "rust", "omit blank units", &out).unwrap();
        let t = &proposals[0];
        let edit = t.expression.as_ref().unwrap();
        let changed = edit.replace(t, &files, "unit.is_empty()").unwrap();
        assert!(changed["src/lib.rs"].contains("if unit.is_empty() { String::new() }"));
        for bad in [
            "unit.is_ascii()",
            "unit.trim().is_empty()",
            "other.is_empty()",
            "if unit.is_empty() {false} else {true}",
        ] {
            assert!(edit.replace(t, &files, bad).is_none(), "{bad}");
        }
        for changed in [
            test.replace("inventory::", "foreign::"),
            test.replace("missing", "different"),
            test.replace("display(\"\")", "display(\"one\")"),
            test.replace("    assert", " // assert"),
        ] {
            let (files, out) = task(src, &changed, log);
            assert!(failed_assertions(&files, &out).is_empty());
        }
        for changed in [log.replace("3:5", "3:6"), log.replace("茶 ", "茶:")] {
            let (files, out) = task(src, test, &changed);
            assert!(
                plan(&files, "rust", "omit blank units", &out)
                    .unwrap()
                    .iter()
                    .all(|v| v.expression.is_none())
            );
        }
    }
}
