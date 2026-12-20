//! Read-only source lookup through the original project capability. The
//! untrusted display excerpt is never used as evidence for a later question.
use super::*;
use orange_protocol::tools::SearchTextArgs;

pub(super) fn search_path(dir: &str) -> bool {
    dir == "."
        || !dir.is_empty()
            && dir.len() <= 512
            && !dir.chars().any(char::is_control)
            && dir
                .split('/')
                .all(|p| !p.is_empty() && !p.starts_with('.') && !p.contains(['\\', ':']))
}

pub(crate) async fn find(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
    directory: String,
    pattern: String,
    query: String,
    case_sensitive: bool,
) -> Result<StudioSearch> {
    if !search_path(&directory)
        || query.trim().is_empty()
        || query.len() > 256
        || query.contains(['\0', '\r', '\n'])
        || pattern.is_empty()
        || pattern.len() > 256
    {
        return Err(invalid());
    }
    let grant = linked(handle, project, scope).await?;
    let req = WorkspaceRequest::SearchText(SearchTextArgs {
        path: directory,
        query,
        glob: Some(pattern),
        limit: Some(60),
        regular_expression: Some(false),
        case_sensitive: Some(case_sensitive),
    });
    let result = grant
        .execute(grant.owner(), grant.environment(), grant.policy(), req)
        .await
        .map_err(|_| failure("STUDIO_FILE_SEARCH"))?;
    let WorkspaceResult::SearchText(found) = result.result() else {
        return Err(invalid());
    };
    if grant.is_revoked() {
        return Err(failure("STUDIO_LOCKED"));
    }
    let mut hits = vec![];
    for row in &found.matches {
        if !allowed_file(&row.path) {
            continue;
        }
        hits.push(StudioMatch {
            path: row.path.clone(),
            sha256: row.sha256.clone(),
            line: row.line.parse().map_err(|_| invalid())?,
            excerpt: row.excerpt.clone(),
            shortened: row.excerpt_truncated,
        });
    }
    Ok(StudioSearch {
        incomplete: found.truncated
            || found.omitted_unsupported
            || hits.len() != found.matches.len(),
        hits,
        files: found.scanned_files.into(),
        bytes: found.scanned_bytes.clone(),
    })
}

pub(crate) async fn excerpt(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
    hit: StudioMatch,
) -> Result<StudioAttachment> {
    if !allowed_file(&hit.path) || hit.line == 0 || !orange_protocol::valid_digest(&hit.sha256) {
        return Err(invalid());
    }
    let grant = linked(handle, project, scope).await?;
    let req = WorkspaceRequest::ReadFile(ReadFileArgs {
        path: hit.path.clone(),
        max_bytes: Some(1700),
        start_byte: None,
        start_line: Some(hit.line),
        end_line: Some(hit.line.checked_add(9).ok_or_else(invalid)?),
        expected_sha256: Some(hit.sha256.clone()),
    });
    let reply = grant
        .execute(grant.owner(), grant.environment(), grant.policy(), req)
        .await
        .map_err(|_| failure("STUDIO_FILE_CHANGED"))?;
    let WorkspaceResult::ReadFile(f) = reply.result() else {
        return Err(invalid());
    };
    if grant.is_revoked()
        || f.path != hit.path
        || f.sha256 != hit.sha256
        || f.content.contains('\0')
        || f.content.trim().is_empty()
        || f.content.len() > 1700
        || hit.excerpt.is_empty()
        || !f
            .content
            .lines()
            .next()
            .is_some_and(|line| line.contains(hit.excerpt.trim_end_matches('\r')))
    {
        return Err(failure("STUDIO_FILE_CHANGED"));
    }
    Ok(StudioAttachment {
        path: f.path.clone(),
        sha256: f.sha256.clone(),
        text: f.content.clone(),
        total_bytes: f.total_bytes.clone(),
        truncated: f.truncated,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scope_is_relative_and_never_enters_private_or_parent_paths() {
        assert!(search_path("."));
        assert!(search_path("crates/desktop-bridge/src"));
        for path in [
            "",
            "..",
            "/tmp",
            "~/.config",
            "src/../private",
            "src//module",
            "a\\b",
            ".git/objects",
        ] {
            assert!(!search_path(path));
        }
    }
}
