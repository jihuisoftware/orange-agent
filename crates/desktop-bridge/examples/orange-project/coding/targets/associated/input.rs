//! Attribute an observed mismatch to the actual side of an assertion.
//! Bind the assertion to both the failing test id and exact panic location.
use super::*;
use syn::{Lit, Stmt, Token, punctuated::Punctuated};

#[derive(Default)]
pub(super) struct Evidence {
    pub padded: BTreeSet<String>,
    pub text: BTreeSet<usize>,
    pub non_ascii: BTreeSet<usize>,
}

fn actual(expr: &Expr) -> Option<&syn::ExprCall> {
    match expr {
        Expr::Call(call) if call.attrs.is_empty() => Some(call),
        Expr::Paren(p) => actual(&p.expr),
        Expr::MethodCall(m) if m.method == "collect" && m.args.is_empty() && m.attrs.is_empty() => {
            actual(&m.receiver)
        }
        _ => None,
    }
}

pub(super) fn observe(
    ast: &syn::File,
    graph: &routes::Routes,
    path: &str,
    outcome: &Outcome,
    inputs: &mut BTreeMap<usize, Evidence>,
) {
    let Some(relative) = cargo_layout::relative(path) else {
        return;
    };
    let prefix = if let Some(module) = relative
        .strip_prefix("src/")
        .and_then(|s| s.strip_suffix(".rs"))
    {
        let Some(base) = package(path) else { return };
        if module == "main" {
            return;
        }
        let module = module.strip_suffix("/mod").unwrap_or(module);
        let qualified = if module == "lib" {
            String::new()
        } else {
            format!("{}::", module.replace('/', "::"))
        };
        (format!("unittests {base}src/lib.rs"), qualified)
    } else {
        (path.to_owned(), String::new())
    };
    let ctx = Context {
        graph,
        path,
        outcome,
        lines: outcome.diagnostics.lines().collect(),
        target: prefix.0,
    };
    ctx.inspect(&ast.items, &prefix.1, false, inputs);
}

struct Context<'a> {
    graph: &'a routes::Routes,
    path: &'a str,
    outcome: &'a Outcome,
    lines: Vec<&'a str>,
    target: String,
}

// Inline test modules are not production modules. Only follow an explicit
// parent path or an unambiguous import from the parent, never an item
// declared in the test module. Unrecognized imports make the route ambiguous.
fn parent_route(items: &[Item], route: &[String]) -> Option<Vec<String>> {
    let (head, tail) = route.split_first()?;
    if head == "super" && !tail.is_empty() {
        return Some(tail.to_vec());
    }
    if head == "crate" {
        return Some(route.to_vec());
    }
    let mut via_parent = false;
    for item in items {
        match item {
            Item::Fn(f) if f.sig.ident != head => (),
            Item::Use(u) if u.attrs.is_empty() && u.leading_colon.is_none() => {
                let UseTree::Path(p) = &u.tree else {
                    return None;
                };
                if p.ident != "super" {
                    return None;
                }
                match p.tree.as_ref() {
                    UseTree::Glob(_) => via_parent = true,
                    UseTree::Name(n) if n.ident == head => via_parent = true,
                    UseTree::Name(_) => (),
                    _ => return None,
                }
            }
            _ => return None,
        }
    }
    via_parent.then(|| route.to_vec())
}

impl Context<'_> {
    fn inspect(
        &self,
        items: &[Item],
        prefix: &str,
        nested: bool,
        inputs: &mut BTreeMap<usize, Evidence>,
    ) {
        let path = self.path;
        for item in items {
            if let Item::Mod(m) = item
                && !nested
                && let Some((_, inner)) = &m.content
                && m.attrs.iter().all(|a| {
                    a.path().is_ident("doc")
                        || (a.path().is_ident("cfg")
                            && a.parse_args::<syn::Ident>().is_ok_and(|i| i == "test"))
                })
            {
                self.inspect(inner, &format!("{prefix}{}::", m.ident), true, inputs);
            }
            let Item::Fn(f) = item else { continue };
            let name = format!("{prefix}{}", f.sig.ident);
            if !f.attrs.iter().any(|a| a.path().is_ident("test"))
                || !self
                    .outcome
                    .cases
                    .iter()
                    .any(|(id, ok)| !ok && id == &format!("{}::{name}", self.target))
            {
                continue;
            }
            let mut shadows = routes::Shadows::default();
            shadows.visit_block(&f.block);
            for stmt in &f.block.stmts {
                let m = match stmt {
                    Stmt::Macro(s) => &s.mac,
                    Stmt::Expr(Expr::Macro(s), _) => &s.mac,
                    _ => continue,
                };
                if !m.path.is_ident("assert_eq") {
                    continue;
                }
                let span = m.path.span().start();
                let location = format!(" panicked at {path}:{}:{}:", span.line, span.column + 1);
                let Some(observed) = self.lines.windows(4).find(|w| {
                    w[0].starts_with(&format!("thread '{name}'"))
                        && w[0].ends_with(&location)
                        && w[1].starts_with("assertion `left == right` failed")
                        && w[2].trim_start().starts_with("left: ")
                        && w[3].trim_start().starts_with("right: ")
                }) else {
                    continue;
                };
                let Ok(args) = m.parse_body_with(Punctuated::<Expr, Token![,]>::parse_terminated)
                else {
                    continue;
                };
                let Some(call) = args.first().and_then(actual) else {
                    continue;
                };
                let Expr::Path(func) = call.func.as_ref() else {
                    continue;
                };
                if func.qself.is_some() || !func.attrs.is_empty() || call.args.len() > 16 {
                    continue;
                }
                let Some(route) = routes::parts(&func.path) else {
                    continue;
                };
                if !shadows.permits(&route) {
                    continue;
                }
                let route = if nested {
                    let Some(parent) = parent_route(items, &route) else {
                        continue;
                    };
                    parent
                } else {
                    route
                };
                let Some(index) = self.graph.resolve(path, &route, false) else {
                    continue;
                };
                let sample = inputs.entry(index).or_default();
                let is_success = |variant: &str| {
                    matches!(args.get(1),Some(Expr::Call(expected)) if
                expected.args.len()==1 && matches!(expected.func.as_ref(),Expr::Path(p) if p.path.is_ident(variant)))
                };
                let left = observed[2].trim_start();
                let right = observed[3].trim_start();
                let result = call.args.len() == 1
                    && matches!(args.first(), Some(Expr::Call(_)))
                    && ((is_success("Ok")
                        && left.starts_with("left: Err(")
                        && right.starts_with("right: Ok("))
                        || (is_success("Some")
                            && left == "left: None"
                            && right.starts_with("right: Some(")));
                for (i, arg) in call.args.iter().enumerate() {
                    let Expr::Lit(literal) = arg else { continue };
                    let Lit::Str(s) = &literal.lit else { continue };
                    let raw = s.value();
                    if raw.len() > 256 {
                        continue;
                    }
                    sample.text.insert(i);
                    if !raw.is_ascii() {
                        sample.non_ascii.insert(i);
                    }
                    if result && raw.trim() != raw && !raw.trim().is_empty() {
                        sample.padded.insert(raw.trim().into());
                    }
                }
            }
        }
    }
}
