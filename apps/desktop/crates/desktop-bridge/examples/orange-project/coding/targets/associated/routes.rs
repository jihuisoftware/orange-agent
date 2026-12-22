//! Follow transparent Rust helpers from a failing assertion to an indexed
//! production function. Only a single unchanged argument can cross a hop.
use super::super::{Files, ordinary};
use super::{BTreeMap, BTreeSet, Expr, Item, Target, UseTree, Visit, cargo_layout, package};
use syn::{FnArg, Pat, Stmt};

type Name = Vec<String>;
type Edges = BTreeMap<Name, Option<Name>>;

#[derive(Default)]
pub(super) struct Routes {
    imports: Edges,
    forward: Edges,
    leaves: BTreeMap<Name, Option<usize>>,
    library: String,
}

fn unique<T>(map: &mut BTreeMap<Name, Option<T>>, key: Name, value: Option<T>) {
    map.entry(key)
        .and_modify(|old| *old = None)
        .or_insert(value);
}

pub(super) fn parts(path: &syn::Path) -> Option<Name> {
    (path.leading_colon.is_none()
        && path.segments.len() <= 16
        && path.segments.iter().all(|s| s.arguments.is_empty()))
    .then(|| path.segments.iter().map(|s| s.ident.to_string()).collect())
}

fn child(scope: &[String], ident: impl ToString) -> Name {
    let mut path = scope.to_vec();
    path.push(ident.to_string());
    path
}

fn module(path: &str) -> Option<Name> {
    let relative = cargo_layout::relative(path)?;
    if relative.starts_with("tests/") {
        return Some(vec![relative.into()]);
    }
    let name = relative.strip_prefix("src/")?.strip_suffix(".rs")?;
    let mut result = vec!["lib".into()];
    if name != "lib" {
        result.extend(
            name.strip_suffix("/mod")
                .unwrap_or(name)
                .split('/')
                .map(String::from),
        );
    }
    Some(result)
}

// Paths in use items without self/super are crate-root or external. Accept
// the crate name in integration tests, never resolve a dependency by its tail.
fn qualify(scope: &[String], library: &str, path: &[String], import: bool) -> Option<Name> {
    let (first, tail) = path.split_first()?;
    let mut base = scope.to_vec();
    let mut rest = tail;
    match first.as_str() {
        "self" => (),
        "crate" => base.truncate(1),
        "super" => {
            base.pop()?;
            while rest.first().is_some_and(|s| s == "super") {
                base.pop()?;
                rest = &rest[1..];
            }
            if base.is_empty() {
                return None;
            }
        }
        head if head == library && scope[0] != "lib" => base = vec!["lib".into()],
        _ if !import => rest = path,
        _ => return None,
    }
    base.extend_from_slice(rest);
    Some(base)
}

fn bind(tree: &UseTree, prefix: &mut Name, scope: &Name, library: &str, aliases: &mut Edges) {
    let (name, alias) = match tree {
        UseTree::Path(p) => {
            prefix.push(p.ident.to_string());
            bind(&p.tree, prefix, scope, library, aliases);
            prefix.pop();
            return;
        }
        UseTree::Group(g) => {
            for item in &g.items {
                bind(item, prefix, scope, library, aliases);
            }
            return;
        }
        UseTree::Name(n) => (&n.ident, &n.ident),
        UseTree::Rename(n) => (&n.ident, &n.rename),
        UseTree::Glob(_) => return,
    };
    let path = child(prefix, name);
    unique(
        aliases,
        child(scope, alias),
        qualify(scope, library, &path, true),
    );
}

// Only explicitly exported names participate in a local glob. Never infer
// the contents of another glob or an undeclared dependency.
fn exported(tree: &UseTree, names: &mut BTreeSet<String>) {
    match tree {
        UseTree::Path(path) => exported(&path.tree, names),
        UseTree::Group(group) => {
            for entry in &group.items {
                exported(entry, names)
            }
        }
        UseTree::Rename(rename) => {
            names.insert(rename.rename.to_string());
        }
        UseTree::Name(name) if name.ident != "self" => {
            names.insert(name.ident.to_string());
        }
        _ => (),
    }
}

fn binding(pat: &Pat) -> Option<&syn::Ident> {
    let Pat::Ident(id) = pat else { return None };
    (id.by_ref.is_none()
        && id.mutability.is_none()
        && id.subpat.is_none()
        && ordinary(&id.attrs)
        && !id.ident.to_string().starts_with("r#"))
    .then_some(&id.ident)
}

fn unchanged(expr: &Expr, name: &syn::Ident) -> bool {
    matches!(expr, Expr::Path(path) if path.qself.is_none() && ordinary(&path.attrs)
        && path.path.is_ident(name))
}

// Admit only a straight chain of immutable names, each used exactly once.
// An optional final binding may name the result of the forwarded expression.
fn forwarding(f: &syn::ItemFn) -> Option<Name> {
    if !ordinary(&f.attrs)
        || f.sig.unsafety.is_some()
        || f.sig.abi.is_some()
        || !f.sig.generics.params.is_empty()
        || f.sig.inputs.len() != 1
    {
        return None;
    }
    let FnArg::Typed(arg) = f.sig.inputs.first()? else {
        return None;
    };
    let mut input = binding(&arg.pat)?;
    let [locals @ .., Stmt::Expr(body, semi)] = f.block.stmts.as_slice() else {
        return None;
    };
    if !ordinary(&arg.attrs)
        || locals.len() > 4
        || (semi.is_some() && !matches!(body, Expr::Return(_)))
    {
        return None;
    }
    let mut names = vec![input];
    let mut node = body;
    for (i, stmt) in locals.iter().enumerate() {
        let Stmt::Local(local) = stmt else {
            return None;
        };
        let name = binding(&local.pat)?;
        let init = local.init.as_ref()?;
        if !ordinary(&local.attrs) || init.diverge.is_some() || names.contains(&name) {
            return None;
        }
        if unchanged(&init.expr, input) {
            input = name;
            names.push(name);
        } else if i + 1 == locals.len() && unchanged(body, name) {
            node = &init.expr;
        } else {
            return None;
        }
    }
    loop {
        if !ordinary(match node {
            Expr::Return(r) => &r.attrs,
            Expr::Paren(p) => &p.attrs,
            Expr::MethodCall(m) => &m.attrs,
            Expr::Call(c) => &c.attrs,
            _ => return None,
        }) {
            return None;
        }
        node = match node {
            Expr::Return(r) => r.expr.as_deref()?,
            Expr::Paren(p) => &p.expr,
            Expr::MethodCall(m)
                if m.args.is_empty()
                    && m.turbofish.is_none()
                    && matches!(
                        m.method.to_string().as_str(),
                        "is_some" | "is_ok" | "is_none" | "is_err"
                    ) =>
            {
                &m.receiver
            }
            Expr::Call(call) if call.args.len() == 1 => {
                let Expr::Path(callee) = call.func.as_ref() else {
                    return None;
                };
                if !unchanged(call.args.first()?, input)
                    || !ordinary(&callee.attrs)
                    || callee.qself.is_some()
                    || names.iter().any(|name| callee.path.is_ident(*name))
                {
                    return None;
                }
                return parts(&callee.path);
            }
            _ => return None,
        };
    }
}

impl Routes {
    pub(super) fn build(
        files: &Files,
        modules: &BTreeSet<String>,
        base: &str,
        library: &str,
        targets: &[Target],
    ) -> Self {
        let mut graph = Self {
            library: library.into(),
            ..Self::default()
        };
        // Test and library roots are separate crates. Mixed binary/library
        // packages need distinct module ownership before following helpers.
        if library.is_empty()
            || modules.contains(&format!("{base}src/main.rs"))
            || !modules.contains(&format!("{base}src/lib.rs"))
        {
            return graph;
        }
        let mut globs = Vec::new();
        let mut exports: BTreeMap<Name, BTreeSet<String>> = BTreeMap::new();
        for (file, text) in files {
            if package(file) != Some(base)
                || (!modules.contains(file)
                    && !cargo_layout::relative(file).is_some_and(|p| p.starts_with("tests/")))
            {
                continue;
            }
            let Some(scope) = module(file) else { continue };
            let Ok(ast) = syn::parse_file(text) else {
                continue;
            };
            if !super::super::file_attributes(file, &ast.attrs) {
                continue;
            }
            let declared: BTreeSet<_> = ast
                .items
                .iter()
                .filter_map(|item| match item {
                    Item::Mod(m) if m.content.is_none() && ordinary(&m.attrs) => {
                        Some(m.ident.to_string())
                    }
                    _ => None,
                })
                .collect();
            for item in &ast.items {
                match item {
                    Item::Use(u) if ordinary(&u.attrs) && u.leading_colon.is_none() => {
                        // Public one-level re-exports of names from declared
                        // local modules (also common in edition 2015 crates).
                        if let UseTree::Path(p) = &u.tree
                            && matches!(*p.tree, UseTree::Glob(_))
                            && matches!(u.vis, syn::Visibility::Public(_))
                            && declared.contains(&p.ident.to_string())
                        {
                            globs.push((scope.clone(), child(&scope, &p.ident)));
                        }
                        if matches!(u.vis, syn::Visibility::Public(_)) {
                            exported(&u.tree, exports.entry(scope.clone()).or_default());
                        }
                        bind(&u.tree, &mut vec![], &scope, library, &mut graph.imports);
                    }
                    Item::Struct(s)
                        if matches!(s.vis, syn::Visibility::Public(_))
                            && s.attrs.iter().all(|a| {
                                a.path().is_ident("derive") || ordinary(std::slice::from_ref(a))
                            }) =>
                    {
                        exports
                            .entry(scope.clone())
                            .or_default()
                            .insert(s.ident.to_string());
                    }
                    Item::Fn(f) => {
                        if matches!(f.vis, syn::Visibility::Public(_)) && ordinary(&f.attrs) {
                            exports
                                .entry(scope.clone())
                                .or_default()
                                .insert(f.sig.ident.to_string());
                        }
                        if let Some(call) = forwarding(f) {
                            unique(
                                &mut graph.forward,
                                child(&scope, &f.sig.ident),
                                qualify(&scope, library, &call, false),
                            );
                        }
                    }
                    _ => (),
                }
            }
        }
        for (to, from) in globs {
            if let Some(symbols) = exports.get(&from) {
                for symbol in symbols {
                    unique(
                        &mut graph.imports,
                        child(&to, symbol),
                        Some(child(&from, symbol)),
                    );
                }
            }
        }
        for (idx, t) in targets.iter().enumerate() {
            if package(&t.path) != Some(base) {
                continue;
            }
            let Some(mut path) = module(&t.path) else {
                continue;
            };
            if let Some(owner) = &t.owner {
                path.push(owner.clone())
            }
            path.push(t.symbol.clone());
            unique(&mut graph.leaves, path, Some(idx));
        }
        graph
    }

    pub(super) fn trace(&self, path: &str, call: &[String]) -> Option<usize> {
        self.resolve(path, call, true)
    }

    // A failed assertion with a known coordinate can also bind a direct
    // call. Ordinary relevance ranking continues to require a forwarder.
    pub(super) fn resolve(
        &self,
        path: &str,
        call: &[String],
        require_forward: bool,
    ) -> Option<usize> {
        let mut current = qualify(&module(path)?, &self.library, call, false)?;
        let mut visited = BTreeSet::new();
        let mut forwarded = false;
        for _ in 0..16 {
            if current.len() > 18 || !visited.insert(current.clone()) {
                return None;
            }
            if let Some((prefix, alias)) = (2..=current.len())
                .rev()
                .find_map(|n| self.imports.get(&current[..n]).map(|dest| (n, dest)))
            {
                let mut resolved = alias.clone()?;
                resolved.extend_from_slice(&current[prefix..]);
                current = resolved;
            } else if let Some(next) = self.forward.get(&current) {
                current = next.clone()?;
                forwarded = true;
            } else {
                return if forwarded || !require_forward {
                    self.leaves.get(&current).copied().flatten()
                } else {
                    None
                };
            }
        }
        None
    }
}

// Avoid resolving function calls through bindings local to the test. Reject
// local items rather than letting a same-named helper shadow a nested one.
#[derive(Default)]
pub(super) struct Shadows {
    names: BTreeSet<String>,
    local_items: bool,
}
impl<'ast> Visit<'ast> for Shadows {
    fn visit_pat_ident(&mut self, id: &'ast syn::PatIdent) {
        self.names.insert(id.ident.to_string());
        syn::visit::visit_pat_ident(self, id);
    }
    fn visit_item(&mut self, _: &'ast Item) {
        self.local_items = true;
    }
}
impl Shadows {
    pub(super) fn permits(&self, call: &[String]) -> bool {
        !self.local_items && call.first().is_some_and(|s| !self.names.contains(s))
    }
}
pub(super) fn argument(call: &syn::ExprCall) -> Option<Name> {
    let Expr::Path(p) = call.func.as_ref() else {
        return None;
    };
    if call.args.len() != 1 || p.qself.is_some() || !call.attrs.is_empty() {
        return None;
    }
    parts(&p.path)
}
