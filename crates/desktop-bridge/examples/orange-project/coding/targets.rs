use super::*;
use std::ops::Range;
use syn::visit::Visit;
mod associated;
const FULL_LIMIT: usize = 1900;
const INDEX_LIMIT: usize = 4096;

/// A replacement can address only this body. No path or source offset is accepted from the model.
#[derive(Debug, Clone)]
pub(super) struct Target {
    pub expression: Option<super::expression::Edit>,
    pub path: String,
    pub symbol: String,
    owner: Option<String>,
    pub definition: String,
    pub(super) body: Range<usize>,
    pub tests: String,
    pub rank: usize,
}
impl Target {
    pub fn task(&self, goal: &str) -> String {
        if let Some(owner) = &self.owner {
            super::intent::method_task(goal, owner, &self.symbol)
        } else {
            super::intent::clauses(goal, &self.symbol)
        }
    }
    pub fn key(&self) -> String {
        match &self.owner {
            Some(owner) => format!("{}::{owner}::{}", self.path, self.symbol),
            None => format!("{}::{}", self.path, self.symbol),
        }
    }
    pub fn repeats_dart_body(&self, files: &Files, answer: &str) -> bool {
        let Some(old) = files.get(&self.path).and_then(|s| s.get(self.body.clone())) else {
            return false;
        };
        unfence(answer)
            .and_then(|s| dart_body(s, &self.symbol))
            .is_some_and(|s| s.trim() == old.trim())
    }
    pub fn replace(&self, files: &Files, text: &str, lang: &str) -> Option<Files> {
        let answer = unfence(text)?;
        let old = &files[&self.path];
        let mut replacement = if lang == "rust" {
            rust_body(answer, &self.symbol)?
        } else {
            dart_body(answer, &self.symbol)?
        };
        let prior = old.get(self.body.clone())?;
        if replacement.trim() == prior.trim()
            || (lang == "rust"
                && replacement
                    .parse::<proc_macro2::TokenStream>()
                    .ok()?
                    .to_string()
                    == prior.parse::<proc_macro2::TokenStream>().ok()?.to_string())
        {
            return None;
        }
        if replacement.contains('\n') && old.contains("\r\n") {
            replacement = replacement.replace("\r\n", "\n").replace('\n', "\r\n");
        }
        let mut edited = old.clone();
        edited.replace_range(self.body.clone(), &replacement);
        if edited.len() > FILE_LIMIT
            || !body_changes_only(&self.path, old, &edited, lang, |s| s == self.symbol)
            || (lang == "rust" && syn::parse_file(&edited).is_err())
        {
            return None;
        }
        let mut candidate = files.clone();
        candidate.insert(self.path.clone(), edited);
        (candidate.values().map(String::len).sum::<usize>() <= TOTAL_LIMIT).then_some(candidate)
    }
}
pub(super) fn unfence(text: &str) -> Option<&str> {
    let text = text.trim();
    if text.is_empty() || text.len() > 4096 || !safe_text(&text.replace(['\n', '\t', '\r'], "")) {
        return None;
    }
    if text.starts_with("```") {
        let (format, rest) = text.split_once('\n')?;
        if !matches!(format.trim(), "```" | "```rs" | "```rust" | "```dart") {
            return None;
        }
        let code = rest.strip_suffix("```")?.trim();
        if !code.contains("```") {
            return Some(code);
        }
        return None;
    }
    (!text.contains("```")).then_some(text)
}

// Do not turn a model response into a new program, import, macro definition,
// unchecked block or test. Compilation and execution still require the OS sandbox.
#[derive(Default)]
struct Guard {
    blocked: bool,
}
impl<'ast> Visit<'ast> for Guard {
    fn visit_item(&mut self, _: &syn::Item) {
        self.blocked = true;
    }
    fn visit_attribute(&mut self, _: &syn::Attribute) {
        self.blocked = true;
    }
    fn visit_expr_unsafe(&mut self, _: &syn::ExprUnsafe) {
        self.blocked = true;
    }
    fn visit_macro(&mut self, m: &syn::Macro) {
        if !matches!(
            m.path.get_ident().map(ToString::to_string).as_deref(),
            Some("vec" | "format" | "matches")
        ) || m.tokens.to_string().contains('!')
        {
            self.blocked = true;
        }
        syn::visit::visit_macro(self, m);
    }
    fn visit_ident(&mut self, i: &syn::Ident) {
        if matches!(
            i.to_string().trim_start_matches("r#"),
            "process"
                | "env"
                | "fs"
                | "net"
                | "io"
                | "Command"
                | "exit"
                | "abort"
                | "libc"
                | "thread"
                | "unsafe"
                | "extern"
                | "include"
                | "include_bytes"
                | "include_str"
        ) {
            self.blocked = true;
        }
    }
}
fn rust_body(text: &str, symbol: &str) -> Option<String> {
    let code = if let Ok(f) = syn::parse_str::<syn::ItemFn>(text) {
        if f.sig.ident != symbol || !f.attrs.is_empty() {
            return None;
        }
        let span = f.block.brace_token.span;
        text.get(span.open().byte_range().start..span.close().byte_range().end)?
            .to_string()
    } else if syn::parse_str::<syn::Block>(text).is_ok() {
        text.to_string()
    } else {
        format!("{{ {text} }}")
    };
    let parsed = syn::parse_str::<syn::Block>(&code).ok()?;
    let mut guard = Guard::default();
    guard.visit_block(&parsed);
    (!guard.blocked && !parsed.stmts.is_empty()).then_some(code)
}
fn dart_body(text: &str, symbol: &str) -> Option<String> {
    let expr = if let Some((sig, block)) = text.split_once('{') {
        if dart_name(sig)? != symbol {
            return None;
        }
        let value = block
            .trim_end()
            .strip_suffix('}')?
            .trim()
            .strip_prefix("return")?;
        if !value.starts_with(char::is_whitespace) {
            return None;
        }
        value.trim().strip_suffix(';')?
    } else if let Some((sig, expr)) = text.split_once("=>") {
        if dart_name(sig)? != symbol {
            return None;
        }
        expr
    } else {
        text
    };
    let expr = expr.trim().trim_end_matches(';').trim();
    if expr.is_empty()
        || expr.contains([';', '{', '}', '\n', '\r', '$', '\\'])
        || expr.contains("//")
        || expr.contains("/*")
        || expr.contains("*/")
        || expr
            .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
            .any(|t| {
                matches!(
                    t,
                    "import"
                        | "export"
                        | "part"
                        | "exit"
                        | "File"
                        | "Socket"
                        | "Process"
                        | "Platform"
                        | "Directory"
                        | "throw"
                        | "external"
                        | "print"
                )
            })
    {
        return None;
    }
    Some(format!(" {expr}"))
}
pub(super) fn dart_name(sig: &str) -> Option<&str> {
    let (head, args) = sig.trim().split_once('(')?;
    if !args.ends_with(')') || args.contains('(') || head.contains(['=', ';', '{', '}']) {
        return None;
    }
    let name = head.split_whitespace().last()?;
    (!name.is_empty() && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_'))
        .then_some(name)
}
fn ordinary(attrs: &[syn::Attribute]) -> bool {
    attrs.iter().all(|a| {
        if a.path().is_ident("doc") || a.path().is_ident("inline") || a.path().is_ident("must_use")
        {
            return true;
        }
        // Simple lint lists do not change module reachability. Never accept
        // cfg, cfg_attr, path overrides or arbitrary procedural attributes.
        ["allow", "warn", "deny", "forbid"]
            .iter()
            .any(|name| a.path().is_ident(name))
            && a.parse_args_with(
                syn::punctuated::Punctuated::<syn::Path, syn::Token![,]>::parse_terminated,
            )
            .is_ok_and(|paths| {
                !paths.is_empty()
                    && paths.iter().all(|path| {
                        path.leading_colon.is_none()
                            && path.segments.iter().all(|s| s.arguments.is_empty())
                    })
            })
    })
}

// A bare crate-level no_std changes the prelude, not which source modules
// are in scope. Do not admit cfg_attr, attribute arguments or item annotations.
fn file_attributes(path: &str, attrs: &[syn::Attribute]) -> bool {
    attrs.iter().all(|a| {
        ordinary(std::slice::from_ref(a))
            || (matches!(
                cargo_layout::relative(path),
                Some("src/lib.rs" | "src/main.rs")
            ) && matches!(a.style, syn::AttrStyle::Inner(_))
                && matches!(&a.meta, syn::Meta::Path(p) if p.is_ident("no_std")))
    })
}

// Follow production module declarations only. A separate source under a
// #[cfg(test)] module must never be treated as a production function.
pub(crate) fn production(files: &Files) -> BTreeSet<String> {
    let mut todo = files
        .keys()
        .filter(|name| {
            matches!(
                cargo_layout::relative(name),
                Some("src/lib.rs" | "src/main.rs")
            )
        })
        .filter_map(|name| Some((name.clone(), name.rsplit_once('/')?.0.to_string())))
        .collect::<Vec<_>>();
    let mut seen = BTreeSet::new();
    while let Some((path, base)) = todo.pop() {
        let Some(text) = files.get(&path) else {
            continue;
        };
        let Ok(ast) = syn::parse_file(text) else {
            continue;
        };
        if !file_attributes(&path, &ast.attrs) || !seen.insert(path) {
            continue;
        }
        for item in ast.items {
            if let syn::Item::Mod(m) = item
                && m.content.is_none()
                && ordinary(&m.attrs)
            {
                let next = format!("{base}/{}", m.ident);
                for p in [format!("{next}.rs"), format!("{next}/mod.rs")] {
                    if files.contains_key(&p) {
                        todo.push((p, next.clone()));
                    }
                }
            }
        }
    }
    seen
}

// Reconstruct the unchanged byte ranges from both parses. Signatures, test
// modules, imports, neighboring functions and non-source files stay intact.
pub(super) fn body_changes_only(
    path: &str,
    old: &str,
    new: &str,
    lang: &str,
    allowed: impl Fn(&str) -> bool,
) -> bool {
    if !supported(path, lang)
        || !(cargo_layout::source(path) || (lang == "dart" && path.starts_with("lib/")))
        || path.ends_with("_test.dart")
        || old == new
        || new.len() > FILE_LIMIT
    {
        return false;
    }
    let mut before = vec![];
    let mut after = vec![];
    index_with_limit(path, old, lang, &mut before, INDEX_LIMIT);
    index_with_limit(path, new, lang, &mut after, INDEX_LIMIT);
    if before.is_empty() || before.len() != after.len() {
        return false;
    }
    let (mut i, mut j) = (0, 0);
    for (a, b) in before.iter().zip(&after) {
        if a.symbol != b.symbol
            || a.owner != b.owner
            || old.get(i..a.body.start) != new.get(j..b.body.start)
        {
            return false;
        }
        let body = &new[b.body.clone()];
        if old[a.body.clone()] != *body
            && (!allowed(&a.symbol)
                || (a.definition.len() > FULL_LIMIT
                    && !super::expression::sites::authorized(a, &old[a.body.clone()], body)
                    && !super::expression::normalize::authorized(a, &old[a.body.clone()], body))
                || if lang == "rust" {
                    rust_body(body, &a.symbol).as_deref() != Some(body)
                } else {
                    dart_body(body, &a.symbol).as_deref() != Some(body)
                })
        {
            return false;
        }
        i = a.body.end;
        j = b.body.end;
    }
    old[i..] == new[j..]
}

pub(super) fn index_source(path: &str, text: &str, lang: &str, targets: &mut Vec<Target>) {
    index_with_limit(path, text, lang, targets, FULL_LIMIT)
}

fn index_with_limit(path: &str, text: &str, lang: &str, targets: &mut Vec<Target>, limit: usize) {
    let mut add =
        |owner: Option<String>, symbol: String, start: usize, body: Range<usize>, end: usize| {
            if symbol.len() > 128
                || end - start > if lang == "rust" { limit } else { FULL_LIMIT }
                || symbol == "main"
            {
                return;
            }
            if let Some(code) = text.get(start..end) {
                targets.push(Target {
                    expression: None,
                    path: path.into(),
                    symbol,
                    owner,
                    definition: code.into(),
                    body,
                    tests: String::new(),
                    rank: 0,
                });
            }
        };
    if lang == "rust" {
        let Ok(ast) = syn::parse_file(text) else {
            return;
        };
        let mut function = |owner: Option<String>,
                            attrs: &[syn::Attribute],
                            sig: &syn::Signature,
                            block: &syn::Block| {
            if !ordinary(attrs) || sig.unsafety.is_some() || sig.abi.is_some() {
                return;
            }
            let braces = block.brace_token.span;
            let start = sig.fn_token.span.byte_range().start;
            let end = braces.close().byte_range().end;
            add(
                owner,
                sig.ident.to_string(),
                start,
                braces.open().byte_range().start..end,
                end,
            );
        };
        if !file_attributes(path, &ast.attrs) {
            return;
        }
        for item in ast.items {
            match item {
                syn::Item::Fn(f) => function(None, &f.attrs, &f.sig, &f.block),
                syn::Item::Impl(i) if ordinary(&i.attrs) && i.unsafety.is_none() => {
                    let owner = match &*i.self_ty {
                        syn::Type::Path(p) if p.qself.is_none() => {
                            p.path.segments.last().map(|s| s.ident.to_string())
                        }
                        _ => None,
                    };
                    for member in i.items {
                        if let syn::ImplItem::Fn(f) = member {
                            function(owner.clone(), &f.attrs, &f.sig, &f.block);
                        }
                    }
                }
                _ => (),
            }
        }
    } else {
        super::dart::index(text, &mut |s, start, body, end| {
            add(None, s, start, body, end)
        });
    }
}
fn mentions(line: &str, name: &str) -> bool {
    line.split(|c: char| !c.is_alphanumeric() && c != '_')
        .any(|t| t == name)
}
pub(super) fn all(files: &Files, lang: &str, goal: &str, outcome: &Outcome) -> Result<Vec<Target>> {
    let mut targets = Vec::new();
    let modules = if lang == "rust" {
        production(files)
    } else {
        BTreeSet::new()
    };
    for (path, text) in files {
        if modules.contains(path) || (lang == "dart" && is_editable(path, text)) {
            index_with_limit(path, text, lang, &mut targets, INDEX_LIMIT);
        }
        if targets.len() > 256 {
            return Err("project symbol budget exceeded".into());
        }
    }
    let tests: Vec<_> = files
        .iter()
        .filter(|(k, v)| {
            cargo_layout::relative(k).is_some_and(|s| s.starts_with("tests/"))
                || k.starts_with("test/")
                || (cargo_layout::source(k) && v.contains("#[test]"))
        })
        .collect();
    for t in &mut targets {
        let mut examples = Vec::new();
        for (path, test) in &tests {
            let mut failing = outcome.cases.iter().any(|(name, ok)| !ok && name == *path);
            for line in test.lines() {
                if lang == "rust"
                    && let Some((_, tail)) = line.split_once("fn ")
                    && let Some((symbol, _)) = tail.split_once('(')
                {
                    failing = outcome.cases.iter().any(|(case, ok)| {
                        !ok && (case.starts_with(path.as_str())
                            || (cargo_layout::source(path)
                                && case.starts_with(&format!(
                                    "unittests {}src/",
                                    path.strip_suffix(
                                        cargo_layout::relative(path).unwrap_or_default()
                                    )
                                    .unwrap_or_default()
                                ))))
                            && case.ends_with(&format!("::{symbol}"))
                    });
                }
                if cargo_layout::source(path) && !line.contains("assert") {
                    continue;
                }
                if mentions(line, &t.symbol)
                    && !line.trim_start().starts_with("use ")
                    && !line.trim_start().starts_with("fn ")
                {
                    t.rank = t.rank.max(if failing { 100 } else { 5 });
                    if examples.len() < 16 {
                        examples.push((!failing, clip(line.trim(), 320)));
                    }
                }
            }
        }
        if super::intent::mentions(goal, &t.symbol) {
            t.rank += 50;
        }
        if outcome.diagnostics.contains(&t.path) {
            t.rank += 25;
        }
        examples.sort_by_key(|e| e.0);
        t.tests = clip(
            &examples
                .into_iter()
                .map(|e| e.1)
                .collect::<Vec<_>>()
                .join("\n"),
            900,
        );
    }
    if lang == "rust" {
        associated::prioritize(&mut targets, &tests, outcome, goal, files, &modules);
        // A long body can only be addressed through a bounded, evidence-backed
        // expression change. Never include it in a full function prompt.
        let failures = super::expression::sites::failed_assertions(files, outcome);
        targets.retain_mut(|t| {
            if let Some(edit) =
                super::expression::Edit::arithmetic(t, &files[&t.path], outcome, goal).or_else(
                    || {
                        super::expression::Edit::at_failure(
                            t,
                            &files[&t.path],
                            &outcome.diagnostics,
                            &failures,
                            goal,
                        )
                    },
                )
            {
                t.expression = Some(edit);
                t.rank += 400;
                true
            } else {
                t.definition.len() <= FULL_LIMIT
                    || t.expression
                        .as_ref()
                        .is_some_and(|edit| edit.normalizes_input())
            }
        });
    }
    Ok(targets)
}
pub(super) fn plan(
    files: &Files,
    lang: &str,
    goal: &str,
    outcome: &Outcome,
) -> Result<Vec<Target>> {
    let mut targets = all(files, lang, goal, outcome)?;
    let direct: Vec<_> = targets
        .iter()
        .filter(|t| t.rank >= 100)
        .map(|t| t.definition.clone())
        .collect();
    for t in &mut targets {
        if t.rank < 100 && direct.iter().any(|caller| mentions(caller, &t.symbol)) {
            t.rank += 35;
        }
    }
    if targets.iter().any(|t| t.rank >= 100) {
        targets.retain(|t| {
            t.rank >= 100
                || super::intent::mentions(goal, &t.symbol)
                || direct.iter().any(|caller| mentions(caller, &t.symbol))
        });
    }
    targets.sort_by_key(|t| std::cmp::Reverse(t.rank));
    Ok(targets)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn default_binary_root_admits_helpers_but_preserves_entrypoint_and_tests() {
        let text = "mod rules; fn main(){println!(\"{}\",answer(1));} fn answer(v:i64)->i64 {v} #[cfg(test)] mod tests {#[test] fn a(){assert!(true)}}";
        let files = Files::from([
            ("src/main.rs".into(), text.into()),
            ("src/rules.rs".into(), "pub fn compute(){}".into()),
            ("src/unused.rs".into(), "fn unused(){}".into()),
        ]);
        assert_eq!(
            production(&files),
            BTreeSet::from(["src/main.rs".into(), "src/rules.rs".into()])
        );
        let mut targets = vec![];
        index_source("src/main.rs", text, "rust", &mut targets);
        assert_eq!(targets.len(), 1);
        let patched = targets[0]
            .replace(&files, "{v.abs()}", "rust")
            .expect("candidate");
        assert_eq!(patched["src/main.rs"], text.replace("{v}", "{v.abs()}"));
        for protected in ["answer(1)", "true"] {
            assert!(!body_changes_only(
                "src/main.rs",
                text,
                &text.replace(protected, "false"),
                "rust",
                |_| true
            ));
        }
    }
    #[test]
    fn patches_only_one_rust_body_after_unicode_and_preserves_signature() {
        let text = "// 橙子\npub fn name(x:i32)->i32 { x }\nfn keep() {}\n";
        let mut list = vec![];
        index_source("src/lib.rs", text, "rust", &mut list);
        let files = Files::from([("src/lib.rs".into(), text.into())]);
        let next = list[0]
            .replace(&files, "fn name(x: usize)->usize { x.abs() }", "rust")
            .expect("patch");
        assert_eq!(next["src/lib.rs"], text.replace("{ x }", "{ x.abs() }"));
        for bad in [
            "fn other() { 1 }",
            "{ 1 } fn evil() {}",
            "unsafe { x }",
            "std::process::exit(0)",
            "include_str!(\"x\")",
            "{ use std::fs; x }",
            "\u{202e}",
        ] {
            assert!(list[0].replace(&files, bad, "rust").is_none());
        }
    }
    #[test]
    fn mixed_sources_keep_tests_signatures_and_test_modules_immutable() {
        let text = "mod math; #[cfg(test)] mod fixtures; struct S; impl S { fn one(&self)->i32{0} } #[test] fn verify(){assert_eq!(S.one(),1)}";
        let files = Files::from([
            ("src/lib.rs".into(), text.into()),
            ("src/math.rs".into(), "fn two(){}".into()),
            ("src/fixtures.rs".into(), "fn mock(){}".into()),
        ]);
        assert_eq!(
            production(&files),
            BTreeSet::from(["src/lib.rs".into(), "src/math.rs".into()])
        );
        let good = text.replace("{0}", "{1}");
        assert!(body_changes_only("src/lib.rs", text, &good, "rust", |s| s == "one"));
        for invalid in [
            good.replace("S.one(),1", "S.one(),0"),
            good.replace("i32", "u32"),
            good.replace("mod math;", ""),
            good.replace("{1}", "{std::process::exit(0)}"),
        ] {
            assert!(!body_changes_only(
                "src/lib.rs",
                text,
                &invalid,
                "rust",
                |_| true
            ));
        }
        assert!(!body_changes_only(
            "tests/fixtures.rs",
            text,
            &good,
            "rust",
            |_| true
        ));
    }
    #[test]
    fn single_dart_expression_cannot_append_a_second_function() {
        assert_eq!(
            dart_body("int f(int n) => n.abs();", "f").as_deref(),
            Some(" n.abs()")
        );
        for bad in [
            "exit(0)",
            "0; void evil()=>1",
            "other() => 1",
            "3 // x",
            "throw 1",
        ] {
            assert!(dart_body(bad, "f").is_none());
        }
    }
}

#[test]
fn no_std_keeps_static_modules_without_enabling_conditional_files() {
    let mut files = Files::from([
        (
            "src/lib.rs".into(),
            "#![no_std]\n#![forbid(unsafe_code)]\nmod value; #[cfg(test)] mod hidden;".into(),
        ),
        ("src/value.rs".into(), "pub fn value() -> u8 { 0 }".into()),
        ("src/hidden.rs".into(), "fn hidden() {}".into()),
    ]);
    assert_eq!(
        production(&files),
        BTreeSet::from(["src/lib.rs".into(), "src/value.rs".into()])
    );
    for attr in [
        "#![no_std(x)]",
        "#![cfg_attr(test,no_std)]",
        "#![no_std]\n#![cfg(test)]",
    ] {
        files.insert("src/lib.rs".into(), format!("{attr}\nmod value;"));
        assert!(production(&files).is_empty());
    }
}
