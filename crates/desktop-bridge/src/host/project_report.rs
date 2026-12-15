//! Inspect a developer-exported report strictly through existing workspace grants.
//! File hashes establish freshness, not the provenance of external test results.
use super::{BridgeError, failure, project_schema::*, selected_workspace_grant};
use crate::api::{
    checks::{ProjectCodingView, ProjectReportView, ProjectTrialView},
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
async fn validate_tree(g: &WorkspaceGrant, r: &Report) -> Result<()> {
    let WorkspaceResult::ListDirectory(root) = execute(
        g,
        WorkspaceRequest::ListDirectory(ListDirectoryArgs {
            path: ".".into(),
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
    let mut expected = BTreeSet::new();
    let dirs = match r.language.as_str() {
        "rust" => {
            expected.extend(["Cargo.toml".to_string(), "Cargo.lock".to_string()]);
            if !r.files.contains_key("src/lib.rs") {
                return Err(changed());
            }
            ["src", "tests"]
        }
        "dart" => {
            expected.insert("pubspec.yaml".to_string());
            if !r
                .files
                .keys()
                .any(|k| k.starts_with("test/") && k.ends_with("_test.dart"))
            {
                return Err(changed());
            }
            ["lib", "test"]
        }
        _ => return Err(changed()),
    };
    for dir in dirs {
        if dir == "tests" && !root.entries.iter().any(|entry| entry.name == dir) {
            continue;
        }
        let WorkspaceResult::SearchFiles(list) = execute(
            g,
            WorkspaceRequest::SearchFiles(SearchFilesArgs {
                path: dir.into(),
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
    }
    if !expected.iter().eq(r.files.keys()) {
        return Err(changed());
    }
    let mut remaining = TOTAL_LIMIT;
    for (name, hash) in &r.files {
        let data = file(g, name, Some(hash), FILE_LIMIT).await?;
        remaining = remaining.checked_sub(data.len()).ok_or_else(changed)?;
    }
    Ok(())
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
            Ok(ProjectReportView {
                coding: r.coding.map(|c| ProjectCodingView {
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
            })
        })
    })
    .await
}
