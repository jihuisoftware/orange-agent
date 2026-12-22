//! Deliberately narrow top-level Dart index. Only the returned expression is
//! replaceable. Imports, declarations, scopes and other statements stay intact.
use super::*;
pub(super) mod numeric;
use std::ops::Range;

fn name(s: &str) -> bool {
    s.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_')
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}
fn step(line: &str, mut depth: usize) -> Option<usize> {
    let mut quote = None;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        if let Some(q) = quote {
            if c == '\\' {
                chars.next()?;
            } else if c == q {
                quote = None;
            }
        } else {
            match c {
                '/' if chars.peek() == Some(&'/') => break,
                '\'' | '"' => quote = Some(c),
                '{' => depth += 1,
                '}' => depth = depth.checked_sub(1)?,
                _ => (),
            }
        }
    }
    quote.is_none().then_some(depth)
}

fn expression(source: &str) -> Option<(&str, Range<usize>, usize)> {
    let head = source.lines().next()?;
    if head.starts_with(char::is_whitespace) || head.starts_with('/') || head.len() > 512 {
        return None;
    }
    let closing = head.find(')')? + 1;
    let signature = &head[..closing];
    let symbol = targets::dart_name(signature)?;
    if !name(symbol) || signature.contains("//") || signature.contains(['\'', '"', '\\', '@']) {
        return None;
    }
    let rest = source[closing..].trim_start();
    let (body, block) = if let Some(b) = rest.strip_prefix("=>") {
        (b, false)
    } else {
        let b = rest
            .strip_prefix('{')?
            .trim_start()
            .strip_prefix("return")?;
        if !b.starts_with(char::is_whitespace) {
            return None;
        }
        (b, true)
    };
    let start = source.len() - body.len();
    let stop = start + body.find(';')?;
    if stop > 1850
        || source[start..stop].contains(['{', '}'])
        || source[start..stop].contains("//")
        || source[start..stop].contains("=>")
    {
        return None;
    }
    let tail = &source[stop + 1..];
    let end = if block {
        let trailing = tail.trim_start().strip_prefix('}')?;
        source.len() - trailing.len()
    } else {
        stop + 1
    };
    if !source[end..].split('\n').next()?.trim().is_empty() {
        return None;
    }
    Some((symbol, start..stop, end))
}

pub(super) fn index(text: &str, mut add: impl FnMut(String, usize, Range<usize>, usize)) {
    if text.contains("/*") || text.contains("\"\"\"") || text.contains("'''") || text.contains("${")
    {
        return;
    }
    let (mut base, mut depth, mut skip) = (0, 0, 0);
    for row in text.split_inclusive('\n') {
        if depth == 0
            && base >= skip
            && let Some((sym, span, end)) = expression(&text[base..])
        {
            skip = base + end;
            add(
                sym.into(),
                base,
                (base + span.start)..(base + span.end),
                skip,
            );
        }
        let Some(level) = step(row, depth) else {
            return;
        };
        depth = level;
        base += row.len();
    }
}

/// Missing imports must be proven by the SDK and by a simple typed forwarding
/// call in existing production code. Never infer file paths from test strings.
pub(super) fn inferred(files: &Files, issues: &[runner::compiler::Issue]) -> create::Request {
    let mut modules: BTreeMap<(String, String), String> = BTreeMap::new();
    for issue in issues {
        let path = &issue.path;
        if issue.summary.split_whitespace().nth(1) != Some("uri_does_not_exist")
            || !path.starts_with("lib/")
            || path.ends_with("_test.dart")
        {
            continue;
        }
        let Some(source) = files.get(path) else {
            continue;
        };
        let Some(token) = source.get(issue.span.clone()) else {
            continue;
        };
        let file = token.trim_matches(['\'', '"']);
        if !(token == format!("'{file}'") || token == format!("\"{file}\""))
            || file.contains('/')
            || !file.ends_with(".dart")
        {
            continue;
        }
        let Some((base, _)) = path.rsplit_once('/') else {
            continue;
        };
        let dest = format!("{base}/{file}");
        if module_path(&dest, "dart").is_none()
            || files.keys().any(|p| p.eq_ignore_ascii_case(&dest))
        {
            continue;
        }
        let line = source[issue.span.end..]
            .lines()
            .next()
            .unwrap_or_default()
            .trim();
        if !source[..issue.span.start]
            .rsplit('\n')
            .next()
            .is_some_and(|s| s.trim() == "import")
        {
            continue;
        }
        let Some(alias) = line
            .strip_prefix("as ")
            .and_then(|s| s.strip_suffix(';'))
            .map(str::trim)
            .filter(|s| name(s))
        else {
            continue;
        };
        // A shared import prefix cannot identify the module that owns a call.
        let mut words = source
            .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
            .filter(|s| !s.is_empty())
            .peekable();
        let mut bindings = 0;
        while let Some(word) = words.next() {
            if word == "as" && words.peek() == Some(&alias) {
                bindings += 1;
            }
        }
        if bindings != 1 {
            continue;
        }
        let mut defs = vec![];
        targets::index_source(path, source, "dart", &mut defs);
        for t in defs {
            let Some((head, args)) = t.definition.split_once('(') else {
                continue;
            };
            let Some((parameters, _)) = args.split_once(')') else {
                continue;
            };
            let Some((ret, _)) = head.trim().rsplit_once(' ') else {
                continue;
            };
            let Some((call, passed)) = source[t.body.clone()]
                .trim()
                .strip_suffix(')')
                .and_then(|s| s.split_once('('))
            else {
                continue;
            };
            let Some(symbol) = call
                .strip_prefix(alias)
                .and_then(|s| s.strip_prefix('.'))
                .filter(|s| name(s))
            else {
                continue;
            };
            let params: Vec<_> = parameters
                .split(',')
                .filter(|s| !s.trim().is_empty())
                .collect();
            let values: Vec<_> = passed.split(',').filter(|s| !s.trim().is_empty()).collect();
            if params.len() != values.len()
                || !params.iter().zip(values).all(|(p, v)| {
                    let mut parts = p.split_whitespace();
                    parts.next().is_some()
                        && parts.next() == Some(v.trim())
                        && parts.next().is_none()
                        && name(v.trim())
                })
            {
                continue;
            }
            let sig = format!("{ret} {symbol}({parameters})");
            if create::signature(&sig, "dart").is_err()
                || modules
                    .insert((dest.clone(), symbol.into()), sig.clone())
                    .is_some_and(|prior| prior != sig)
            {
                return create::Request::new();
            }
        }
    }
    let mut req = create::Request::new();
    for ((path, _), sig) in modules {
        req.entry(path).or_default().push(sig);
    }
    req
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn single_return_ranges_never_swallow_the_surrounding_block() {
        let source = "// 🍊\r\nint size(String s) {\r\n  return s.trim();\r\n}\r\nint keep(int x) =>\r\n    x;\r\n";
        let mut targets = vec![];
        targets::index_source("lib/util.dart", source, "dart", &mut targets);
        assert_eq!(targets.len(), 2);
        let files = Files::from([("lib/util.dart".into(), source.into())]);
        let edited = targets[0]
            .replace(
                &files,
                "int size(String s) { return s.trim().length; }",
                "dart",
            )
            .unwrap();
        assert_eq!(
            edited["lib/util.dart"],
            source.replace("s.trim()", "s.trim().length")
        );
        for raw in [
            "int size(String s) { return s.length; print(s); }",
            "int size(String s){ return File(s); }",
            "int other(String s) => 2;",
        ] {
            assert!(targets[0].replace(&files, raw, "dart").is_none());
        }
    }
    #[test]
    fn nonproduction_or_ambiguous_code_is_not_a_target() {
        for source in [
            "class C {\nint f(int n) => n;\n}",
            "void main(){\nint f(int x)=>x;\n}",
            "int f(int n){ print(n);return n;}",
            "int f(int n){ return n; throw 5; }",
            "int f(int n)=>n; int keep()=>2;",
            "/*\nint f()=>0;\n*/",
        ] {
            let mut found = vec![];
            targets::index_source("lib/a.dart", source, "dart", &mut found);
            assert!(found.is_empty(), "{source}");
        }
    }

    #[test]
    fn inferred_module_requires_one_unambiguous_production_import() {
        let src = "import 'rules.dart' as rules;\nint twice(int n) => rules.doubleIt(n);\n";
        let infer = |path: &str, text: &str, code: &str| {
            let files = Files::from([(path.to_owned(), text.to_owned())]);
            let issue = runner::compiler::Issue {
                path: path.into(),
                span: 7..text.find(" as ").unwrap(),
                summary: format!("{path}:1:8 {code} missing"),
                suggestions: vec![],
            };
            inferred(&files, &[issue])
        };
        let code = "uri_does_not_exist";
        assert_eq!(
            infer("lib/src/a.dart", src, code)["lib/src/rules.dart"],
            ["int doubleIt(int n)"]
        );
        assert!(infer("test/a.dart", src, code).is_empty());
        assert!(infer("lib/a_test.dart", src, code).is_empty());
        assert!(infer("lib/a.dart", src, "some_other_code uri_does_not_exist").is_empty());
        for other in [
            src.replace("rules.dart", "../rules.dart"),
            src.replace("doubleIt(n)", "doubleIt(0)"),
            src.replace("int twice", "import 'extra.dart' as rules;\nint twice"),
            format!("{src}String wrong(String n) => rules.doubleIt(n);"),
        ] {
            assert!(infer("lib/a.dart", &other, code).is_empty(), "{other}");
        }
    }
}
