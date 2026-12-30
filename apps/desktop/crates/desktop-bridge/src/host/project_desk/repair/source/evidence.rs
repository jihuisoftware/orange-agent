//! Local index of executable checks in an already verified package. Test
//! identities affect ranking only. Never parse identifiers out of logs or
//! transmit filenames, test titles, module paths or unselected source.
use super::*;
use crate::host::project_wire::case_id;

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Outcome {
    Passed,
    Unknown,
    Restored,
    Failed,
    Regressed,
}

struct Check<'a> {
    test: &'a str,
    state: Outcome,
    body: String,
}

pub(super) struct Evidence<'a> {
    checks: Vec<Check<'a>>,
    by_symbol: BTreeMap<String, Vec<usize>>,
    imports: BTreeMap<&'a str, BTreeMap<String, BTreeSet<&'a str>>>,
}

pub(super) fn case_name<'a>(row: &'a str, lang: &str) -> Option<&'a str> {
    let row = row.trim_start();
    match lang {
        "python" => row
            .strip_prefix("def ")?
            .split_once('(')
            .map(|(name, _)| name.trim()),
        "rust" => row
            .strip_prefix("fn ")?
            .split_once('(')
            .map(|(name, _)| name.trim()),
        "typescript" => {
            let tail = row.strip_prefix("test(")?.trim_start();
            let quote = tail.chars().next().filter(|q| matches!(q, '\'' | '"'))?;
            tail[1..].split_once(quote).map(|(name, _)| name)
        }
        _ => None,
    }
}

// Resolve module hints lexically against the in-memory inventory only.
// An import never initiates I/O, broadens the approved tree or grants a slot.
fn import_path(test: &str, row: &str, lang: &str) -> Option<String> {
    let row = row.trim();
    match lang {
        "python" => {
            let (module, _) = row.strip_prefix("from ")?.split_once(" import ")?;
            Some(format!("src/{}.py", module.replace('.', "/")))
        }
        "typescript" | "dart" => {
            let literal = row.strip_prefix("import ")?.split(['\'', '"']).nth(1)?;
            if let Some(name) = literal.strip_prefix("package:").filter(|_| lang == "dart") {
                return Some(format!("lib/{}", name.split_once('/')?.1));
            }
            if !literal.starts_with('.') || literal.contains('\\') {
                return None;
            }
            let mut parts = test.split('/').collect::<Vec<_>>();
            parts.pop();
            for part in literal.split('/') {
                match part {
                    "." => (),
                    ".." => {
                        parts.pop()?;
                    }
                    "" => return None,
                    _ => parts.push(part),
                }
            }
            let mut path = parts.join("/");
            if lang == "typescript" && !path.ends_with(".ts") {
                path.push_str(".ts");
            }
            Some(path)
        }
        "rust" => {
            let mut segments = row
                .strip_prefix("use ")?
                .trim_end_matches(';')
                .split("::")
                .collect::<Vec<_>>();
            segments.pop()?;
            if segments.len() < 2 {
                return None;
            }
            Some(format!("src/{}.rs", segments[1..].join("/")))
        }
        _ => None,
    }
}

// Avoid attributing an unqualified call to a module that imported only
// other names. Do not guess across aliases, re-exports or dynamic imports.
fn imported_names<'a>(line: &'a str, lang: &str) -> Vec<&'a str> {
    let row = line.trim().trim_end_matches(';');
    let names = match lang {
        "python" => row
            .split_once(" import ")
            .map(|(_, n)| n.trim_matches(['(', ')'])),
        "rust" => row
            .rsplit_once("::")
            .map(|(_, n)| n.trim_matches(['{', '}'])),
        "typescript" => row
            .split_once('{')
            .and_then(|(_, rest)| rest.split_once('}'))
            .map(|(n, _)| n),
        "dart" if !row.contains(" as ") && !row.contains(" hide ") => {
            if let Some((_, names)) = row.split_once(" show ") {
                Some(names)
            } else {
                return vec!["*"];
            }
        }
        _ => None,
    };
    names
        .into_iter()
        .flat_map(|names| names.split(','))
        .map(str::trim)
        .filter(|n| studio::index::identifier(n))
        .collect()
}

impl<'a> Evidence<'a> {
    pub(super) fn new(
        files: &'a Files,
        r: &Report,
        feedback: &[project_wire::CaseDelta],
    ) -> Result<Self> {
        if !super::feedback::matches_baseline(r, feedback) {
            return Err(stale());
        }
        let lang = r.language.as_str();
        let mut cases = BTreeMap::new();
        for (hash, passed) in &r.baseline.cases {
            let state = match (
                *passed,
                feedback.iter().find(|v| &v.id == hash).map(|v| v.after),
            ) {
                (true, Some(false)) => Outcome::Regressed,
                (false, Some(true)) => Outcome::Restored,
                (true, _) => Outcome::Passed,
                (false, _) => Outcome::Failed,
            };
            // Duplicate short test names cannot identify a failed assertion.
            cases
                .entry(hash.as_str())
                .and_modify(|s| *s = Outcome::Unknown)
                .or_insert(state);
        }
        let outcome = |name: &str| {
            cases
                .get(case_id(lang, name).as_str())
                .copied()
                .unwrap_or(Outcome::Unknown)
        };
        let mut index = Self {
            checks: vec![],
            by_symbol: BTreeMap::new(),
            imports: BTreeMap::new(),
        };
        static CALL: LazyLock<Regex> =
            LazyLock::new(|| Regex::new(r"\b([a-zA-Z_][a-zA-Z_0-9]*)\s*\(").unwrap());
        for (path, text) in files {
            if !path
                .split('/')
                .any(|part| matches!(part, "test" | "tests" | "__tests__"))
                || sensitive(path)
                || gateway::requires_local(text)
                || text.len() > project_schema::FILE_LIMIT
            {
                continue;
            }
            let mut state = if lang == "dart" {
                outcome(path)
            } else {
                Outcome::Unknown
            };
            for line in text.lines() {
                if line.trim_start().starts_with(['#', '/']) {
                    continue;
                }
                if let Some(import) =
                    import_path(path, line, lang).filter(|p| files.contains_key(p))
                {
                    index
                        .imports
                        .entry(path)
                        .or_default()
                        .entry(import)
                        .or_default()
                        .extend(imported_names(line, lang));
                }
                if let Some(name) = case_name(line, lang) {
                    state = outcome(name);
                }
                let Some(body) = assertion(line, lang) else {
                    continue;
                };
                if index.checks.len() >= 4096 {
                    return Err(failure("REPAIR_NO_MATCH"));
                }
                let id = index.checks.len();
                for captures in CALL.captures_iter(&body) {
                    let name = &captures[1];
                    if !matches!(
                        name,
                        "assert" | "assertEqual" | "equal" | "strictEqual" | "if"
                    ) {
                        let hits = index.by_symbol.entry(name.into()).or_default();
                        if hits.last() != Some(&id) {
                            hits.push(id);
                        }
                    }
                }
                index.checks.push(Check {
                    test: path,
                    state,
                    body,
                });
            }
        }
        Ok(index)
    }

    pub(super) fn matches(&self, name: &str) -> impl Iterator<Item = usize> + '_ {
        self.by_symbol.get(name).into_iter().flatten().copied()
    }
    pub(super) fn imported(&self, index: usize, path: &str, name: &str) -> bool {
        self.imports
            .get(self.checks[index].test)
            .and_then(|imports| imports.get(path))
            .is_some_and(|names| names.contains(name) || names.contains("*"))
    }
    pub(super) fn body(&self, index: usize) -> &str {
        &self.checks[index].body
    }
    pub(super) fn state(&self, index: usize) -> Outcome {
        self.checks[index].state
    }
}
