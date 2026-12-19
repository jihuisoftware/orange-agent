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
    let lines: Vec<_> = outcome.diagnostics.lines().collect();
    for item in &ast.items {
        let Item::Fn(f) = item else { continue };
        let name = f.sig.ident.to_string();
        if !f.attrs.iter().any(|a| a.path().is_ident("test"))
            || !outcome
                .cases
                .iter()
                .any(|(id, ok)| !ok && id == &format!("{path}::{name}"))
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
            let Some(observed) = lines.windows(4).find(|w| {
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
            let Some(index) = graph.resolve(path, &route, false) else {
                continue;
            };
            let sample = inputs.entry(index).or_default();
            let result = call.args.len() == 1
                && matches!(args.first(), Some(Expr::Call(_)))
                && matches!(args.get(1),Some(Expr::Call(expected)) if matches!(expected.func.as_ref(),Expr::Path(p) if p.path.is_ident("Ok")))
                && observed[2].trim_start().starts_with("left: Err(")
                && observed[3].trim_start().starts_with("right: Ok(");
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
