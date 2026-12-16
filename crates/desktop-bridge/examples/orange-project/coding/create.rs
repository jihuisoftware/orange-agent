//! Build missing modules from a declared interface. Only function bodies
//! are model output. Paths, declarations and negative tests are host-owned.
use super::*;

pub type Request = BTreeMap<String, Vec<String>>;
pub fn input() -> Result<(String, Request)> {
    let mut buf = String::new();
    std::io::stdin().take(8193).read_to_string(&mut buf)?;
    parse(&buf)
}
pub fn parse(buf: &str) -> Result<(String, Request)> {
    if buf.len() > 8192 {
        return Err("creation request exceeds 8192 bytes".into());
    }
    let mut lines = buf.lines();
    let goal = lines.next().ok_or("missing goal")?.trim();
    if goal.is_empty() || !safe_text(goal) || goal.len() > 800 {
        return Err("invalid creation goal".into());
    }
    let mut request = Request::new();
    for line in lines.filter(|l| !l.trim().is_empty()) {
        let (path, sig) = line
            .split_once('|')
            .ok_or("expected relative path | signature")?;
        request
            .entry(path.trim().into())
            .or_default()
            .push(sig.trim().into());
    }
    if request.is_empty() {
        return Err("no new file requested".into());
    }
    Ok((goal.into(), request))
}

pub(super) fn signature(sig: &str, lang: &str) -> Result<String> {
    let s = sig.strip_suffix(';').unwrap_or(sig).trim();
    if s.is_empty()
        || s.len() > 300
        || !s.is_ascii()
        || !safe_text(s)
        || s.contains([';', '{', '}', '/', '=', '!', '#', '"', '\'', '\\'])
    {
        return Err("unsupported function declaration".into());
    }
    if lang == "rust" {
        let f: syn::ItemFn = syn::parse_str(&format!("{s} {{}}"))?;
        if !s.starts_with("pub fn ")||!f.attrs.is_empty()||f.sig.variadic.is_some()
            ||f.sig.inputs.iter().any(|p|!matches!(p,syn::FnArg::Typed(a) if matches!(&*a.pat,syn::Pat::Ident(i) if i.subpat.is_none()))){
            return Err("expected a public Rust function with named arguments".into());
        }
        Ok(format!("{s} {{ unimplemented!() }}\n"))
    } else {
        let name = targets::dart_name(s).ok_or("expected a Dart function signature")?;
        if !s
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b" _<>,?()".contains(&b))
            || !name.starts_with(|c: char| c.is_ascii_alphabetic())
            || !s.ends_with(')')
            || s.matches(')').count() != 1
            || s.split_once('(')
                .is_none_or(|(left, _)| left.split_whitespace().count() != 2)
            || s.split_whitespace().any(|p| {
                matches!(
                    p,
                    "external"
                        | "import"
                        | "export"
                        | "part"
                        | "class"
                        | "get"
                        | "set"
                        | "typedef"
                        | "library"
                )
            })
        {
            return Err("expected a typed Dart function with positional arguments".into());
        }
        Ok(format!(
            "{s} => throw UnsupportedError('missing function');\n"
        ))
    }
}

// Infer exact parameter and return types only from direct, position-preserving
// delegations. Calls in tests or untyped descriptions cannot supply a path.
pub fn inferred(files: &Files, issues: &[runner::compiler::Issue]) -> Request {
    let mut req = Request::new();
    for (path, text) in files {
        if !matches!(
            cargo_layout::relative(path),
            Some("src/lib.rs" | "src/main.rs")
        ) {
            continue;
        }
        let Ok(ast) = syn::parse_file(text) else {
            continue;
        };
        for item in &ast.items {
            let syn::Item::Mod(m) = item else {
                continue;
            };
            if !m.attrs.is_empty()
                || m.content.is_some()
                || !issues.iter().any(|i| {
                    i.path == *path
                        && i.summary.contains(" E0583 ")
                        && i.span.contains(&m.ident.span().byte_range().start)
                })
            {
                continue;
            }
            let Some((src, _)) = path.rsplit_once('/') else {
                continue;
            };
            let target = format!("{src}/{}.rs", m.ident);
            if files.contains_key(&target) || module_path(&target, "rust").is_none() {
                continue;
            }
            let mut declarations = BTreeMap::new();
            for entry in &ast.items {
                let syn::Item::Fn(f) = entry else {
                    continue;
                };
                if !f.attrs.is_empty()
                    || f.sig.unsafety.is_some()
                    || f.sig.abi.is_some()
                    || f.sig.asyncness.is_some()
                    || f.sig.constness.is_some()
                {
                    continue;
                }
                let [syn::Stmt::Expr(syn::Expr::Call(call), None)] = f.block.stmts.as_slice()
                else {
                    continue;
                };
                let syn::Expr::Path(callee) = &*call.func else {
                    continue;
                };
                let mut seg = callee.path.segments.iter();
                let (Some(ns), Some(func), None) = (seg.next(), seg.next(), seg.next()) else {
                    continue;
                };
                if ns.ident!=m.ident||call.args.len()!=f.sig.inputs.len()||!call.args.iter().zip(&f.sig.inputs).all(|(expr,param)|{
                    matches!((expr,param),(syn::Expr::Path(a),syn::FnArg::Typed(p)) if matches!(&*p.pat,syn::Pat::Ident(i) if a.path.is_ident(&i.ident)))
                }){continue;}
                let tail = &text[f.sig.ident.span().byte_range().end
                    ..f.block.brace_token.span.open().byte_range().start];
                let sig = format!("pub fn {}{}", func.ident, tail.trim_end());
                if signature(&sig, "rust").is_err()
                    || declarations
                        .insert(func.ident.to_string(), sig.clone())
                        .is_some_and(|old| old != sig)
                {
                    return Request::new();
                }
            }
            if !declarations.is_empty() {
                req.insert(target, declarations.into_values().collect());
            }
        }
    }
    req
}

pub fn register(path: &str, old: &str, created: impl Iterator<Item = String>) -> Result<String> {
    if !matches!(
        cargo_layout::relative(path),
        Some("src/lib.rs" | "src/main.rs")
    ) {
        return Ok(old.into());
    }
    let mut updated = old.to_string();
    for file in created {
        let Some((prefix, name)) = module_path(&file, "rust") else {
            continue;
        };
        if path != format!("{prefix}src/lib.rs") && path != format!("{prefix}src/main.rs") {
            continue;
        }
        let ast = syn::parse_file(old)?;
        if let Some(m) = ast.items.iter().find_map(|v| match v {
            syn::Item::Mod(m) if m.ident == name => Some(m),
            _ => None,
        }) {
            if !m.attrs.is_empty() || m.content.is_some() {
                return Err("conditional or inline module".into());
            }
        } else {
            let nl = if old.contains("\r\n") { "\r\n" } else { "\n" };
            if !updated.is_empty() && !updated.ends_with('\n') {
                updated.push_str(nl);
            }
            updated.push_str(&format!("pub mod {name};{nl}"));
        }
    }
    if updated.len() > FILE_LIMIT {
        return Err("registration exceeds size limit".into());
    }
    Ok(updated)
}

fn prepare(files: &Files, lang: &str, req: &Request) -> Result<Files> {
    if !(1..=4).contains(&req.len())
        || files.len() + req.len() > MAX_FILES
        || req.values().map(Vec::len).sum::<usize>() > 8
    {
        return Err("expected 1-4 new files and up to 8 functions".into());
    }
    let mut out = files.clone();
    for (path, lines) in req {
        let (prefix, name) =
            module_path(path, lang).ok_or("new production module path required")?;
        if lines.is_empty()
            || files.contains_key(path)
            || out.keys().any(|k| k.eq_ignore_ascii_case(path))
        {
            return Err("new file conflicts with project".into());
        }
        if lang == "rust" {
            let mut lib = format!("{prefix}src/lib.rs");
            let app = format!("{prefix}src/main.rs");
            if !files.contains_key(&lib) {
                lib = app;
            } else if let Some(main) = files.get(&app) {
                let declared = |s: &str| {
                    syn::parse_file(s).is_ok_and(|ast| {
                        ast.items
                            .iter()
                            .any(|i| matches!(i,syn::Item::Mod(m) if m.ident==name))
                    })
                };
                match (declared(&files[&lib]), declared(main)) {
                    (true, false) => (),
                    (false, true) => lib = app,
                    _ => {
                        return Err(
                            "mixed library and application require one explicit module declaration"
                                .into(),
                        );
                    }
                }
            }
            let entry = files.get(&lib).ok_or("unknown package")?;
            if files.contains_key(&format!("{prefix}src/{name}/mod.rs")) {
                return Err("ambiguous module".into());
            }
            out.insert(lib.clone(), register(&lib, entry, req.keys().cloned())?);
        }
        let mut body = String::new();
        for sig in lines {
            body.push_str(&signature(sig, lang)?);
        }
        let mut defs = vec![];
        targets::index_source(path, &body, lang, &mut defs);
        if defs.len() != lines.len()
            || defs
                .iter()
                .map(|t| &t.symbol)
                .collect::<BTreeSet<_>>()
                .len()
                != defs.len()
        {
            return Err("unsupported or duplicate function".into());
        }
        out.insert(path.clone(), body);
    }
    if out.values().map(String::len).sum::<usize>() > TOTAL_LIMIT {
        return Err("source budget".into());
    }
    Ok(out)
}

pub fn valid_file(path: &str, body: &str, lang: &str, trace: &Coding) -> bool {
    if module_path(path, lang).is_none()
        || body.len() > FILE_LIMIT
        || !body.ends_with('\n')
        || body.contains("unimplemented!")
        || body.contains("UnsupportedError")
    {
        return false;
    }
    let mut defs = vec![];
    targets::index_source(path, body, lang, &mut defs);
    let mut seed = String::new();
    let mut cursor = 0;
    for t in &defs {
        let prefix = &body[cursor..t.body.start];
        let sig = if lang == "dart" {
            prefix.trim_end().strip_suffix("=>").unwrap_or("")
        } else {
            prefix
        };
        let Ok(row) = signature(sig.trim(), lang) else {
            return false;
        };
        seed.push_str(&row);
        cursor = t.body.end + usize::from(lang == "dart");
        if body.as_bytes().get(cursor) != Some(&b'\n') {
            return false;
        }
        cursor += 1;
    }
    cursor == body.len()
        && !defs.is_empty()
        && targets::body_changes_only(path, &seed, body, lang, |s| {
            trace.steps.iter().any(|t| {
                t.method == "create"
                    && t.path == path
                    && t.symbol == s
                    && matches!(t.state.as_str(), "generated" | "compiled" | "verified")
            })
        })
}

// A named requirement for a different function can make small models
// implement that behavior twice. Preserve all unnamed constraints.
pub(super) fn scope_goal(goal: &str, symbol: &str, inventory: &[targets::Target]) -> String {
    let mentions = |s: &str, needle: &str| {
        s.split(|c: char| !c.is_alphanumeric() && c != '_')
            .any(|v| v == needle)
    };
    if !mentions(goal, symbol) {
        return goal.into();
    }
    goal.split_inclusive(['。', '；', ';', '!'])
        .flat_map(|s| s.split(". "))
        .filter(|s| {
            mentions(s, symbol) || !inventory.iter().any(|other| mentions(s, &other.symbol))
        })
        .collect::<Vec<_>>()
        .join(". ")
}

pub fn solve(
    root: &Path,
    initial: &Files,
    lang: &str,
    baseline: &Outcome,
    goal: String,
    req: Request,
) -> Result<(Files, Coding, Outcome)> {
    let mut files = prepare(initial, lang, &req)?;
    for path in req.keys() {
        changes::fresh_parent(root, path)?;
    }
    let mut trace = Coding {
        created: BTreeMap::new(),
        goal,
        model_sha256: MODEL.into(),
        suite_sha256: String::new(),
        steps: vec![],
    };
    let blocked = baseline.passed + baseline.failed == 0;
    let start = Instant::now();
    let inventory = targets::all(&files, lang, &trace.goal, baseline)?;
    let mut model = Model::start(root)?;
    let mut generate = |goal: &str, t: &targets::Target, feedback: &str| {
        if read_tree(root, lang)? != *initial {
            return Err("project changed during planning".into());
        }
        let focused = scope_goal(goal, &t.symbol, &inventory);
        model.ask(lang, &focused, t, feedback)
    };
    let result = (|| -> Result<Solution> {
        for (name, lines) in &req {
            for index in 0..lines.len() {
                let mut success = false;
                for _ in 0..3 {
                    if trace.steps.len() >= 12 || start.elapsed() > Duration::from_secs(240) {
                        break;
                    }
                    let mut defs = vec![];
                    targets::index_source(name, &files[name], lang, &mut defs);
                    let mut t = defs
                        .get(index)
                        .ok_or("invalid generated interface")?
                        .clone();
                    let symbols = targets::all(&files, lang, &trace.goal, baseline)?;
                    let info = symbols
                        .iter()
                        .find(|v| v.path == *name && v.symbol == t.symbol)
                        .ok_or("unreachable new function")?;
                    t.tests = info.tests.clone();
                    let answer = generate(
                        &trace.goal,
                        &t,
                        "Implement this new function using the declared signature.",
                    )?;
                    let replacement = t.replace(&files, &answer, lang);
                    success = replacement.is_some();
                    trace.steps.push(Trial {
                        path: name.clone(),
                        method: "create".into(),
                        symbol: t.symbol,
                        state: if success { "generated" } else { "rejected" }.into(),
                        passed: None,
                    });
                    if let Some(next) = replacement {
                        files = next;
                        break;
                    }
                }
                if !success {
                    return Err("no valid implementation for new function".into());
                }
            }
        }
        let (out, issues) = runner::compiler::inspect(&files, lang)?;
        if !issues.is_empty() {
            if !blocked {
                return Err("new module failed to compile".into());
            }
            return compile::repair(&files, lang, baseline, issues, trace, start, &mut generate);
        }
        trace.suite_sha256 = suite(&out)?;
        if !blocked && (suite(baseline)? != trace.suite_sha256 || !improves(baseline, &out)) {
            return Err("new functions regressed the baseline".into());
        }
        let step = trace.steps.last_mut().ok_or("empty creation")?;
        step.passed = Some(out.passed);
        if !out.success() {
            if blocked {
                step.state = "compiled".into();
            }
            return search_with(&files, lang, &out, trace, start, &mut generate);
        }
        let fresh = runner::verify(&files, lang)?;
        if !fresh.success() || suite(&fresh)? != trace.suite_sha256 {
            return Err("fresh check failed".into());
        }
        step.state = "verified".into();
        Ok((files, trace, Some(fresh)))
    })();
    model.stop()?;
    let (candidate, mut trace, verified) = result?;
    let verified = verified.ok_or("creation not verified; no approval")?;
    for name in req.keys() {
        let body = &candidate[name];
        if !valid_file(name, body, lang, &trace) {
            return Err("invalid new source".into());
        }
        trace.created.insert(name.clone(), digest(body));
        let mut defs = vec![];
        targets::index_source(name, body, lang, &mut defs);
        for t in defs {
            let mut control = candidate.clone();
            control
                .get_mut(name)
                .ok_or("source missing")?
                .replace_range(
                    t.body.clone(),
                    if lang == "rust" {
                        "{ panic!(\"missing implementation\") }"
                    } else {
                        " throw UnsupportedError('missing implementation')"
                    },
                );
            let test = runner::verify(&control, lang)?;
            if test.failed == 0 || suite(&test)? != trace.suite_sha256 {
                return Err(format!("tests do not exercise {}", t.key()).into());
            }
            eprintln!(
                "tested creation {} negative control failures={}",
                t.key(),
                test.failed
            );
        }
    }
    Ok((candidate, trace, verified))
}

// Only retry a repeated, simple binary Dart expression. Both operands are
// immutable and all trials pass through the normal body and suite checks.
pub(super) fn arithmetic(expr: &str) -> Vec<String> {
    let fields = expr.split_whitespace().collect::<Vec<_>>();
    let [a, op, b] = fields.as_slice() else {
        return vec![];
    };
    if ![a, b]
        .iter()
        .all(|s| s.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_'))
    {
        return vec![];
    }
    let family: &[&str] = match *op {
        "+" | "-" | "*" | "~/" => &["+", "-", "*", "~/"],
        "<" | ">" | "<=" | ">=" | "==" | "!=" => &["<", "<=", ">", ">=", "==", "!="],
        _ => return vec![],
    };
    family
        .iter()
        .filter(|v| *v != op)
        .map(|v| format!("{a} {v} {b}"))
        .collect()
}
