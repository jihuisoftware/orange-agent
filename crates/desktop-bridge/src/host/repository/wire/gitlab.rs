//! Only GitLab.com v4. Resolve a reviewed namespace once and keep the
//! numeric project ID fixed for every request in that operation.
use super::*;

pub(super) fn encode(value: &str) -> String {
    let mut out = String::new();
    for b in value.bytes() {
        if b.is_ascii_alphanumeric() || b"_-.~".contains(&b) {
            out.push(b as char);
        } else {
            use std::fmt::Write;
            write!(out, "%{b:02X}").expect("string writer");
        }
    }
    out
}

fn project(name: &str, data: &Value, authenticated: bool) -> Result<(u64, RepositoryRecord)> {
    let id = data["id"].as_u64().filter(|n| *n != 0).ok_or_else(schema)?;
    let path = label(data, "path_with_namespace")?;
    let visibility = label(data, "visibility")?;
    if !path.eq_ignore_ascii_case(name)
        || !matches!(visibility.as_str(), "private" | "internal" | "public")
        || (!authenticated && visibility != "public")
    {
        return Err(schema());
    }
    let (description, truncated) = text(data, "description")?;
    Ok((
        id,
        RepositoryRecord {
            repository: name.to_owned(),
            title: path,
            number: 0,
            state: visibility,
            text: description,
            truncated,
        },
    ))
}

fn work_item(
    p: &RepositoryReadReview,
    id: u64,
    v: &Value,
    merge: bool,
    detail: bool,
) -> Result<RepositoryRecord> {
    let name = &p.repositories[0];
    let number = u32::try_from(v["iid"].as_u64().ok_or_else(schema)?).map_err(|_| schema())?;
    let url = string(v, "web_url")?;
    let routes: &[&str] = if merge {
        &["merge_requests"]
    } else {
        &["issues", "work_items"]
    };
    if number == 0
        || (detail && number.to_string() != p.target)
        || v["project_id"] != id
        || !routes.iter().any(|kind| {
            url.eq_ignore_ascii_case(&format!("https://gitlab.com/{name}/-/{kind}/{number}"))
        })
    {
        return Err(schema());
    }
    let state = label(v, "state")?;
    if !matches!(state.as_str(), "opened" | "closed" | "reopened")
        && !(merge && matches!(state.as_str(), "merged" | "locked"))
    {
        return Err(schema());
    }
    let (body, truncated) = if detail {
        text(v, "description")?
    } else {
        (String::new(), false)
    };
    Ok(RepositoryRecord {
        repository: name.clone(),
        title: label(v, "title")?,
        number,
        state,
        text: body,
        truncated,
    })
}

async fn file(s: &mut Session, p: &RepositoryReadReview, id: u64) -> Result<RepositoryRecord> {
    let name = &p.repositories[0];
    let route = format!(
        "/repository/files/{}?ref={}",
        encode(&p.target),
        encode(&p.revision)
    );
    let (blob, _) = s.request(p, name, Some(id), &route).await?;
    let commit = string(&blob, "commit_id")?;
    let sha = string(&blob, "blob_id")?;
    let size = blob["size"].as_u64().ok_or_else(schema)?;
    if !oid(commit)
        || !oid(sha)
        || blob["file_path"] != p.target
        || blob["ref"] != p.revision
        || blob["encoding"] != "base64"
    {
        return Err(schema());
    }
    if size > 32768 {
        return Err(large());
    }
    // File metadata alone does not attest mode. Verify the same snapshot in
    // the directory listing, without following pagination URLs from headers.
    let parent = p
        .target
        .rsplit_once('/')
        .map(|(path, _)| format!("&path={}", encode(path)))
        .unwrap_or_default();
    for page in 1..=4 {
        let list = format!("/repository/tree?ref={commit}&per_page=100&page={page}{parent}");
        let (tree, more) = s.request(p, name, Some(id), &list).await?;
        let items = tree
            .as_array()
            .filter(|a| a.len() <= 100)
            .ok_or_else(schema)?;
        let mut rows = items.iter().filter(|r| r["path"] == p.target);
        if let Some(entry) = rows.next() {
            if rows.next().is_some() || entry["id"] != sha {
                return Err(schema());
            }
            if entry["type"] != "blob" || !matches!(string(entry, "mode")?, "100644" | "100755") {
                return Err(failure("REPOSITORY_FILE"));
            }
            return blob_record(name, p, sha.to_owned(), size, &blob);
        }
        if !more {
            return Err(schema());
        }
    }
    Err(large())
}

pub(super) async fn run(
    s: &mut Session,
    p: &RepositoryReadReview,
) -> Result<(Vec<RepositoryRecord>, bool)> {
    let mut rows = vec![];
    let mut has_next = false;
    for name in &p.repositories {
        let (data, _) = s.get(p, name, "").await?;
        let (id, metadata) = project(name, &data, p.authenticated)?;
        match p.action.as_str() {
            "list_projects" => rows.push(metadata),
            "read_file" => rows.push(file(s, p, id).await?),
            "read_issue" | "list_issues" | "list_merge_requests" | "read_merge_request" => {
                let merge = p.action.contains("merge_request");
                let group = if merge { "merge_requests" } else { "issues" };
                let detail = p.action.starts_with("read_");
                let route = if detail {
                    format!("/{group}/{}", p.target)
                } else {
                    format!("/{group}?state=opened&per_page={PAGE}&page={}", p.page)
                };
                let (data, more) = s.request(p, name, Some(id), &route).await?;
                if detail {
                    rows.push(work_item(p, id, &data, merge, true)?)
                } else {
                    for v in data
                        .as_array()
                        .filter(|a| a.len() <= PAGE)
                        .ok_or_else(schema)?
                    {
                        rows.push(work_item(p, id, v, merge, false)?)
                    }
                    has_next = more && p.page < 1000;
                }
            }
            _ => return Err(invalid()),
        }
    }
    Ok((rows, has_next))
}
