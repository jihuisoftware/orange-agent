//! An observed Result mismatch may narrow a text parser to its entry point.
//! Bind the assertion to both the failing test id and exact panic location.
use super::*;
use syn::{Lit, Stmt, Token, punctuated::Punctuated};

pub(super) fn observe(
    ast: &syn::File,
    graph: &routes::Routes,
    path: &str,
    outcome: &Outcome,
    inputs: &mut BTreeMap<usize, BTreeSet<String>>,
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
            if !lines.windows(4).any(|w| {
                w[0].starts_with(&format!("thread '{name}'"))
                    && w[0].ends_with(&location)
                    && w[1].starts_with("assertion `left == right` failed")
                    && w[2].trim_start().starts_with("left: Err(")
                    && w[3].trim_start().starts_with("right: Ok(")
            }) {
                continue;
            }
            let Ok(args) = m.parse_body_with(Punctuated::<Expr, Token![,]>::parse_terminated)
            else {
                continue;
            };
            let Some(Expr::Call(call)) = args.first() else {
                continue;
            };
            let Some(Expr::Call(expected)) = args.get(1) else {
                continue;
            };
            if !matches!(expected.func.as_ref(),Expr::Path(p) if p.path.is_ident("Ok")) {
                continue;
            }
            let Some(route) = routes::argument(call) else {
                continue;
            };
            if !shadows.permits(&route) {
                continue;
            }
            let Some(Expr::Lit(v)) = call.args.first() else {
                continue;
            };
            let Lit::Str(value) = &v.lit else { continue };
            let raw = value.value();
            if raw.len() > 256 || raw.trim() == raw || raw.trim().is_empty() {
                continue;
            }
            if let Some(index) = graph.resolve(path, &route, false) {
                inputs.entry(index).or_default().insert(raw.trim().into());
            }
        }
    }
}
