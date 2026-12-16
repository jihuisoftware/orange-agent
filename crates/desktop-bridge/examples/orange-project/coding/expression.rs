//! Retry a Rust edit at a return value or an unambiguous integer conversion.
//! The runner owns the source range. The model supplies only a value.
use super::{Files, literals, targets::Target};
use std::{collections::BTreeSet, ops::Range};
use syn::{Expr, Stmt, spanned::Spanned, visit::Visit};

#[cfg(test)]
mod tests;

#[derive(Clone, Debug)]
pub(super) struct Edit {
    span: Range<usize>,
    original: String,
    variables: BTreeSet<String>,
    pub prompt: String,
    operand: Option<String>,
}

#[derive(Default)]
struct Names(BTreeSet<String>);
impl<'a> Visit<'a> for Names {
    fn visit_expr_path(&mut self, node: &'a syn::ExprPath) {
        if let Some(name) = node.path.get_ident() {
            self.0.insert(name.to_string());
        }
    }
}

fn fragment(source: &str, item: &impl Spanned) -> Option<String> {
    let text = source.get(item.span().byte_range())?;
    (text.len() <= 384 && !text.contains(['\n', '\r'])).then(|| text.to_owned())
}

// Do not turn a value-only retry into a new block, branch, assignment or macro.
// The existing body guard also runs on the reconstructed function.
fn simple_value(expr: &Expr) -> bool {
    match expr {
        Expr::Path(_) | Expr::Lit(_) => true,
        Expr::MethodCall(m) => simple_value(&m.receiver) && m.args.iter().all(simple_value),
        Expr::Call(c) => {
            matches!(c.func.as_ref(), Expr::Path(_)) && c.args.iter().all(simple_value)
        }
        Expr::Cast(c) => simple_value(&c.expr),
        Expr::Field(f) => simple_value(&f.base),
        Expr::Paren(p) => simple_value(&p.expr),
        Expr::Try(t) => simple_value(&t.expr),
        Expr::Reference(r) => r.mutability.is_none() && simple_value(&r.expr),
        Expr::Unary(u) => simple_value(&u.expr),
        Expr::Binary(b) => {
            !matches!(
                b.op,
                syn::BinOp::AddAssign(_)
                    | syn::BinOp::SubAssign(_)
                    | syn::BinOp::MulAssign(_)
                    | syn::BinOp::DivAssign(_)
                    | syn::BinOp::RemAssign(_)
                    | syn::BinOp::BitXorAssign(_)
                    | syn::BinOp::BitAndAssign(_)
                    | syn::BinOp::BitOrAssign(_)
                    | syn::BinOp::ShlAssign(_)
                    | syn::BinOp::ShrAssign(_)
            ) && simple_value(&b.left)
                && simple_value(&b.right)
        }
        _ => false,
    }
}

struct CountOperand<'s> {
    source: &'s str,
    operand: &'s str,
    count: usize,
}
impl<'a> Visit<'a> for CountOperand<'_> {
    fn visit_expr(&mut self, e: &'a Expr) {
        if self.source.get(e.span().byte_range()) == Some(self.operand) {
            self.count += 1;
        }
        syn::visit::visit_expr(self, e);
    }
}

impl Edit {
    pub fn plan(target: &Target, goal: &str) -> Option<Self> {
        let source = &target.definition;
        let f = syn::parse_str::<syn::ItemFn>(source).ok()?;
        let syn::ReturnType::Type(_, ty) = &f.sig.output else {
            return None;
        };
        let task = super::clauses(goal, &target.symbol);
        let tail = match f.block.stmts.last()? {
            Stmt::Expr(Expr::Return(r), _) => r.expr.as_deref()?,
            Stmt::Expr(v, None) => v,
            _ => return None,
        };
        let mut value = tail;
        let mut result = fragment(source, ty.as_ref())?;
        let mut operand = None;
        if literals::bound_requested(&task) {
            let mut candidates = f
                .block
                .stmts
                .iter()
                .filter_map(|s| {
                    let Stmt::Local(local) = s else { return None };
                    Some(local.init.as_ref()?.expr.as_ref())
                })
                .chain(std::iter::once(tail))
                .filter(|v| matches!(v, Expr::Cast(_)));
            if let Some(v @ Expr::Cast(cast)) = candidates.next()
                && candidates.next().is_none()
                && let Some(name) = literals::integer_name(cast)
            {
                value = v;
                result = name.to_string();
                operand = Some(fragment(source, cast.expr.as_ref())?);
            }
        }
        let original = fragment(source, value)?;
        if !simple_value(value) {
            return None;
        }
        let mut names = Names::default();
        names.visit_expr(value);
        let mut vars = std::collections::BTreeMap::new();
        for param in &f.sig.inputs {
            if let syn::FnArg::Typed(arg) = param
                && let syn::Pat::Ident(id) = arg.pat.as_ref()
            {
                let key = id.ident.to_string();
                if names.0.contains(&key) {
                    vars.insert(
                        key.clone(),
                        format!("{key}: {}", fragment(source, arg.ty.as_ref())?),
                    );
                }
            }
        }
        for stmt in f
            .block
            .stmts
            .iter()
            .take_while(|s| s.span().byte_range().end <= value.span().byte_range().start)
        {
            if let Stmt::Local(local) = stmt
                && let syn::Pat::Ident(id) = &local.pat
            {
                let key = id.ident.to_string();
                if names.0.contains(&key) {
                    vars.insert(key.clone(), key);
                }
            }
        }
        if vars.is_empty() || vars.len() > 6 {
            return None;
        }
        let variables = vars.values().cloned().collect::<Vec<_>>().join(", ");
        let context = if operand.is_some()
            && !std::ptr::eq(tail, value)
            && task.contains(&format!("{result}::MAX"))
        {
            format!("Use {result}::try_from. Use {result}::MAX on overflow.")
        } else if operand.is_some() {
            "Use TryFrom and unwrap_or.".to_owned()
        } else {
            format!("Original expression: {original}")
        };
        let prompt = format!(
            "Variables: {variables}\nRequired type: {result}\nTask: {task}\n{context}\nCorrected expression:"
        );
        let start = f.block.brace_token.span.open().byte_range().start;
        let range = value.span().byte_range();
        let span = range.start.checked_sub(start)?..range.end.checked_sub(start)?;
        Some(Self {
            span,
            original,
            variables: vars.into_keys().collect(),
            prompt,
            operand,
        })
    }

    pub fn method(&self) -> &'static str {
        if self.operand.is_some() {
            "model_conversion"
        } else {
            "model_expression"
        }
    }
    pub fn replace(&self, t: &Target, files: &Files, raw: &str) -> Option<Files> {
        let raw = super::targets::unfence(raw)?;
        let text = raw.strip_suffix(';').unwrap_or(raw).trim();
        let parsed = syn::parse_str::<Expr>(text).ok()?;
        // Some local models return "input = value;". Extract only a single
        // expression for that input. Never execute the assignment.
        let expr = if let Expr::Assign(assign) = &parsed {
            let Expr::Path(lhs) = assign.left.as_ref() else {
                return None;
            };
            if !assign.attrs.is_empty()
                || !lhs.attrs.is_empty()
                || !self.variables.contains(&lhs.path.get_ident()?.to_string())
            {
                return None;
            }
            assign.right.as_ref()
        } else {
            &parsed
        };
        let mut names = Names::default();
        names.visit_expr(expr);
        if !self.variables.is_subset(&names.0) {
            return None;
        }
        if !simple_value(expr) {
            return None;
        }
        if let Some(input) = &self.operand {
            let mut probe = CountOperand {
                source: text,
                operand: input,
                count: 0,
            };
            probe.visit_expr(expr);
            if probe.count != 1 {
                return None;
            }
        }
        let value = text.get(expr.span().byte_range())?;
        if value.len() > 768 {
            return None;
        }
        let mut body = files.get(&t.path)?.get(t.body.clone())?.to_owned();
        if body.get(self.span.clone())? != self.original {
            return None;
        }
        body.replace_range(self.span.clone(), value);
        t.replace(files, &body, "rust")
    }
}
