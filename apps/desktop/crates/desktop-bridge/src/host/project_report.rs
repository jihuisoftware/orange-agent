//! Inspect a developer-exported report strictly through existing workspace grants.
//! File hashes establish freshness, not the provenance of external test results.
use super::{BridgeError, failure, project_schema::*, selected_workspace_grant};
use crate::api::{
    checks::{CreatedModule, ProjectCodingView, ProjectReportView, ProjectTrialView},
    host::HostWorkspaceRef,
};
use orange_agent_runtime::workspace::{WorkspaceGrant, WorkspaceRequest, WorkspaceResult};
use orange_protocol::tools::{ListDirectoryArgs, ReadFileArgs, SearchFilesArgs};
use std::collections::BTreeSet;

type Result<T> = std::result::Result<T, BridgeError>;
fn changed() -> BridgeError {
    failure("PROJECT_CHANGED")
}
async fn execute(g: &WorkspaceGrant, r: WorkspaceRequest) -> Result<WorkspaceResult> {
    let reply = g
        .execute(g.owner(), g.environment(), g.policy(), r)
        .await
        .map_err(|_| changed())?;
    if g.is_revoked() {
        return Err(changed());
    }
    Ok(reply.result().clone())
}
async fn file(
    g: &WorkspaceGrant,
    name: &str,
    expected: Option<&str>,
    limit: usize,
) -> Result<String> {
    let WorkspaceResult::ReadFile(f) = execute(
        g,
        WorkspaceRequest::ReadFile(ReadFileArgs {
            path: name.into(),
            start_byte: None,
            max_bytes: Some(limit as u32),
            start_line: None,
            end_line: None,
            expected_sha256: expected.map(str::to_string),
        }),
    )
    .await?
    else {
        return Err(changed());
    };
    if f.truncated
        || f.path != name
        || f.content.len() > limit
        || f.sha256 != digest(&f.content)
        || expected.is_some_and(|hash| hash != f.sha256)
    {
        return Err(changed());
    }
    Ok(f.content)
}
pub(super) async fn locked_file(g: &WorkspaceGrant, expected: &str) -> Result<Vec<u8>> {
    Ok(file(g, "Cargo.lock", Some(expected), 65536)
        .await?
        .into_bytes())
}
pub(super) async fn listing(
    g: &WorkspaceGrant,
    path: &str,
) -> Result<orange_protocol::tools::ListDirectoryResult> {
    let WorkspaceResult::ListDirectory(root) = execute(
        g,
        WorkspaceRequest::ListDirectory(ListDirectoryArgs {
            path: path.to_owned(),
            cursor: None,
            limit: Some(100),
        }),
    )
    .await?
    else {
        return Err(changed());
    };
    if root.next_cursor.is_some() {
        return Err(changed());
    }
    Ok(root)
}
async fn inventory(g: &WorkspaceGrant, dir: String, expected: &mut BTreeSet<String>) -> Result<()> {
    let WorkspaceResult::SearchFiles(list) = execute(
        g,
        WorkspaceRequest::SearchFiles(SearchFilesArgs {
            path: dir,
            glob: "**".into(),
            limit: Some(100),
        }),
    )
    .await?
    else {
        return Err(changed());
    };
    if list.truncated || list.omitted_unsupported {
        return Err(changed());
    }
    expected.extend(list.paths);
    if expected.len() > MAX_FILES {
        return Err(changed());
    }
    Ok(())
}
async fn cargo_inventory(
    g: &WorkspaceGrant,
    hash: Option<&str>,
    expected: &mut BTreeSet<String>,
) -> Result<cargo_layout::Layout> {
    expected.extend(["Cargo.toml".to_string(), "Cargo.lock".to_string()]);
    let manifest = file(g, "Cargo.toml", hash, FILE_LIMIT).await?;
    let mut ws = cargo_layout::Layout::parse(&manifest).map_err(|_| changed())?;
    for group in ws.groups.clone() {
        let dirs = listing(g, &group).await?;
        if dirs.omitted_unsupported || dirs.entries.iter().any(|v| v.kind != "directory") {
            return Err(changed());
        }
        ws.expand(&group, dirs.entries.into_iter().map(|d| d.name).collect())
            .map_err(|_| changed())?;
    }
    for prefix in &ws.packages {
        let dir = if prefix.is_empty() {
            "."
        } else {
            prefix.trim_end_matches('/')
        };
        let root = listing(g, dir).await?;
        if root.entries.iter().any(|e| e.name == "build.rs") {
            return Err(changed());
        }
        expected.insert(format!("{prefix}Cargo.toml"));
        inventory(g, format!("{prefix}src"), expected).await?;
        if root.entries.iter().any(|e| e.name == "tests") {
            inventory(g, format!("{prefix}tests"), expected).await?;
        }
    }

    Ok(ws)
}
pub(super) async fn cargo_inputs(
    g: &WorkspaceGrant,
) -> Result<std::collections::BTreeMap<String, String>> {
    let mut names = BTreeSet::new();
    cargo_inventory(g, None, &mut names).await?;
    let mut contents = std::collections::BTreeMap::new();
    let mut remaining = TOTAL_LIMIT;
    for name in names {
        let data = file(g, &name, None, 65536).await?;
        remaining = remaining.checked_sub(data.len()).ok_or_else(changed)?;
        contents.insert(name, data);
    }
    Ok(contents)
}
pub(super) async fn scoped_file(
    g: &WorkspaceGrant,
    path: &str,
    expected: Option<&str>,
) -> Result<String> {
    let mut content = String::new();
    let mut hash = expected.map(str::to_owned);
    loop {
        let req = WorkspaceRequest::ReadFile(ReadFileArgs {
            path: path.into(),
            start_byte: Some(content.len() as u64),
            max_bytes: Some(1024 * 1024),
            start_line: None,
            end_line: None,
            expected_sha256: hash.clone(),
        });
        let WorkspaceResult::ReadFile(page) = execute(g, req).await? else {
            return Err(changed());
        };
        let size = page.total_bytes.parse::<usize>().map_err(|_| changed())?;
        if page.path != path
            || page.start_byte != content.len().to_string()
            || size > scope::INPUT_FILE
            || content.len() + page.content.len() > size
            || hash.as_ref().is_some_and(|v| v != &page.sha256)
        {
            return Err(changed());
        }
        content.push_str(&page.content);
        if !page.truncated {
            if content.len() != size || page.sha256 != digest(&content) {
                return Err(changed());
            }
            return Ok(content);
        }
        if page.content.is_empty() || content.len() >= size {
            return Err(changed());
        }
        hash = Some(page.sha256);
    }
}

#[cfg(target_os = "macos")]
pub(super) fn selected_inputs(
    rt: &tokio::runtime::Runtime,
    g: &WorkspaceGrant,
    tests: &[String],
) -> Result<std::collections::BTreeMap<String, String>> {
    scope::collect(
        tests,
        |name| rt.block_on(scoped_file(g, name, None)),
        changed,
    )
}

pub(super) async fn validate_tree(g: &WorkspaceGrant, r: &Report) -> Result<()> {
    if r.version == scope::VERSION {
        if !r.valid() {
            return Err(changed());
        }
        let tests = r
            .files
            .keys()
            .filter(|s| scope::test(s))
            .cloned()
            .collect::<Vec<_>>();
        let mut left = r.max_bytes();
        let mut contents = std::collections::BTreeMap::new();
        for (path, hash) in &r.files {
            let text = scoped_file(g, path, Some(hash)).await?;
            left = left.checked_sub(text.len()).ok_or_else(changed)?;
            contents.insert(path.clone(), text);
        }
        let reached = scope::collect(
            &tests,
            |name| contents.remove(name).ok_or_else(changed),
            changed,
        )?;
        if !contents.is_empty() || reached.len() != r.files.len() || g.is_revoked() {
            return Err(changed());
        }
        return Ok(());
    }
    validate_files(g, &r.language, &r.files).await?;
    if let Some(c) = &r.coding
        && r.phase != "applied"
    {
        for name in c.created.keys() {
            let (parent, leaf) = name.rsplit_once('/').ok_or_else(changed)?;
            let dir = listing(g, parent).await?;
            if dir.omitted_unsupported
                || dir
                    .entries
                    .iter()
                    .any(|v| v.name.eq_ignore_ascii_case(leaf))
            {
                return Err(changed());
            }
        }
    }
    Ok(())
}
pub(super) async fn validate_files(
    g: &WorkspaceGrant,
    language: &str,
    files: &std::collections::BTreeMap<String, String>,
) -> Result<()> {
    checked_sources(g, language, files).await.map(|_| ())
}

pub(super) async fn checked_sources(
    g: &WorkspaceGrant,
    language: &str,
    files: &std::collections::BTreeMap<String, String>,
) -> Result<std::collections::BTreeMap<String, String>> {
    let mut expected = BTreeSet::new();
    let mut layout = None;
    match language {
        "rust" => {
            let hash = files.get("Cargo.toml").ok_or_else(changed)?;
            layout = Some(cargo_inventory(g, Some(hash), &mut expected).await?);
        }
        "python" | "typescript" => {
            listing(g, ".").await?;
            expected.insert(script_manifest(language).ok_or_else(changed)?.to_string());
            for dir in ["src", "tests"] {
                inventory(g, dir.into(), &mut expected).await?;
            }
        }
        "dart" => {
            listing(g, ".").await?;
            expected.insert("pubspec.yaml".to_string());
            if !files
                .keys()
                .any(|k| k.starts_with("test/") && k.ends_with("_test.dart"))
            {
                return Err(changed());
            }
            for dir in ["lib", "test"] {
                inventory(g, dir.to_string(), &mut expected).await?;
            }
        }
        _ => return Err(changed()),
    }
    if !expected.iter().eq(files.keys()) {
        return Err(changed());
    }
    let mut remaining = TOTAL_LIMIT;
    let mut contents = std::collections::BTreeMap::new();
    for (name, hash) in files {
        let data = file(g, name, Some(hash), FILE_LIMIT).await?;
        remaining = remaining.checked_sub(data.len()).ok_or_else(changed)?;
        contents.insert(name.clone(), data);
    }
    if let Some(ws) = layout {
        cargo_layout::validate(&ws, &contents).map_err(|_| changed())?;
    }
    if g.is_revoked() {
        return Err(changed());
    }
    Ok(contents)
}
pub(crate) async fn inspect(handle: String, scope: HostWorkspaceRef) -> Result<ProjectReportView> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        let grant = selected_workspace_grant(
            registry.current(&handle)?,
            &scope.workspace_id,
            &scope.permission_version,
            &scope.session_token,
        )?;
        rt.block_on(async {
            let text = file(&grant, REPORT, None, 256 * 1024)
                .await
                .map_err(|_| failure("PROJECT_REPORT_MISSING"))?;
            let r: Report =
                serde_json::from_str(&text).map_err(|_| failure("PROJECT_REPORT_INVALID"))?;
            if !r.valid() {
                return Err(failure("PROJECT_REPORT_INVALID"));
            }
            validate_tree(&grant, &r).await?;
            let fingerprint = digest(&text);
            file(&grant, REPORT, Some(&fingerprint), 256 * 1024).await?;
            if grant.is_revoked() {
                return Err(changed());
            }
            Ok(view(r, fingerprint))
        })
    })
    .await
}
pub(super) fn view(r: Report, fingerprint: String) -> ProjectReportView {
    ProjectReportView {
        case_results: None,
        coding: r.coding.map(|c| ProjectCodingView {
            created: c
                .created
                .into_iter()
                .map(|(path, sha256)| CreatedModule { path, sha256 })
                .collect(),
            goal: c.goal,
            model_sha256: c.model_sha256,
            suite_sha256: c.suite_sha256,
            steps: c
                .steps
                .into_iter()
                .map(|t| ProjectTrialView {
                    path: t.path,
                    symbol: t.symbol,
                    method: t.method,
                    state: t.state,
                    passed: t.passed,
                })
                .collect(),
        }),
        language: r.language,
        phase: r.phase,
        paths: r.files.into_keys().collect(),
        fingerprint,
        passed: r.baseline.passed,
        failed: r.baseline.failed,
        attempts: r.attempts,
        rechecked_passed: r.verified.as_ref().map(|v| v.passed),
        rechecked_failed: r.verified.as_ref().map(|v| v.failed),
        diagnostics: r.baseline.diagnostics,
        diff: r.diff,
    }
}
