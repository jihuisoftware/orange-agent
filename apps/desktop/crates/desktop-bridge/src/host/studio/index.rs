//! A session-local index of source locations. File contents, approvals and
//! model replies are never cached. Every scan uses the current workspace grant.
use super::*;
use orange_protocol::tools::ListDirectoryArgs;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::Arc;

const MAX_FILES: usize = 2048;
const MAX_BYTES: usize = 32 * 1024 * 1024;
const MAX_FILE: usize = 4 * 1024 * 1024;
const MAX_WORDS: usize = 1_500_000;
const MAX_PAGES: usize = 512;
const PAGE: u32 = 1024 * 1024;
const HITS: usize = 60;

#[derive(Default)]
pub(crate) struct Cache {
    pub(in crate::host) generation: u64,
    roots: HashMap<String, String>,
    project: String,
    workspace: String,
    token: String,
    languages: HashMap<String, Entries>,
    recent: VecDeque<String>,
    dart_hits: BTreeMap<String, (String, usize)>,
    dart_symbols: std::collections::BTreeSet<String>,
}
type Entries = BTreeMap<String, Arc<Index>>;
#[derive(Default)]
struct Index {
    digest: String,
    terms: HashMap<String, Vec<u32>>,
    declarations: Vec<(String, u32)>,
    imports: Vec<u32>,
    words: usize,
}

impl Cache {
    // Retain at most the original two language indexes. Scope-only Git
    // comparisons can still re-inventory the other authorized directories.
    fn store(&mut self, lang: String, directory: String, next: Entries) {
        self.recent.retain(|key| key != &lang);
        self.recent.push_back(lang.clone());
        if self.recent.len() > 2
            && let Some(old) = self.recent.pop_front()
        {
            self.languages.remove(&old);
        }
        self.roots.insert(lang.clone(), directory);
        self.languages.insert(lang, next);
    }
    fn clear(&mut self) {
        *self = Self {
            generation: self.generation.wrapping_add(1),
            ..Self::default()
        };
    }
    fn begin(&mut self, project: &str, scope: &HostWorkspaceRef, lang: &str) -> (u64, Entries) {
        if self.project != project
            || self.workspace != scope.workspace_id
            || self.token != scope.session_token
        {
            self.clear();
            self.project = project.to_owned();
            self.workspace = scope.workspace_id.clone();
            self.token = scope.session_token.clone();
        }
        self.generation = self.generation.wrapping_add(1);
        self.dart_hits.clear();
        self.dart_symbols.clear();
        (
            self.generation,
            self.languages.get(lang).cloned().unwrap_or_default(),
        )
    }
}
pub(in crate::host) fn forget(host: &Host, id: &str) {
    let mut slot = host.source_index.lock().unwrap_or_else(|p| p.into_inner());
    if slot.workspace == id {
        slot.clear();
    }
}
pub(super) fn forget_project(host: &Host, id: &str) {
    let mut slot = host.source_index.lock().unwrap_or_else(|p| p.into_inner());
    if slot.project == id {
        slot.clear();
    }
}

pub(in crate::host) fn identifier(word: &str) -> bool {
    !word.is_empty()
        && word.len() <= 128
        && !word.as_bytes()[0].is_ascii_digit()
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Language {
    Rust,
    Dart,
    Python,
    TypeScript,
}

impl Language {
    fn from_key(key: &str) -> Result<Self> {
        match key {
            "rust" => Ok(Self::Rust),
            "dart" => Ok(Self::Dart),
            "python" => Ok(Self::Python),
            "typescript" => Ok(Self::TypeScript),
            _ => Err(invalid()),
        }
    }

    fn extension(self) -> &'static str {
        match self {
            Self::Rust => ".rs",
            Self::Dart => ".dart",
            Self::Python => ".py",
            Self::TypeScript => ".ts",
        }
    }

    fn comment(self, line: &str) -> bool {
        if self == Self::Python {
            line.starts_with('#')
        } else {
            line.starts_with("//")
        }
    }

    fn dependency(self, line: &str) -> bool {
        match self {
            Self::Rust => {
                let decl = line
                    .strip_prefix("pub ")
                    .or_else(|| line.strip_prefix("pub(crate) "))
                    .unwrap_or(line);
                decl.starts_with("use ")
                    || decl.starts_with("extern crate ")
                    || decl.starts_with("mod ") && decl.contains(';')
            }
            Self::Dart => ["import ", "export ", "part "]
                .iter()
                .any(|s| line.starts_with(s)),
            Self::Python => {
                line.starts_with("import ")
                    || line.starts_with("from ") && line.contains(" import ")
            }
            Self::TypeScript => {
                line.starts_with("import ")
                    || line.starts_with("import{")
                    || line.starts_with("export ")
                        && line.contains(" from ")
                        && ["export {", "export *", "export type {", "export type *"]
                            .iter()
                            .any(|key| line.starts_with(key))
            }
        }
    }
}

// Deliberately conservative declaration hints. Only the language-specific
// spelling and line number survive the scan. A hit is never an edit target.
fn declaration(line: &str, language: Language) -> Option<&str> {
    if language == Language::Python {
        let tail = line
            .strip_prefix("async def ")
            .or_else(|| line.strip_prefix("def "))
            .or_else(|| line.strip_prefix("class "))?;
        let name = tail.split(['(', ':', '[']).next()?.trim();
        return identifier(name).then_some(name);
    }
    if language == Language::TypeScript {
        let mut item = line;
        for modifier in ["export ", "default ", "declare ", "abstract ", "async "] {
            item = item.strip_prefix(modifier).unwrap_or(item).trim_start();
        }
        let tail = [
            "function ",
            "class ",
            "interface ",
            "enum ",
            "type ",
            "const ",
            "let ",
        ]
        .iter()
        .find_map(|prefix| item.strip_prefix(prefix))?;
        let name = tail
            .trim_start()
            .split(|c: char| c.is_whitespace() || matches!(c, '<' | '(' | ':' | '=' | '{'))
            .next()?;
        return identifier(name).then_some(name);
    }
    let leading = line.split_once('(').map(|(left, _)| left).unwrap_or(line);
    let name = if language == Language::Rust {
        let (_, tail) = line.split_once("fn ")?;
        if !line.starts_with("fn ") && !line.starts_with("pub") && !line.starts_with("async fn ") {
            return None;
        }
        tail.split(['<', '(']).next()?.trim()
    } else {
        if !line.contains('(')
            || leading.contains(['=', ':', ';', '!'])
            || [
                "return ", "await ", "if ", "while ", "throw ", "switch ", "for ",
            ]
            .iter()
            .any(|s| line.starts_with(s))
        {
            return None;
        }
        let mut words = leading.split_whitespace().rev();
        let name = words.next()?;
        words.next()?;
        name
    };
    identifier(name).then_some(name)
}

fn parts(symbol: &str) -> std::collections::BTreeSet<String> {
    let mut words = std::collections::BTreeSet::new();
    let mut start = 0;
    // Split both camelCase and acronym transitions (URLDecoder, HttpClient).
    let bytes = symbol.as_bytes();
    for i in 0..=bytes.len() {
        let end = bytes.get(i).is_none_or(|b| *b == b'_');
        let boundary = !end
            && i > start
            && bytes[i].is_ascii_uppercase()
            && (!bytes[i - 1].is_ascii_uppercase()
                || bytes.get(i + 1).is_some_and(u8::is_ascii_lowercase));
        if end || boundary {
            let mut part = symbol[start..i].to_ascii_lowercase();
            if part == "status" {
                part = "state".into();
            } else if part.len() > 4 && part.ends_with('s') && !part.ends_with("ss") {
                part.pop();
            }
            // Generic access verbs carry little information and cannot
            // justify a match without a shared domain term.
            if part.len() >= 2
                && !matches!(
                    part.as_str(),
                    "get" | "set" | "list" | "load" | "read" | "find" | "fetch"
                )
            {
                words.insert(part);
            }
            start = i + usize::from(end);
        }
    }
    words
}

fn similarity(query: &std::collections::BTreeSet<String>, name: &str) -> Option<usize> {
    let candidate = parts(name);
    let common = query.intersection(&candidate).count();
    if common == 0 || common * 2 < query.len() {
        return None;
    }
    Some(200 * common / (query.len() + candidate.len()))
}

async fn candidates(
    grant: &WorkspaceGrant,
    entries: &Entries,
    symbol: &str,
) -> Result<Vec<StudioMatch>> {
    let terms = parts(symbol);
    let mut best = std::collections::BTreeSet::new();
    for (path, item) in entries {
        if grant.is_revoked() {
            return Err(locked());
        }
        for (name, line) in &item.declarations {
            if let Some(score) = similarity(&terms, name) {
                best.insert((std::cmp::Reverse(score), path, *line, &item.digest));
                if best.len() > 12 {
                    best.pop_last();
                }
            }
        }
    }
    let mut hits = Vec::new();
    for (_, path, line, sha) in best {
        let request = WorkspaceRequest::ReadFile(ReadFileArgs {
            path: path.clone(),
            max_bytes: Some(1024),
            start_byte: None,
            start_line: Some(line),
            end_line: Some(line),
            expected_sha256: Some(sha.clone()),
        });
        let WorkspaceResult::ReadFile(row) = execute(grant, request).await? else {
            return Err(invalid());
        };
        if &row.sha256 != sha || &row.path != path {
            return Err(stale());
        }
        if let Some(content) = row.content.lines().next() {
            let mut hit = location(path, sha, line, content);
            hit.shortened |= row.truncated && content.len() == 1024;
            hits.push(hit);
        }
    }
    Ok(hits)
}

impl Index {
    fn parse(digest: String, text: &str, language: Language, budget: usize) -> Option<Self> {
        let mut index = Self {
            digest,
            ..Self::default()
        };
        for (i, line) in text.lines().enumerate() {
            let number = u32::try_from(i + 1).ok()?;
            let trimmed = line.trim_start();
            if language.comment(trimmed) {
                continue;
            }
            if let Some(name) = declaration(trimmed, language) {
                index.declarations.push((name.to_owned(), number));
            }
            if language.dependency(trimmed) {
                index.imports.push(number);
            }
            for word in line
                .split(|c: char| !c.is_alphanumeric() && c != '_' && c != '$')
                .filter(|w| identifier(w))
            {
                if index.words == budget {
                    return None;
                }
                let lines = index.terms.entry(word.to_owned()).or_default();
                if lines.last() != Some(&number) {
                    lines.push(number);
                    index.words += 1;
                }
            }
        }
        Some(index)
    }
}

fn stale() -> BridgeError {
    failure("STUDIO_FILE_CHANGED")
}
fn locked() -> BridgeError {
    failure("STUDIO_LOCKED")
}

async fn execute(grant: &WorkspaceGrant, request: WorkspaceRequest) -> Result<WorkspaceResult> {
    if grant.is_revoked() {
        return Err(locked());
    }
    let receipt = grant
        .execute(grant.owner(), grant.environment(), grant.policy(), request)
        .await
        .map_err(|_| {
            if grant.is_revoked() {
                locked()
            } else {
                failure("STUDIO_FILE_SEARCH")
            }
        })?;
    if grant.is_revoked() {
        return Err(locked());
    }
    Ok(receipt.result().clone())
}

#[derive(Default)]
struct Inventory {
    files: Vec<(String, usize)>,
    bytes: usize,
    incomplete: bool,
}

async fn inventory(
    grant: &WorkspaceGrant,
    directory: String,
    extension: &str,
) -> Result<Inventory> {
    let mut queue = VecDeque::from([(directory, 0)]);
    let mut out = Inventory::default();
    let mut pages = 0;
    while let Some((dir, depth)) = queue.pop_front() {
        let mut cursor = None;
        loop {
            if pages >= MAX_PAGES {
                out.incomplete = true;
                return Ok(out);
            }
            pages += 1;
            let request = WorkspaceRequest::ListDirectory(ListDirectoryArgs {
                path: dir.clone(),
                cursor,
                limit: Some(80),
            });
            let WorkspaceResult::ListDirectory(page) = execute(grant, request).await? else {
                return Err(invalid());
            };
            out.incomplete |= page.omitted_unsupported;
            for item in page.entries {
                let name = item.name;
                if name.starts_with('.')
                    || matches!(
                        name.as_str(),
                        "target" | "build" | "node_modules" | "vendor" | "__pycache__" | "venv"
                    )
                {
                    continue;
                }
                let path = if dir == "." {
                    name
                } else {
                    format!("{dir}/{name}")
                };
                if item.kind == "directory" {
                    if depth >= 32 || queue.len() >= MAX_PAGES || !source::search_path(&path) {
                        out.incomplete = true;
                        continue;
                    }
                    queue.push_back((path, depth + 1));
                    continue;
                }
                if !path.ends_with(extension) {
                    continue;
                }
                let size = item
                    .bytes
                    .and_then(|s| s.parse::<usize>().ok())
                    .ok_or_else(invalid)?;
                if !allowed_file(&path) || size > MAX_FILE {
                    out.incomplete = true;
                    continue;
                }
                if out.files.len() >= MAX_FILES || out.bytes + size > MAX_BYTES {
                    out.incomplete = true;
                    return Ok(out);
                }
                out.bytes += size;
                out.files.push((path, size));
            }
            cursor = page.next_cursor;
            if cursor.is_none() {
                break;
            }
        }
    }
    Ok(out)
}

// The grant computes a whole-file digest even for a bounded prefix. An
// unchanged file with no matches needs no subsequent pages or parsing.
async fn inspect(
    grant: &WorkspaceGrant,
    path: &str,
    size: usize,
    old: Option<&Index>,
    query: &str,
) -> Result<(String, Option<String>)> {
    let mut text = String::new();
    let mut version = None;
    loop {
        let request = WorkspaceRequest::ReadFile(ReadFileArgs {
            path: path.into(),
            max_bytes: Some(if old.is_some() && version.is_none() {
                4096
            } else {
                PAGE
            }),
            start_byte: Some(text.len() as u64),
            start_line: None,
            end_line: None,
            expected_sha256: version.clone(),
        });
        let WorkspaceResult::ReadFile(page) = execute(grant, request).await? else {
            return Err(invalid());
        };
        if page.path != path
            || page.total_bytes != size.to_string()
            || page.start_byte != text.len().to_string()
            || version
                .as_ref()
                .is_some_and(|digest| digest != &page.sha256)
            || page.content.contains('\0')
        {
            return Err(stale());
        }
        if old.is_some_and(|item| item.digest == page.sha256 && !item.terms.contains_key(query)) {
            return Ok((page.sha256, None));
        }
        text.push_str(&page.content);
        if !page.truncated {
            if text.len() != size {
                return Err(stale());
            }
            return Ok((page.sha256, Some(text)));
        }
        if text.len() >= size || page.content.is_empty() {
            return Err(stale());
        }
        version = Some(page.sha256);
    }
}

fn location(path: &str, digest: &str, line: u32, text: &str) -> StudioMatch {
    let end = text.floor_char_boundary(1024);
    StudioMatch {
        path: path.into(),
        sha256: digest.into(),
        line,
        excerpt: text[..end].into(),
        shortened: end < text.len(),
    }
}

pub(crate) async fn query(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
    directory: String,
    lang: String,
    symbol: String,
) -> Result<StudioSymbolIndex> {
    search(handle, project, scope, directory, lang, symbol, None)
        .await
        .map(|pair| pair.0)
}
#[derive(PartialEq, Eq)]
pub(super) enum MatchKind {
    Exact,
    Literal,
    Related,
}

// Only use the user's explicitly quoted UI text. Never derive a second
// search term from a model reply, a previous turn or the repository.
pub(in crate::host) fn quoted(question: &str) -> Vec<&str> {
    let mut found = Vec::new();
    for (a, b) in [('“', '”'), ('「', '」'), ('"', '"'), ('\'', '\'')] {
        let mut rest = question;
        while let Some((word, tail)) = rest.split_once(a).and_then(|(_, s)| s.split_once(b)) {
            let s = word.trim();
            if (2..=64).contains(&s.chars().count())
                && s.chars().any(char::is_alphanumeric)
                && !found.contains(&s)
            {
                found.push(s);
                if found.len() == 4 {
                    return found;
                }
            }
            rest = tail;
        }
    }
    found
}

pub(super) async fn search(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
    directory: String,
    lang: String,
    symbol: String,
    question: Option<String>,
) -> Result<(StudioSymbolIndex, MatchKind)> {
    let literals = quoted(question.as_deref().unwrap_or_default());
    let mut literal_hits = Vec::new();
    let language = Language::from_key(&lang)?;
    let extension = language.extension();
    if !identifier(&symbol) || !source::search_path(&directory) {
        return Err(invalid());
    }
    let grant = linked(handle.clone(), project.clone(), scope.clone()).await?;
    let (p, s, l) = (project.clone(), scope.clone(), lang.clone());
    let (ticket, mut old) = local(handle.clone(), move |host, _| {
        Ok(host
            .source_index
            .lock()
            .map_err(|_| locked())?
            .begin(&p, &s, &l))
    })
    .await?;
    let list = inventory(&grant, directory.clone(), extension).await?;
    let mut result = StudioSymbolIndex {
        matches: StudioSearch {
            hits: vec![],
            files: 0,
            bytes: list.bytes.to_string(),
            incomplete: list.incomplete,
        },
        imports: vec![],
        reused: 0,
        snapshot: String::new(),
        imports_truncated: false,
    };
    let mut next = Entries::new();
    let mut words = 0;
    for (path, size) in list.files {
        let prior = old.remove(&path);
        let (sha, text) = inspect(
            &grant,
            &path,
            size,
            prior.as_deref().filter(|_| literals.is_empty()),
            &symbol,
        )
        .await?;
        let item = if let Some(previous) = prior.filter(|v| v.digest == sha) {
            if previous.words > MAX_WORDS - words {
                result.matches.incomplete = true;
                break;
            }
            result.reused += 1;
            previous
        } else {
            let Some(file) = Index::parse(
                sha,
                text.as_deref().ok_or_else(stale)?,
                language,
                MAX_WORDS - words,
            ) else {
                result.matches.incomplete = true;
                break;
            };
            Arc::new(file)
        };
        words += item.words;
        if !literals.is_empty() {
            for (i, line) in text.as_deref().ok_or_else(stale)?.lines().enumerate() {
                if literal_hits.len() > HITS {
                    break;
                }
                if literals.iter().any(|s| line.contains(*s))
                    && !language.comment(line.trim_start())
                {
                    let hit = location(&path, &item.digest, (i + 1) as u32, line);
                    if literals.iter().any(|s| hit.excerpt.contains(*s)) {
                        literal_hits.push(hit);
                    }
                }
            }
        }
        if let Some(lines) = item.terms.get(&symbol) {
            for (i, line) in text.as_deref().ok_or_else(stale)?.lines().enumerate() {
                let number = (i + 1) as u32;
                if lines.binary_search(&number).is_ok() {
                    if result.matches.hits.len() < HITS {
                        let hit = location(&path, &item.digest, number, line);
                        result.matches.incomplete |= hit.shortened;
                        result.matches.hits.push(hit);
                    } else {
                        result.matches.incomplete = true;
                    }
                }
                if item.imports.binary_search(&number).is_ok() {
                    if result.imports.len() < 24 {
                        result
                            .imports
                            .push(location(&path, &item.digest, number, line));
                    } else {
                        result.imports_truncated = true;
                    }
                }
            }
        }
        next.insert(path, item);
    }
    let mut kind = MatchKind::Exact;
    if question.is_some() && result.matches.hits.is_empty() && !result.matches.incomplete {
        if literal_hits.is_empty() {
            result.matches.hits = candidates(&grant, &next, &symbol).await?;
            kind = MatchKind::Related;
        } else {
            result.matches.incomplete =
                literal_hits.len() > HITS || literal_hits.iter().any(|h| h.shortened);
            literal_hits.truncate(HITS);
            result.matches.hits = literal_hits;
            kind = MatchKind::Literal;
        }
    }
    result.matches.files = next.len() as u32;
    let manifest: Vec<_> = next
        .iter()
        .map(|(path, file)| (path, &file.digest))
        .collect();
    result.snapshot = crate::host::project_schema::digest(
        serde_json::to_vec(&(&lang, &directory, manifest)).map_err(|_| invalid())?,
    );
    local(handle, move |host, c| {
        let Some(current) = access(host, c, &project)? else {
            return Err(locked());
        };
        let mut cache = host.source_index.lock().map_err(|_| locked())?;
        if cache.generation != ticket
            || cache.token != scope.session_token
            || grant.is_revoked()
            || current.is_revoked()
            || !host
                .access_tokens
                .get(&scope.workspace_id)
                .is_some_and(|v| v == &scope.session_token)
        {
            return Err(locked());
        }
        if lang == "dart" {
            for (rank, hit) in result.matches.hits.iter().enumerate() {
                if crate::host::project_schema::scope::editable(&hit.path) {
                    if kind != MatchKind::Exact {
                        if let Some(name) = declaration(hit.excerpt.trim_start(), Language::Dart) {
                            cache.dart_symbols.insert(name.to_owned());
                        }
                    } else {
                        cache.dart_symbols.insert(symbol.clone());
                    }
                    cache
                        .dart_hits
                        .entry(hit.path.clone())
                        .or_insert_with(|| (hit.sha256.clone(), HITS.saturating_sub(rank)));
                }
            }
        }
        cache.store(lang, directory, next);
        Ok((result, kind))
    })
    .await
}

// A selected Flutter entry can import fixtures from another test entry.
// Show every such entry before the user starts a run. Never silently drop
// a dependency, run a partial closure, or extend the test limit.
fn with_test_dependencies(
    ranked: Vec<(std::cmp::Reverse<usize>, String)>,
    graph: &BTreeMap<String, Vec<String>>,
) -> Result<Vec<String>> {
    let limit = crate::host::project_schema::scope::MAX_TESTS;
    let mut chosen = Vec::new();
    for (_, root) in ranked {
        if chosen.len() == limit {
            break;
        }
        let mut queue = VecDeque::from([root]);
        let mut extra = Vec::new();
        while let Some(path) = queue.pop_front() {
            if chosen.contains(&path) || extra.contains(&path) {
                continue;
            }
            queue.extend(
                graph
                    .get(&path)
                    .ok_or_else(|| failure("DESK_INDEX_PARTIAL"))?
                    .iter()
                    .cloned(),
            );
            extra.push(path);
            if extra.len() + chosen.len() > limit {
                if chosen.is_empty() {
                    return Err(failure("DESK_INDEX_AMBIGUOUS"));
                }
                return Ok(chosen);
            }
        }
        chosen.extend(extra);
    }
    Ok(chosen)
}

/// Fall back to package-local barrels and wrappers only if no test directly
/// imports a hit. Read reached, indexed source files once, at their original
/// digest. The graph is just a hint; the runner still closes the entire test
/// dependency set before it grants any execution or patch authority.
async fn indirect_tests(
    grant: &WorkspaceGrant,
    package: &str,
    targets: &BTreeMap<String, (String, usize)>,
    indexed: &BTreeMap<String, String>,
    tests: BTreeMap<String, Vec<String>>,
) -> Result<Vec<(std::cmp::Reverse<usize>, String)>> {
    use crate::host::project_schema::scope as set;
    let mut graph = BTreeMap::<String, Vec<String>>::new();
    let mut allowance = MAX_BYTES;
    let mut ranked = vec![];
    let mut edges_left = MAX_WORDS;
    for (test, deps) in tests {
        let mut seen = std::collections::BTreeSet::new();
        let mut queue = VecDeque::from_iter(deps.into_iter().map(|name| (name, 1usize)));
        let mut score = 0;
        while let Some((path, depth)) = queue.pop_front() {
            edges_left = edges_left
                .checked_sub(1)
                .ok_or_else(|| failure("DESK_INDEX_PARTIAL"))?;
            if !seen.insert(path.clone()) {
                continue;
            }
            if seen.len() > set::INPUT_COUNT {
                score = 0;
                break;
            }
            if let Some((_, weight)) = targets.get(&path) {
                score += weight * set::INPUT_COUNT / depth;
                continue;
            }
            let Some(hash) = indexed.get(&path) else {
                continue;
            };
            if !graph.contains_key(&path) {
                let body =
                    crate::host::project_report::scoped_file(grant, &path, Some(hash)).await?;
                allowance = allowance
                    .checked_sub(body.len())
                    .ok_or_else(|| failure("DESK_INDEX_PARTIAL"))?;
                let deps = set::imports(&path, &body, package)
                    .into_iter()
                    .filter(|next| set::source(next) && indexed.contains_key(next))
                    .collect::<Vec<_>>();
                graph.insert(path.clone(), deps);
            }
            let next = graph.get(&path).ok_or_else(stale)?;
            if next.len() > set::INPUT_COUNT || queue.len() + next.len() > MAX_FILES {
                score = 0;
                break;
            }
            queue.extend(next.iter().cloned().map(|next| (next, depth + 1)));
        }
        if score > 0 {
            ranked.push((std::cmp::Reverse(score), test));
        }
    }
    Ok(ranked)
}

/// Rank existing Flutter tests that import a matched Dart library.
/// This never executes test code or infers an editable file from a test name.
pub(crate) async fn related_tests(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
) -> Result<Vec<String>> {
    use crate::host::project_schema::scope as set;
    let (p, s) = (project.clone(), scope.clone());
    let (ticket, targets, symbols, indexed) = local(handle.clone(), move |host, c| {
        access(host, c, &p)?.ok_or_else(locked)?;
        let cache = host.source_index.lock().map_err(|_| locked())?;
        if cache.project != p
            || cache.workspace != s.workspace_id
            || cache.token != s.session_token
            || cache.dart_hits.is_empty()
        {
            return Err(failure("DESK_INDEX_REQUIRED"));
        }
        Ok((
            cache.generation,
            cache.dart_hits.clone(),
            cache.dart_symbols.clone(),
            cache
                .languages
                .get("dart")
                .ok_or_else(stale)?
                .iter()
                .filter(|(path, _)| set::source(path))
                .map(|(path, item)| (path.clone(), item.digest.clone()))
                .collect::<BTreeMap<_, _>>(),
        ))
    })
    .await?;
    let grant = linked(handle.clone(), project.clone(), scope.clone()).await?;
    let mut packages = BTreeMap::new();
    for path in targets.keys() {
        let package = set::package(path).ok_or_else(invalid)?;
        packages.insert(package, ());
    }
    if packages.len() != 1 {
        return Err(failure("DESK_INDEX_AMBIGUOUS"));
    }
    let root = packages.keys().next().ok_or_else(invalid)?;
    let manifest = execute(
        &grant,
        WorkspaceRequest::ReadFile(ReadFileArgs {
            path: format!("{root}pubspec.yaml"),
            start_byte: None,
            max_bytes: Some(128 * 1024),
            start_line: None,
            end_line: None,
            expected_sha256: None,
        }),
    )
    .await?;
    let WorkspaceResult::ReadFile(manifest) = manifest else {
        return Err(invalid());
    };
    if manifest.truncated {
        return Err(invalid());
    }
    let package = set::app_name(&manifest.content).ok_or_else(invalid)?;
    let inventory = inventory(&grant, format!("{root}test"), "_test.dart").await?;
    if inventory.incomplete {
        return Err(failure("DESK_INDEX_PARTIAL"));
    }
    let mut test_imports = BTreeMap::new();
    let mut versions = BTreeMap::from([(format!("{root}pubspec.yaml"), manifest.sha256)]);
    let mut covering = Vec::new();
    let mut graph = BTreeMap::new();
    let mut direct = Vec::new();
    let mut ranked = Vec::new();
    for (path, size) in inventory.files {
        if !set::test(&path) || size > set::INPUT_FILE {
            continue;
        }
        let (version, text) = inspect(&grant, &path, size, None, "").await?;
        versions.insert(path.clone(), version);
        let text = text.as_deref().ok_or_else(stale)?;
        let deps = set::imports(&path, text, package);
        test_imports.insert(
            path.clone(),
            deps.iter()
                .filter(|p| set::source(p) && indexed.contains_key(*p))
                .cloned()
                .collect(),
        );
        graph.insert(
            path.clone(),
            deps.iter().filter(|s| set::test(s)).cloned().collect(),
        );
        let score: usize = deps
            .iter()
            .filter_map(|name| targets.get(name))
            .map(|(_, weight)| weight)
            .sum();
        if targets.len() > 1 && targets.keys().all(|name| deps.contains(name)) {
            covering.push((std::cmp::Reverse(score), path.clone()));
        }
        if score != 0 {
            let mentions = text
                .lines()
                .map(str::trim_start)
                .filter(|line| {
                    !line.starts_with("//")
                        && !line.starts_with("import ")
                        && !line.starts_with("export ")
                })
                .flat_map(|line| {
                    line.split(|ch: char| !ch.is_alphanumeric() && ch != '_' && ch != '$')
                })
                .filter(|term| symbols.contains(*term))
                .count();
            if mentions != 0 {
                direct.push((std::cmp::Reverse(score + mentions * HITS), path));
            } else {
                ranked.push((std::cmp::Reverse(score), path));
            }
        }
    }
    // Prefer tests that actually mention a target over unrelated coverage
    // of its callers. Fall back to import edges for indirect UI tests.
    if !covering.is_empty() {
        ranked = covering;
    } else if !direct.is_empty() {
        ranked = direct;
    } else if ranked.is_empty() {
        ranked = indirect_tests(&grant, package, &targets, &indexed, test_imports).await?;
    }
    ranked.sort();
    let chosen = with_test_dependencies(ranked, &graph)?;
    for (path, hash) in targets.iter().map(|(path, (hash, _))| (path, hash)).chain(
        versions
            .iter()
            .filter(|(path, _)| path.ends_with("pubspec.yaml") || chosen.contains(path)),
    ) {
        let _ = execute(
            &grant,
            WorkspaceRequest::ReadFile(ReadFileArgs {
                path: path.clone(),
                max_bytes: Some(64),
                start_byte: None,
                start_line: None,
                end_line: None,
                expected_sha256: Some(hash.clone()),
            }),
        )
        .await?;
    }
    local(handle, move |host, c| {
        access(host, c, &project)?.ok_or_else(locked)?;
        let cache = host.source_index.lock().map_err(|_| locked())?;
        if cache.generation != ticket || cache.token != scope.session_token || grant.is_revoked() {
            return Err(locked());
        }
        Ok(chosen)
    })
    .await
}

#[cfg(target_os = "macos")]
pub(in crate::host) async fn files_for_git(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
) -> Result<(u64, BTreeMap<String, String>)> {
    let (p, s) = (project.clone(), scope.clone());
    let (generation, roots) = local(handle.clone(), move |host, c| {
        access(host, c, &p)?.ok_or_else(locked)?;
        let cache = host.source_index.lock().map_err(|_| locked())?;
        if cache.project != p
            || cache.workspace != s.workspace_id
            || cache.token != s.session_token
            || cache.roots.is_empty()
        {
            return Err(failure("DESK_INDEX_REQUIRED"));
        }
        Ok((cache.generation, cache.roots.clone()))
    })
    .await?;
    let grant = linked(handle, project, scope).await?;
    let mut files = BTreeMap::new();
    let mut bytes = 0;
    for (lang, root) in roots {
        let ext = Language::from_key(&lang)?.extension();
        let list = inventory(&grant, root, ext).await?;
        bytes += list.bytes;
        if list.incomplete || files.len() + list.files.len() > 4096 || bytes > 64 * 1024 * 1024 {
            return Err(failure("DESK_INDEX_PARTIAL"));
        }
        for (path, bytes) in list.files {
            let request = WorkspaceRequest::ReadFile(ReadFileArgs {
                path: path.clone(),
                max_bytes: Some(64),
                start_byte: None,
                start_line: None,
                end_line: None,
                expected_sha256: None,
            });
            let WorkspaceResult::ReadFile(row) = execute(&grant, request).await? else {
                return Err(invalid());
            };
            if row.path != path || row.total_bytes != bytes.to_string() {
                return Err(stale());
            }
            files.insert(path, row.sha256);
        }
    }
    if files.is_empty() {
        return Err(failure("DESK_INDEX_REQUIRED"));
    }
    Ok((generation, files))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn related_hints_use_components_and_do_not_suggest_calls() {
        assert_eq!(
            quoted("将“无法加载”改成“载入失败”"),
            ["无法加载", "载入失败"]
        );
        assert!(quoted("don't send anything").is_empty());
        assert_eq!(parts("taskStatus"), parts("taskState"));
        assert_eq!(parts("listWidgetNames"), parts("list_widget_names"));
        assert_eq!(parts("getURLTargets"), parts("url_target"));
        let guess = parts("get_network_devices");
        assert!(similarity(&guess, "connected_device_names").is_some());
        assert!(similarity(&guess, "get_unrelated").is_none());
        assert!(similarity(&parts("get"), "get_user").is_none());
        let query = parts("load_widget_names");
        assert!(similarity(&query, "widget_name").is_some());
        assert!(similarity(&query, "load_other").is_none());
        assert!(similarity(&query, "widgetNames").is_some());
        assert!(declaration("return widgetName();", Language::Dart).is_none());
        assert!(declaration("let call = run();", Language::Rust).is_none());
        assert_eq!(
            declaration("pub(crate) async fn run() {}", Language::Rust),
            Some("run")
        );
        assert_eq!(
            declaration("Future<List<Row>> listRows() {", Language::Dart),
            Some("listRows")
        );
    }
    #[test]
    fn test_selection_includes_transitive_entries_once() {
        let mut graph = BTreeMap::from([
            ("a".to_owned(), vec!["b".to_owned()]),
            ("b".to_owned(), vec!["a".to_owned()]),
        ]);
        let roots = vec![(std::cmp::Reverse(3), "a".to_owned())];
        assert_eq!(
            with_test_dependencies(roots.clone(), &graph).unwrap(),
            ["a", "b"]
        );
        graph.remove("b");
        assert!(with_test_dependencies(roots, &graph).is_err());
    }

    #[test]
    fn identifiers_dependencies_and_bounds() {
        let rust = Index::parse(
            "r".into(),
            "pub use a::foo;\n// foo\nfn foo(){foo();food();}\nmod other;",
            Language::Rust,
            20,
        )
        .unwrap();
        assert_eq!(rust.terms["foo"], [1, 3]);
        assert_eq!(rust.imports, [1, 4]);
        let dart = Index::parse(
            "d".into(),
            "import 'a.dart';\nexport 'b.dart';\nFuture<void> b() {}",
            Language::Dart,
            20,
        )
        .unwrap();
        assert_eq!(dart.imports, [1, 2]);
        assert!(Index::parse("x".into(), "one two", Language::Rust, 1).is_none());
    }
    #[test]
    fn script_symbols_filter_comment_lines_and_separate_exports_from_dependencies() {
        let py = Index::parse(
            "p".into(),
            "from .tax import rate\nimport math\n # net\nasync def net(x):\n  return rate(x)\n",
            Language::Python,
            20,
        )
        .unwrap();
        assert_eq!(py.imports, [1, 2]);
        assert_eq!(py.terms["net"], [4]);
        assert_eq!(py.declarations, [("net".into(), 4)]);
        let ts=Index::parse("s".into(),"import type { Cost } from './cost';\nexport { rate } from './tax';\nexport async function net(x: Cost) {return rate(x)}\n// net()\nexport const total = (x: Cost) => net(x);",Language::TypeScript,50).unwrap();
        assert_eq!(ts.imports, [1, 2]);
        assert_eq!(ts.terms["net"], [3, 5]);
        assert_eq!(ts.declarations, [("net".into(), 3), ("total".into(), 5)]);
        assert!(Language::from_key("js").is_err());
        let mut cache = Cache::default();
        for lang in ["rust", "python", "rust", "typescript"] {
            cache.store(lang.into(), "src".into(), Entries::new());
        }
        assert_eq!(cache.languages.len(), 2);
        assert!(!cache.languages.contains_key("python"));
        assert_eq!(cache.roots.len(), 3);
    }
    #[test]
    fn cache_does_not_cross_project_or_grant() {
        let mut cache = Cache::default();
        let mut scope = HostWorkspaceRef {
            workspace_id: "w".into(),
            permission_version: "1".into(),
            session_token: "one".into(),
        };
        for (p, token) in [("p", "one"), ("q", "one"), ("q", "two")] {
            scope.session_token = token.into();
            assert!(cache.begin(p, &scope, "rust").1.is_empty());
            cache
                .languages
                .entry("rust".into())
                .or_default()
                .insert("lib.rs".into(), Arc::default());
            assert_eq!(cache.begin(p, &scope, "rust").1.len(), 1);
        }
        cache.clear();
        assert!(cache.languages.is_empty());
    }
}
