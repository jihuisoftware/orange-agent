//! Nonpersistent project references. Paths identify local sources, never model messages.
use super::{
    HostWorkspaceRef, Result, StudioAttachment, StudioReferencePlan, WorkspaceGrant, allowed_file,
    chat, failure, invalid, linked, preview_file, storage,
};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;

const COUNT: usize = 6;
const LIMIT: usize = 3000;
const RESERVED: usize = 600;

fn selection(paths: &[String]) -> Result<()> {
    let mut seen = BTreeSet::new();
    if !(1..=COUNT).contains(&paths.len())
        || paths
            .iter()
            .any(|p| !allowed_file(p) || !seen.insert(p.to_lowercase()))
    {
        return Err(failure("STUDIO_SELECTION"));
    }
    Ok(())
}

fn message(files: &[StudioAttachment]) -> Result<String> {
    let mut text = String::from("Reference excerpts (JSON strings):\n");
    for (index, file) in files.iter().enumerate() {
        text.push_str(&format!(
            "[{}] {}\n",
            index + 1,
            serde_json::to_string(&file.text).map_err(storage)?
        ));
    }
    text.push_str("Question: ");
    Ok(text)
}

#[cfg(test)]
fn plan(
    project: &str,
    scope: &HostWorkspaceRef,
    files: Vec<StudioAttachment>,
) -> Result<StudioReferencePlan> {
    bounded_plan(project, scope, files, LIMIT)
}

async fn input_limit(handle: &str) -> Result<usize> {
    let key = handle.to_owned();
    crate::actor::call(key.clone(), move |registry, _| {
        let h = registry.current(&key)?;
        Ok(h.model.as_ref().map_or(LIMIT, |m| {
            orange_agent_runtime::engine::diagnosis::excerpt_budget(m.view.context_tokens, 256, 0)
        }))
    })
    .await
}

fn bounded_plan(
    project: &str,
    scope: &HostWorkspaceRef,
    mut files: Vec<StudioAttachment>,
    limit: usize,
) -> Result<StudioReferencePlan> {
    selection(&files.iter().map(|f| f.path.clone()).collect::<Vec<_>>())?;
    let mut size = files
        .iter()
        .map(|f| serde_json::to_string(&f.text).map(|s| s.len() - 2))
        .collect::<std::result::Result<Vec<_>, _>>()
        .map_err(storage)?;
    let overhead = message(&files)?.len() - size.iter().sum::<usize>();
    let mut remaining = limit
        .checked_sub(RESERVED + overhead)
        .ok_or_else(|| failure("CHAT_LIMIT"))?;
    // Distribute by encoded length. A long early file cannot crowd out a short later one.
    let mut order = (0..files.len()).collect::<Vec<_>>();
    order.sort_by_key(|i| size[*i]);
    for (pos, i) in order.into_iter().enumerate() {
        let available = remaining / (files.len() - pos);
        let f = &mut files[i];
        if size[i] > available {
            let mut used = 0;
            let mut end = 0;
            for c in f.text.chars() {
                let cost = match c {
                    '"' | '\\' | '\n' | '\r' | '\t' | '\u{8}' | '\u{c}' => 2,
                    '\0'..='\u{1f}' => 6,
                    _ => c.len_utf8(),
                };
                if used + cost > available {
                    break;
                }
                used += cost;
                end += c.len_utf8();
            }
            f.text.truncate(end);
            f.truncated = true;
            size[i] = used;
        }
        if f.text.trim().is_empty() {
            return Err(failure("STUDIO_EMPTY_EXCERPT"));
        }
        remaining -= size[i];
    }
    let bytes = message(&files)?.len();
    if bytes + RESERVED > limit {
        return Err(failure("CHAT_LIMIT"));
    }
    let payload = serde_json::to_vec(&(
        "studio-files-v1",
        project,
        &scope.workspace_id,
        &scope.permission_version,
        &scope.session_token,
        &files,
        bytes,
        limit,
    ))
    .map_err(storage)?;
    Ok(StudioReferencePlan {
        files,
        fingerprint: hex::encode(Sha256::digest(payload)),
        used_bytes: bytes as u32,
        limit_bytes: limit as u32,
    })
}

async fn load(
    g: &WorkspaceGrant,
    project: &str,
    scope: &HostWorkspaceRef,
    paths: Vec<String>,
    limit: usize,
) -> Result<StudioReferencePlan> {
    selection(&paths)?;
    let mut files = Vec::with_capacity(paths.len());
    for path in paths {
        files.push(preview_file(g, path, None).await?);
    }
    if g.is_revoked() {
        return Err(failure("STUDIO_LOCKED"));
    }
    bounded_plan(project, scope, files, limit)
}

pub(crate) async fn preview(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
    paths: Vec<String>,
) -> Result<StudioReferencePlan> {
    let grant = linked(handle.clone(), project.clone(), scope.clone()).await?;
    let selection = load(&grant, &project, &scope, paths, input_limit(&handle).await?).await?;
    linked(handle, project, scope).await?;
    if grant.is_revoked() {
        return Err(failure("STUDIO_LOCKED"));
    }
    Ok(selection)
}

pub(in crate::host) async fn check(
    grant: &WorkspaceGrant,
    files: &[StudioAttachment],
) -> Result<()> {
    for f in files {
        let current = preview_file(grant, f.path.clone(), Some(f.sha256.clone())).await?;
        if !current.text.starts_with(&f.text) || current.total_bytes != f.total_bytes {
            return Err(failure("STUDIO_FILE_CHANGED"));
        }
    }
    Ok(())
}

fn input(bundle: &StudioReferencePlan, question: &str) -> Result<String> {
    let question = question.trim();
    if question.is_empty() || question.contains('\0') {
        return Err(invalid());
    }
    let mut prompt = message(&bundle.files)?;
    if prompt.len() + question.len() > LIMIT.min(bundle.limit_bytes as usize) {
        return Err(failure("CHAT_LIMIT"));
    }
    prompt.push_str(question);
    Ok(prompt)
}

pub(crate) enum Question {
    Plain(String),
    Search { question: String, term: String },
}

/// The response text uses the same numbered excerpts shown by the client.
/// Filtering never renumbers a file or sends a pathname to the model.
pub(in crate::host) fn matched_input(
    files: &[StudioAttachment],
    term: &str,
    read: &[String],
    question: &str,
) -> Option<String> {
    let mut prompt = String::from("Reference excerpts (JSON strings):\n");
    let mut rows = read.iter();
    for (i, file) in files
        .iter()
        .enumerate()
        .filter(|(_, f)| f.text.contains(term))
    {
        let text = rows.next()?;
        if *text != file.text {
            return None;
        }
        prompt.push_str(&format!(
            "[{}] {}\n",
            i + 1,
            serde_json::to_string(text).ok()?
        ));
    }
    prompt.push_str("Question: ");
    prompt.push_str(question);
    (rows.next().is_none() && !read.is_empty() && prompt.len() <= LIMIT).then_some(prompt)
}

pub(crate) async fn ask(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
    approved: StudioReferencePlan,
    request: String,
    model: String,
    question: Question,
) -> Result<String> {
    let answer = async {
        if approved.files.len() > COUNT {
            return Err(invalid());
        }
        let g = linked(handle.clone(), project.clone(), scope.clone()).await?;
        let paths = approved.files.iter().map(|f| f.path.clone()).collect();
        let fresh = load(&g, &project, &scope, paths, input_limit(&handle).await?).await?;
        if fresh != approved {
            return Err(failure("STUDIO_FILE_CHANGED"));
        }
        let (prompt, delivery) = match question {
            Question::Plain(text) => (
                input(&fresh, &text)?,
                chat::Delivery::Attachment(g.clone(), fresh.files.clone()),
            ),
            Question::Search { question, term } => {
                input(&fresh, &question)?;
                (
                    question.trim().to_owned(),
                    chat::Delivery::ProjectSearch(g.clone(), fresh.files.clone(), term),
                )
            }
        };
        linked(handle.clone(), project.clone(), scope.clone()).await?;
        check(&g, &fresh.files).await?;
        let output = chat::perform(
            handle.clone(),
            request.clone(),
            model,
            vec![],
            prompt,
            delivery,
        )
        .await?;
        let current = linked(handle.clone(), project, scope).await?;
        check(&current, &fresh.files).await?;
        if current.is_revoked() || g.is_revoked() {
            return Err(failure("STUDIO_LOCKED"));
        }
        Ok(output)
    }
    .await;
    if answer.is_err() {
        // Consume the one-use chat reservation on preflight failures as well.
        let _ = crate::actor::cancel_chat(&handle, &request);
    }
    answer
}

#[cfg(test)]
mod tests {
    use super::*;
    fn scope() -> HostWorkspaceRef {
        HostWorkspaceRef {
            workspace_id: "docs".into(),
            permission_version: "3".into(),
            session_token: "temporary-only".into(),
        }
    }
    fn sample(i: usize, body: &str) -> StudioAttachment {
        StudioAttachment {
            path: format!("internal-{i}.txt"),
            sha256: hex::encode(Sha256::digest(body.as_bytes())),
            text: body.into(),
            total_bytes: body.len().to_string(),
            truncated: false,
        }
    }

    #[test]
    fn model_capacity_binds_preview_and_rejects_a_short_window() {
        let files = vec![sample(0, &"例".repeat(500)), sample(1, "short")];
        let narrow = bounded_plan("p", &scope(), files.clone(), 950).unwrap();
        let wide = bounded_plan("p", &scope(), files.clone(), 3000).unwrap();
        assert_eq!(narrow.limit_bytes, 950);
        assert!(narrow.used_bytes <= 350 && narrow.files[0].truncated);
        assert_eq!(narrow.files[1].text, "short");
        assert_ne!(wide.fingerprint, narrow.fingerprint);
        assert!(input(&narrow, &"a".repeat(951 - narrow.used_bytes as usize)).is_err());
        assert!(bounded_plan("p", &scope(), files, 128).is_err());
    }

    #[test]
    fn balanced_utf8_and_encoded_budget_includes_question_and_frame() {
        for body in [
            "a".repeat(1800),
            "💡".repeat(450),
            "文".repeat(600),
            "\"".repeat(1800),
            "\\\n".repeat(900),
            "\u{1f}".repeat(1800),
        ] {
            for n in 1..=COUNT {
                let original = (0..n).map(|i| sample(i, &body)).collect();
                let p = plan("p", &scope(), original).expect("safe prefixes");
                assert!(p.used_bytes as usize <= LIMIT - RESERVED);
                let first = p.files[0].text.len();
                assert!(first > 0);
                for f in &p.files {
                    assert!(body.starts_with(&f.text));
                    assert!(first.abs_diff(f.text.len()) <= 4);
                    assert_eq!(f.truncated, f.text.len() < body.len());
                }
                let n = LIMIT - p.used_bytes as usize;
                assert_eq!(input(&p, &"a".repeat(n)).expect("at limit").len(), LIMIT);
                assert_eq!(
                    input(&p, &"a".repeat(n + 1)).expect_err("over limit").code,
                    "CHAT_LIMIT"
                );
                assert!(input(&p, "  ").is_err());
                assert!(input(&p, "a\0b").is_err());
            }
        }
    }
    #[test]
    fn metadata_stays_local_and_short_inputs_survive_rebalancing() {
        let long = "橙".repeat(600);
        let plan = plan(
            "private-project",
            &scope(),
            vec![sample(1, &long), sample(2, "ABC"), sample(3, &long)],
        )
        .expect("mixed");
        assert!(plan.files[0].truncated && plan.files[2].truncated);
        assert_eq!(plan.files[1].text, "ABC");
        assert!(!plan.files[1].truncated);
        let prompt = input(&plan, "extract the ID").expect("question");
        for private in [
            "internal-",
            "private-project",
            "temporary-only",
            &plan.files[0].sha256,
        ] {
            assert!(!prompt.contains(private));
        }
        assert!(prompt.contains("[2] \"ABC\""));
        assert!(prompt.ends_with("Question: extract the ID"));
    }
    #[test]
    fn selection_binds_order_grant_project_and_whole_file() {
        let pair = vec![sample(1, "red"), sample(2, "blue")];
        let tag = |project: &str, s: &HostWorkspaceRef, files: Vec<StudioAttachment>| {
            plan(project, s, files).expect("valid").fingerprint
        };
        let original = tag("p", &scope(), pair.clone());
        assert_ne!(
            original,
            tag("p", &scope(), pair.clone().into_iter().rev().collect())
        );
        assert_ne!(original, tag("other", &scope(), pair.clone()));
        let mut changed = scope();
        changed.session_token.push('2');
        assert_ne!(original, tag("p", &changed, pair.clone()));
        let mut copy = pair.clone();
        copy[0].sha256 = "e".repeat(64);
        assert_ne!(original, tag("p", &scope(), copy));
        assert!(selection(&[]).is_err());
        assert!(selection(&["a.md".into(), "A.md".into()]).is_err());
        assert!(selection(&[".env".into()]).is_err());
        assert!(selection(&(0..=COUNT).map(|i| format!("f{i}.txt")).collect::<Vec<_>>()).is_err());
    }
}
