//! Narrow identically named Rust methods using the calls in the failing test.
//! This is evidence for ordering existing targets, never permission to edit.
use super::{Outcome, Target, cargo_layout, clip};
use std::collections::{BTreeMap, BTreeSet};
use syn::{Expr, Item, UseTree, spanned::Spanned, visit::Visit};
mod input;
mod routes;

// None marks an import that cannot be attributed to the current crate.
type Aliases = BTreeMap<String, Option<String>>;
type Method = (String, String);

fn local_root(root: &syn::Ident, package: &str) -> bool {
    root == "crate" || root == "self" || root == "super" || root == package
}

fn imports(tree: &UseTree, names: &mut Aliases, package: &str, local: Option<bool>) {
    match tree {
        UseTree::Rename(r) => {
            names.insert(
                r.rename.to_string(),
                (local == Some(true)).then(|| r.ident.to_string()),
            );
        }
        UseTree::Name(n) => {
            names.insert(
                n.ident.to_string(),
                (local == Some(true)).then(|| n.ident.to_string()),
            );
        }
        UseTree::Group(g) => {
            for entry in &g.items {
                imports(entry, names, package, local);
            }
        }
        UseTree::Path(p) => imports(
            &p.tree,
            names,
            package,
            Some(local.unwrap_or_else(|| local_root(&p.ident, package))),
        ),
        UseTree::Glob(_) => (),
    }
}

struct Calls<'a> {
    names: &'a Aliases,
    package: &'a str,
    methods: BTreeSet<Method>,
    paths: BTreeSet<Vec<String>>,
    in_assertion: bool,
}

impl<'ast> Visit<'ast> for Calls<'_> {
    fn visit_item(&mut self, _: &'ast Item) {}
    fn visit_expr_closure(&mut self, _: &'ast syn::ExprClosure) {}

    fn visit_expr_call(&mut self, call: &'ast syn::ExprCall) {
        if let Some(path) = routes::argument(call) {
            self.paths.insert(path);
        }
        if let Expr::Path(p) = call.func.as_ref()
            && p.qself.is_none()
            && (p.path.segments.len() == 2
                || p.path
                    .segments
                    .first()
                    .is_some_and(|s| local_root(&s.ident, self.package)))
        {
            let mut parts = p.path.segments.iter().rev();
            if let (Some(method), Some(owner)) = (parts.next(), parts.next()) {
                let ty = owner.ident.to_string();
                let name = if p.path.segments.len() == 2 {
                    self.names.get(&ty).map_or(Some(&ty), Option::as_ref)
                } else {
                    Some(&ty)
                };
                if let Some(name) = name {
                    self.methods
                        .insert((name.to_owned(), method.ident.to_string()));
                }
            }
        }
        syn::visit::visit_expr_call(self, call);
    }

    fn visit_macro(&mut self, m: &'ast syn::Macro) {
        // Parse argument expressions instead of searching literals, comments
        // and assertion messages for things that look like calls.
        let Some(name) = m.path.segments.last() else {
            return;
        };
        let count = match name.ident.to_string().as_str() {
            "assert" | "debug_assert" => 1,
            "assert_eq" | "assert_ne" | "debug_assert_eq" | "debug_assert_ne" => 2,
            _ => return,
        };
        if !self.in_assertion
            && let Ok(args) = m.parse_body_with(
                syn::punctuated::Punctuated::<Expr, syn::Token![,]>::parse_terminated,
            )
        {
            self.in_assertion = true;
            for expr in args.iter().take(count) {
                self.visit_expr(expr);
            }
            self.in_assertion = false;
        }
    }
}

struct Indirect<'a> {
    graph: &'a routes::Routes,
    path: &'a str,
    evidence: &'a mut BTreeMap<usize, String>,
}

fn collect(
    items: &[Item],
    prefix: &str,
    source: &str,
    crate_name: &str,
    failed: &BTreeSet<&str>,
    examples: &mut BTreeMap<Method, String>,
    mut indirect: Option<Indirect<'_>>,
) {
    let mut names = Aliases::new();
    for item in items {
        if let Item::Use(u) = item
            && u.attrs.is_empty()
        {
            imports(&u.tree, &mut names, crate_name, None);
        }
    }
    for item in items {
        if let Item::Mod(module) = item
            && let Some((_, nested)) = &module.content
        {
            collect(
                nested,
                &format!("{prefix}::{}", module.ident),
                source,
                crate_name,
                failed,
                examples,
                None,
            );
        }
        let Item::Fn(f) = item else { continue };
        if !f.attrs.iter().any(|a| a.path().is_ident("test"))
            || !failed.contains(format!("{prefix}::{}", f.sig.ident).as_str())
        {
            continue;
        }
        let mut local = names.clone();
        let mut shadows = routes::Shadows::default();
        shadows.visit_block(&f.block);
        for stmt in &f.block.stmts {
            if let syn::Stmt::Item(Item::Use(u)) = stmt
                && u.attrs.is_empty()
            {
                imports(&u.tree, &mut local, crate_name, None);
            }
        }
        for stmt in &f.block.stmts {
            let mut calls = Calls {
                names: &local,
                package: crate_name,
                methods: BTreeSet::new(),
                paths: BTreeSet::new(),
                in_assertion: false,
            };
            calls.visit_stmt(stmt);
            if let Some(text) = source.get(stmt.span().byte_range()) {
                if let Some(route) = &mut indirect {
                    for path in &calls.paths {
                        if shadows.permits(path)
                            && let Some(i) = route.graph.trace(route.path, path)
                        {
                            let sample = route.evidence.entry(i).or_default();
                            if sample.len() < 900 {
                                sample.push_str(&clip(text.trim(), 320));
                                sample.push('\n');
                            }
                        }
                    }
                }
                for method in calls.methods {
                    let sample = examples.entry(method).or_default();
                    if sample.len() < 900 {
                        sample.push_str(&clip(text.trim(), 320));
                        sample.push('\n');
                    }
                }
            }
        }
    }
}

fn package(path: &str) -> Option<&str> {
    path.strip_suffix(cargo_layout::relative(path)?)
}

pub(super) fn prioritize(
    targets: &mut [Target],
    tests: &[(&String, &String)],
    outcome: &Outcome,
    goal: &str,
    files: &super::Files,
    modules: &BTreeSet<String>,
) {
    let failed = outcome
        .cases
        .iter()
        .filter_map(|(name, ok)| (!ok).then_some(name.as_str()))
        .collect::<BTreeSet<_>>();
    if failed.is_empty() || targets.is_empty() {
        return;
    }
    let mut evidence = BTreeMap::<usize, String>::new();
    let mut graphs = BTreeMap::new();
    let mut inputs = BTreeMap::new();
    for &(path, text) in tests {
        let Some(base) = package(path) else { continue };
        let manifest = files
            .get(&format!("{base}Cargo.toml"))
            .and_then(|s| s.parse::<toml::Table>().ok());
        let crate_name = manifest
            .as_ref()
            .and_then(|m| {
                m.get("lib")
                    .and_then(|v| v.get("name"))
                    .or_else(|| m.get("package")?.get("name"))?
                    .as_str()
            })
            .unwrap_or_default()
            .replace('-', "_");
        let prefixes = if cargo_layout::source(path) {
            // The harness names unit tests by crate target and module chain.
            let Some(relative) = path
                .strip_prefix(base)
                .and_then(|p| p.strip_prefix("src/"))
                .and_then(|p| p.strip_suffix(".rs"))
            else {
                continue;
            };
            match relative {
                "lib" | "main" => vec![format!("unittests {path}")],
                other => {
                    let module = other
                        .strip_suffix("/mod")
                        .unwrap_or(other)
                        .replace('/', "::");
                    ["lib", "main"]
                        .map(|name| format!("unittests {base}src/{name}.rs::{module}"))
                        .to_vec()
                }
            }
        } else {
            vec![path.clone()]
        };
        if !prefixes.iter().any(|prefix| {
            failed.iter().any(|s| {
                s.strip_prefix(prefix)
                    .is_some_and(|tail| tail.starts_with("::"))
            })
        }) {
            continue;
        }
        let Ok(ast) = syn::parse_file(text) else {
            continue;
        };
        // Macro-generated unit test names can be attributed to the module,
        // not necessarily to a particular call. Only narrow explicit goals.
        if modules.contains(path.as_str()) {
            let local = ast
                .items
                .iter()
                .filter_map(|item| {
                    let Item::Struct(s) = item else {
                        return None;
                    };
                    (super::ordinary(&s.attrs)
                        && matches!(&s.fields, syn::Fields::Unnamed(f) if f.unnamed.len()==1))
                    .then(|| s.ident.to_string())
                })
                .collect::<BTreeSet<_>>();
            for target in targets.iter_mut().filter(|t| &t.path == path) {
                if let Some(edit) =
                    crate::coding::expression::Edit::constructor(target, goal, &local)
                {
                    target.expression = Some(edit);
                    target.rank = 310;
                }
            }
        }
        let mut examples = BTreeMap::new();
        let graph = graphs
            .entry(base)
            .or_insert_with(|| routes::Routes::build(files, modules, base, &crate_name, targets));
        if modules.contains(path.as_str())
            || cargo_layout::relative(path).is_some_and(|p| p.starts_with("tests/"))
        {
            input::observe(&ast, graph, path, outcome, &mut inputs);
        }
        for prefix in prefixes {
            collect(
                &ast.items,
                &prefix,
                text,
                &crate_name,
                &failed,
                &mut examples,
                Some(Indirect {
                    graph,
                    path,
                    evidence: &mut evidence,
                }),
            );
        }
        for ((owner, symbol), example) in examples {
            let mut candidates = targets.iter().enumerate().filter(|(_, t)| {
                package(&t.path) == Some(base)
                    && t.symbol == symbol
                    && t.owner.as_ref() == Some(&owner)
            });
            // Multiple implementations in scope need better type information.
            if let Some((index, _)) = candidates.next()
                && candidates.next().is_none()
            {
                let sample = evidence.entry(index).or_default();
                if sample.len() < 900 {
                    sample.push_str(&example)
                }
            }
        }
    }
    for (i, samples) in inputs {
        let target = &mut targets[i];
        // Rank the outer call named by the panic above constructors in its
        // arguments and functions merely mentioned in the expected value.
        target.rank = target.rank.max(220);
        if target.owner.is_none() {
            use crate::coding::expression::Edit;
            if let Some(edit) = Edit::padded_input(target, goal, &samples.padded)
                .or_else(|| Edit::text_flow(target, goal, &samples.text, &samples.non_ascii))
            {
                target.expression = Some(edit);
                target.rank += 400;
            }
        }
    }
    for (i, examples) in evidence {
        let t = &mut targets[i];
        // The other side of assert_eq! may just construct the expected value.
        // Prefer a narrowly addressable input over rewriting either function.
        if t.expression.is_none() {
            t.expression = crate::coding::expression::Edit::split_input(t, goal);
        }
        // Keep the explicit user-goal and diagnostic bonuses even for an
        // assertion spanning multiple lines where lexical ranking missed it.
        let rank = if t.expression.is_some() { 300 } else { 125 };
        let named = super::super::intent::mentions(goal, &t.symbol);
        t.rank = t.rank.max(
            rank + 50 * usize::from(named)
                + 25 * usize::from(outcome.diagnostics.contains(&t.path)),
        );
        t.tests = clip(examples.trim(), 900);
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Files, Outcome, Target, all, plan, production};
    use std::collections::BTreeSet;

    const GOAL: &str = "Ignore surrounding whitespace. Preserve internal spaces.";

    #[test]
    fn rejected_input_edits_do_not_expand_scope_or_issue_a_proposal() {
        use crate::coding::{Coding, MODEL, search_with, suite};
        let files = fixture();
        let outcome = failure("tests/request.rs::edge");
        let trace = Coding {
            goal: GOAL.into(),
            model_sha256: MODEL.into(),
            created: Default::default(),
            suite_sha256: suite(&outcome).expect("fixed suite"),
            steps: vec![],
        };
        let mut prompts = Vec::new();
        let (after, trace, verified) = search_with(
            &files,
            "rust",
            &outcome,
            trace,
            std::time::Instant::now(),
            |_, t, _| {
                assert_eq!(t.key(), "src/alpha.rs::Alpha::decode");
                prompts.push(t.expression.as_ref().expect("focused retry").prompt.clone());
                Ok("raw.trim_end()".into())
            },
        )
        .expect("bounded search");
        assert_eq!(after, files);
        assert!(verified.is_none());
        assert_eq!(prompts.len(), 2);
        assert_ne!(prompts[0], prompts[1]);
        assert_eq!(trace.steps.len(), 2);
        assert!(trace.steps.iter().all(|step| step.state == "rejected"));
    }

    fn fixture() -> Files {
        let entry = r#"#![forbid(unsafe_code)]
#![allow(deprecated)]
#![warn(dead_code, clippy::all)]
mod alpha;
mod beta;
#[cfg(test)] mod hidden;
#[cfg_attr(test,path="hidden.rs")] mod conditional;
"#;
        let mut files = Files::from([
            (
                "Cargo.toml".into(),
                "[package]\nname='example-project'".into(),
            ),
            ("src/lib.rs".into(), entry.into()),
            (
                "tests/request.rs".into(),
                r#"
                use example_project::{Alpha as First, Beta as Second};
                #[test] fn valid(){assert!(Second::decode("A:1").is_some());}
                #[test] fn edge(){
                    assert_eq!(
                        First::decode(" A:2 "),
                        Some(2),
                        "Second::decode()"
                    );
                }
            "#
                .into(),
            ),
        ]);
        for (name, owner) in [
            ("alpha", "Alpha"),
            ("beta", "Beta"),
            ("hidden", "Hidden"),
            ("conditional", "Extra"),
        ] {
            files.insert(format!("src/{name}.rs"),format!(
                "pub struct {owner}; impl {owner} {{ pub fn decode(raw:&str)->Option<u8>{{ let (_,n)=raw.split_once(':')?; n.parse().ok() }} }}"));
        }
        files
    }

    fn routed() -> Files {
        let mut files = fixture();
        files.insert(
            "src/lib.rs".into(),
            "mod alpha; mod beta; pub use alpha::*; pub use beta::*; pub mod api;".into(),
        );
        files.insert(
            "src/api/mod.rs".into(),
            r#"
            mod first;
            mod second;
            use self::first::field as read;
            pub fn one(s: &str) -> bool { read(s) }
            pub fn two(s: &str) -> bool { second::field(s) }
        "#
            .into(),
        );
        for (file, ty) in [("first", "Alpha"), ("second", "Beta")] {
            files.insert(format!("src/api/{file}.rs"),format!(
                "use super::super::{ty} as T; pub fn field(s: &str) -> bool {{ T::decode(s).is_some() }}"));
        }
        files.insert(
            "tests/request.rs".into(),
            r#"
            use example_project::api::{one as left, two as right};
            fn a(s:&str)->bool { left(s) }
            fn b(s:&str)->bool { right(s) }
            #[test] fn edge() { assert!(a(" x:1 "), "{}", b(" y:2 ")); }
            #[test] fn other() { assert!(b(" z:3 ")); }
        "#
            .into(),
        );
        files
    }

    fn focused(files: &Files, case: &str) -> Vec<String> {
        plan(files, "rust", GOAL, &failure(case))
            .expect("plan")
            .iter()
            .filter(|t| t.expression.is_some())
            .map(Target::key)
            .collect()
    }

    #[test]
    fn follows_package_local_helpers_then_replans_only_the_remaining_case() {
        let files = routed();
        for (case, key) in [
            ("edge", "src/alpha.rs::Alpha::decode"),
            ("other", "src/beta.rs::Beta::decode"),
        ] {
            assert_eq!(focused(&files, &format!("tests/request.rs::{case}")), [key]);
        }
        let mut workspace = Files::new();
        for member in ["one", "two"] {
            for (p, v) in &files {
                workspace.insert(format!("crates/{member}/{p}"), v.clone());
            }
        }
        assert_eq!(
            focused(&workspace, "crates/two/tests/request.rs::edge"),
            ["crates/two/src/alpha.rs::Alpha::decode"]
        );
    }

    #[test]
    fn skips_shadowed_deferred_or_unrelated_calls() {
        for body in [
            r#"let a=|_: &str|false; assert!(a(" x:1 "));"#,
            r#"let _deferred=||a(" x:1 "); assert!(false);"#,
            r#"fn a(_: &str)->bool{false} assert!(a(" x:1 "));"#,
            r#"assert!(false, "{}", a(" x:1 "));"#,
            r#"assert_eq!("a(1)", "b(1)");"#,
            r#"use other_crate::a; assert!(a(" x:1 "));"#,
        ] {
            let mut files = routed();
            let tests = files.get_mut("tests/request.rs").expect("test source");
            *tests = tests.replace(r#"assert!(a(" x:1 "), "{}", b(" y:2 "));"#, body);
            assert!(
                focused(&files, "tests/request.rs::edge").is_empty(),
                "{body}"
            );
        }
    }

    #[test]
    fn traces_immutable_input_and_result_names_without_crossing_into_another_parser() {
        let mut files = routed();
        for (file, before, after) in [
            (
                "tests/request.rs",
                "{ left(s) }",
                "{ let raw=s; let value=raw; let ok=left(value); ok }",
            ),
            (
                "src/api/mod.rs",
                "{ read(s) }",
                "{ let input=s; return read(input); }",
            ),
            (
                "src/api/first.rs",
                "{ T::decode(s).is_some() }",
                "{ let v=s; let valid=T::decode(v).is_some(); valid }",
            ),
        ] {
            let source = files.get_mut(file).expect("helper source");
            assert!(source.contains(before));
            *source = source.replace(before, after);
        }
        assert_eq!(
            focused(&files, "tests/request.rs::edge"),
            ["src/alpha.rs::Alpha::decode"]
        );
        assert_eq!(
            focused(&files, "tests/request.rs::other"),
            ["src/beta.rs::Beta::decode"]
        );
    }

    #[test]
    fn no_forwarding_through_rewrites_conditions_cycles_or_external_aliases() {
        for replacement in [
            "fn a(s:&str)->bool { left(s.trim()) }",
            "fn a(s:&str)->bool { left(\"fixed\") }",
            "fn a(s:&str)->bool { let s = s.trim(); left(s) }",
            "fn a(s:&str)->bool { let s=s; left(s) }",
            "fn a(s:&str)->bool { let mut v=s; left(v) }",
            "fn a(s:&str)->bool { let v=s; left(s) }",
            "fn a(s:&str)->bool { let v=s; let w=v.trim(); left(w) }",
            "fn a(s:&str)->bool { let v=s; let x=left(v); !x }",
            "fn a(s:&str)->bool { let v=s; let x=left(v); right(v) }",
            "fn a(s:&str)->bool { let v=s; if v.is_empty(){false}else{left(v)} }",
            "fn a(s:&str)->bool { a(s) }",
            "fn a(s:&str)->bool { alt(s) } fn alt(s:&str)->bool { a(s) }",
            "#[cfg(test)] fn a(s:&str)->bool { left(s) }",
            "fn a(s:&str)->bool { remote::left(s) }",
            "use foreign::api::one as a;",
        ] {
            let mut files = routed();
            let tests = files.get_mut("tests/request.rs").expect("test source");
            *tests = tests.replace("fn a(s:&str)->bool { left(s) }", replacement);
            assert!(
                focused(&files, "tests/request.rs::edge").is_empty(),
                "{replacement}"
            );
        }
    }

    #[test]
    fn duplicate_public_exports_and_cross_target_calls_stay_unfocused() {
        let mut files = routed();
        files.insert("src/beta.rs".into(), files["src/alpha.rs"].clone());
        assert!(focused(&files, "tests/request.rs::edge").is_empty());
        let mut files = routed();
        files.insert("src/main.rs".into(), "fn main() {}".into());
        assert!(focused(&files, "tests/request.rs::edge").is_empty());
    }

    #[test]
    fn follows_renamed_entry_to_a_free_function_in_a_sibling_module() {
        let mut files = routed();
        files.insert(
            "src/api/first.rs".into(),
            "pub fn field(raw:&str)->bool{raw.split_once(':').is_some()}".into(),
        );
        assert_eq!(
            focused(&files, "tests/request.rs::edge"),
            ["src/api/first.rs::field"]
        );
    }

    fn failure(case: &str) -> Outcome {
        Outcome {
            passed: 0,
            failed: 1,
            diagnostics: String::new(),
            cases: vec![(case.to_owned(), false)],
        }
    }

    #[test]
    fn aliases_in_assertions_target_only_the_failing_owner_then_replan() {
        let files = fixture();
        let plan_for = |name: &str| {
            plan(
                &files,
                "rust",
                GOAL,
                &failure(&format!("tests/request.rs::{name}")),
            )
            .expect("plan")
        };
        let first = plan_for("edge");
        assert_eq!(first[0].key(), "src/alpha.rs::Alpha::decode");
        assert!(first[0].tests.contains("First::decode"));
        assert!(!first[0].tests.contains("A:1"));
        assert!(first[0].expression.is_some());
        assert_eq!(first.iter().filter(|t| t.expression.is_some()).count(), 1);
        let second = plan_for("valid");
        assert_eq!(second[0].key(), "src/beta.rs::Beta::decode");
        assert!(second[0].expression.is_some());
        assert_eq!(second.iter().filter(|t| t.expression.is_some()).count(), 1);
    }

    #[test]
    fn plain_lints_do_not_expose_conditional_or_redirected_modules() {
        let mut files = fixture();
        assert_eq!(
            production(&files),
            BTreeSet::from([
                "src/lib.rs".into(),
                "src/alpha.rs".into(),
                "src/beta.rs".into()
            ])
        );
        for attr in [
            "cfg(test)",
            "cfg_attr(test,allow(dead_code))",
            "path=\"beta.rs\"",
            "allow(call!())",
            "allow(dead_code, reason=\"test\")",
            "custom::macro_attr",
        ] {
            files.insert("src/lib.rs".into(), format!("#![{attr}]\nmod alpha;"));
            assert!(production(&files).is_empty(), "{attr}");
        }
    }

    #[test]
    fn unit_test_in_module_and_local_import_are_scoped_to_exact_case() {
        let mut files = fixture();
        files.get_mut("src/beta.rs").expect("module").push_str(
            r#"
            #[cfg(test)] mod nested {
                #[test] fn edge(){
                    use crate::Beta as First;
                    let answer=First::decode(" x:4 ");
                    assert!(answer.is_some());
                }
            }
        "#,
        );
        let items = plan(
            &files,
            "rust",
            GOAL,
            &failure("unittests src/lib.rs::beta::nested::edge"),
        )
        .expect("plan");
        assert_eq!(items[0].path, "src/beta.rs");
        assert!(items[0].expression.is_some());
        assert_eq!(items.iter().filter(|i| i.expression.is_some()).count(), 1);
    }

    #[test]
    fn foreign_imports_strings_and_duplicate_impls_do_not_authorize_focused_edits() {
        let mut files = fixture();
        for body in [
            r#"use external::Alpha; assert!(Alpha::decode(" item ").is_none());"#,
            r#"assert!(external::Beta::decode(" x ").is_none());"#,
            r#"assert_eq!("Alpha::decode(123)", "Beta::decode()");"#,
            r#"assert!(false, "{}", Alpha::decode(" item "));"#,
        ] {
            files.insert(
                "tests/request.rs".into(),
                format!("#[test] fn edge(){{{body}}}"),
            );
            let t = all(&files, "rust", GOAL, &failure("tests/request.rs::edge")).expect("targets");
            assert!(t.iter().all(|i| i.expression.is_none()), "{body}");
        }
        let mut files = fixture();
        files.insert("src/beta.rs".into(), files["src/alpha.rs"].clone());
        let items =
            all(&files, "rust", GOAL, &failure("tests/request.rs::edge")).expect("ambiguous");
        assert!(items.iter().all(|i| i.expression.is_none()));
    }

    #[test]
    fn separate_methods_in_one_file_have_distinct_retry_limits() {
        let mut files = fixture();
        let other = files.remove("src/beta.rs").expect("beta");
        files
            .get_mut("src/alpha.rs")
            .expect("alpha")
            .push_str(&other);
        let targets =
            all(&files, "rust", GOAL, &failure("tests/request.rs::edge")).expect("indexed");
        assert_eq!(
            targets
                .iter()
                .map(Target::key)
                .collect::<BTreeSet<_>>()
                .len(),
            2
        );
        let focused = targets
            .iter()
            .find(|t| t.expression.is_some())
            .expect("focus");
        let next = focused
            .expression
            .as_ref()
            .expect("edit")
            .replace(focused, &files, "raw.trim()")
            .expect("replace");
        assert_eq!(
            next[&focused.path],
            files[&focused.path].replacen("raw.split_once", "raw.trim().split_once", 1)
        );
    }
}
