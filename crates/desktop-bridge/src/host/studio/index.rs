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
}
type Entries = BTreeMap<String, Arc<Index>>;
#[derive(Default)]
struct Index {
    digest: String,
    terms: HashMap<String, Vec<u32>>,
    imports: Vec<u32>,
    words: usize,
}

impl Cache {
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

pub(super) fn identifier(word: &str) -> bool {
    !word.is_empty()
        && word.len() <= 128
        && !word.as_bytes()[0].is_ascii_digit()
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

impl Index {
    fn parse(digest: String, text: &str, rust: bool, budget: usize) -> Option<Self> {
        let mut index = Self {
            digest,
            ..Self::default()
        };
        for (i, line) in text.lines().enumerate() {
            let number = u32::try_from(i + 1).ok()?;
            let trimmed = line.trim_start();
            if trimmed.starts_with("//") {
                continue;
            }
            let dependency = if rust {
                let decl = trimmed
                    .strip_prefix("pub ")
                    .or_else(|| trimmed.strip_prefix("pub(crate) "))
                    .unwrap_or(trimmed);
                decl.starts_with("use ")
                    || decl.starts_with("extern crate ")
                    || decl.starts_with("mod ") && decl.contains(';')
            } else {
                ["import ", "export ", "part "]
                    .iter()
                    .any(|s| trimmed.starts_with(s))
            };
            if dependency {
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
                        "target" | "build" | "node_modules" | "vendor"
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
    let extension = match lang.as_str() {
        "rust" => ".rs",
        "dart" => ".dart",
        _ => return Err(invalid()),
    };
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
        let (sha, text) = inspect(&grant, &path, size, prior.as_deref(), &symbol).await?;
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
                lang == "rust",
                MAX_WORDS - words,
            ) else {
                result.matches.incomplete = true;
                break;
            };
            Arc::new(file)
        };
        words += item.words;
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
        cache.roots.insert(lang.clone(), directory);
        cache.languages.insert(lang, next);
        Ok(result)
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
    for (lang, root) in roots {
        let ext = if lang == "rust" { ".rs" } else { ".dart" };
        let list = inventory(&grant, root, ext).await?;
        if list.incomplete {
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
    fn identifiers_dependencies_and_bounds() {
        let rust = Index::parse(
            "r".into(),
            "pub use a::foo;\n// foo\nfn foo(){foo();food();}\nmod other;",
            true,
            20,
        )
        .unwrap();
        assert_eq!(rust.terms["foo"], [1, 3]);
        assert_eq!(rust.imports, [1, 4]);
        let dart = Index::parse(
            "d".into(),
            "import 'a.dart';\nexport 'b.dart';\nFuture<void> b() {}",
            false,
            20,
        )
        .unwrap();
        assert_eq!(dart.imports, [1, 2]);
        assert!(Index::parse("x".into(), "one two", true, 1).is_none());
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
