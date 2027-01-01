//! A model names actions, not filesystem paths, URLs, SQL, or permission grants.
//! Each privileged action still goes through its own reviewed executor.
use super::*;
use crate::api::studio::{AssistantSource, AssistantStep};
use orange_protocol::tools::SearchTextArgs;
use serde::Deserialize;
use std::collections::BTreeSet;

const MAX_STEPS: usize = 6;
const MAX_HITS: usize = 8;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Proposal {
    steps: Vec<Instruction>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Instruction {
    tool: String,
    #[serde(default)]
    query: String,
}

struct Spec {
    name: &'static str,
    title: &'static str,
    permission: &'static str,
}
const fn item(name: &'static str, title: &'static str, permission: &'static str) -> Spec {
    Spec {
        name,
        title,
        permission,
    }
}

const TOOLS: &[Spec] = &[
    item("history", "查找相关问答", "read"),
    item("results", "查找定稿和交付记录", "read"),
    item("files", "检索项目文件", "read"),
    item("database", "统计当前项目记录", "read"),
    item("sales_review", "核对本会话销售报告与修订差额", "read"),
    item("sales", "汇总销售数据并生成报告", "files"),
    item("web", "检索网页与引用", "network"),
    item("browser", "浏览指定的公开网页", "network"),
    item("document", "阅读和对比文档", "files"),
    item("write", "编写并另存文档", "write"),
    item("code", "检查工程和隔离复测", "sandbox"),
    item("terminal", "终端处理选定文本", "terminal"),
    item("mcp", "运行已配置的工具", "plugin"),
];

impl Spec {
    fn workspace(&self) -> bool {
        matches!(self.name, "code" | "files")
    }
    fn available(&self) -> bool {
        self.name != "terminal" || cfg!(any(target_os = "macos", target_os = "linux"))
    }
}

fn spec(id: &str) -> Result<&'static Spec> {
    TOOLS
        .iter()
        .find(|t| t.name == id)
        .ok_or_else(|| failure("AGENT_TOOL_UNKNOWN"))
}
pub(super) fn tool(id: &str) -> Result<(&'static str, &'static str)> {
    let t = spec(id)?;
    Ok((t.title, t.permission))
}

pub(crate) async fn catalog(handle: String, scope: StudioToolScope) -> Result<Vec<AssistantStep>> {
    local(handle, move |h, c| {
        let has_folder = verify_scope(h, c, &scope)?.is_some();
        Ok(TOOLS
            .iter()
            .filter(|t| t.available() && (has_folder || !t.workspace()))
            .map(|t| AssistantStep {
                tool: t.name.into(),
                title: t.title.into(),
                permission: t.permission.into(),
                query: String::new(),
            })
            .collect())
    })
    .await
}

pub(super) fn decode(raw: &str, workspace: bool) -> Result<Vec<AssistantStep>> {
    if raw.len() > 4096 {
        return Err(invalid());
    }
    let raw = raw.trim();
    let clean = raw
        .strip_prefix("```json")
        .or_else(|| raw.strip_prefix("```"))
        .and_then(|s| s.strip_suffix("```"))
        .unwrap_or(raw);
    let plan: Proposal =
        serde_json::from_str(clean.trim()).map_err(|_| failure("AGENT_PLAN_INVALID"))?;
    if !(1..=MAX_STEPS).contains(&plan.steps.len()) {
        return Err(invalid());
    }
    let mut seen = BTreeSet::new();
    let mut steps = vec![];
    for call in plan.steps {
        let (title, permission) = tool(&call.tool)?;
        let query = call.query.trim();
        let definition = spec(&call.tool)?;
        if !definition.available() {
            return Err(invalid());
        }
        if definition.workspace() && !workspace {
            return Err(failure("AGENT_FOLDER_REQUIRED"));
        }
        if query.len() > 144
            || query.chars().any(char::is_control)
            || (matches!(call.tool.as_str(), "history" | "files") && query.is_empty())
            || (!matches!(call.tool.as_str(), "history" | "files" | "results" | "web")
                && !query.is_empty())
            || call.tool == "web"
                && (query.contains(['/', ':', '\\'])
                    || super::super::gateway::requires_local(query))
            || !seen.insert((call.tool.clone(), query.to_ascii_lowercase()))
        {
            return Err(failure("AGENT_PLAN_INVALID"));
        }
        steps.push(AssistantStep {
            tool: call.tool,
            query: query.into(),
            title: title.into(),
            permission: permission.into(),
        })
    }
    Ok(steps)
}

pub(crate) async fn plan(
    handle: String,
    scope: StudioToolScope,
    proposal: String,
) -> Result<Vec<AssistantStep>> {
    local(handle, move |h, c| {
        let workspace = verify_scope(h, c, &scope)?.is_some();
        decode(&proposal, workspace)
    })
    .await
}

fn source(
    kind: &str,
    query: &str,
    locator: String,
    title: String,
    body: String,
    revision: &str,
    private: bool,
) -> Result<AssistantSource> {
    let local_only = private || super::super::gateway::requires_local(&body);
    let digest = orange_protocol::request_digest(
        "studio-source-v1",
        &(kind, query, &locator, &title, &body, revision, local_only),
    )
    .map_err(storage)?;
    Ok(AssistantSource {
        kind: kind.into(),
        query: query.into(),
        locator,
        title,
        body,
        digest,
        local_only,
    })
}

fn history(c: &Connection, project: &str, query: &str) -> Result<Vec<AssistantSource>> {
    let term = query.to_ascii_lowercase();
    let mut stmt = c
        .prepare(
            "WITH ranked AS (
         SELECT s.id,s.revision,s.title,t.ordinal,s.pinned,s.updated,
          ROW_NUMBER() OVER(PARTITION BY s.id ORDER BY t.ordinal DESC) AS depth
         FROM studio_turns_v1 t JOIN studio_sessions_v1 s ON s.id=t.session
         JOIN studio_usage_v1 u ON u.session=s.id AND u.ordinal=t.ordinal
         WHERE s.project=?1 AND s.archived=0 AND s.pending IS NULL
          AND json_extract(u.usage,'$.selection.protocol') NOT LIKE 'partial:%'
          AND (instr(lower(t.question),?2)>0 OR instr(lower(t.answer),?2)>0))
         SELECT id,revision,title,ordinal FROM ranked
         ORDER BY depth,pinned DESC,updated DESC,id,ordinal DESC LIMIT 8",
        )
        .map_err(storage)?;
    let rows = stmt
        .query_map(params![project, term], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, u32>(3)?,
            ))
        })
        .map_err(storage)?;
    let mut hits = vec![];
    for row in rows {
        let (id, rev, title, n) = row.map_err(storage)?;
        let room = read(c, &id)?;
        let t = room
            .turns
            .get(n.checked_sub(1).ok_or_else(changed)? as usize)
            .ok_or_else(changed)?;
        let selection = t.usage.as_ref().ok_or_else(changed)?.selection.clone();
        let restricted = device::check_selected(&t.question, &room.turns, &selection).is_err()
            || super::super::gateway::requires_local(&t.answer);
        let excerpt = matched_excerpt(&t.answer, &term)
            .unwrap_or_else(|| t.answer[..t.answer.floor_char_boundary(700)].to_owned());
        let q = matched_excerpt(&t.question, &term)
            .unwrap_or_else(|| t.question[..t.question.floor_char_boundary(200)].to_owned());
        hits.push(source(
            "history",
            query,
            format!("{id}/{n}"),
            format!("{title} · 第 {n} 轮"),
            format!("问：{q}\n答：{excerpt}"),
            &rev,
            restricted,
        )?);
    }
    Ok(hits)
}

fn results(c: &Connection, project: &str, query: &str) -> Result<Vec<AssistantSource>> {
    let term = query.to_ascii_lowercase();
    let mut out = Vec::new();
    let mut goals = c
        .prepare(
            "SELECT g.id FROM local_text_goals_v1 g
        JOIN studio_sessions_v1 s ON s.id=json_extract(g.body,'$.origin.session_id')
        WHERE s.project=?1 AND s.archived=0 AND s.pending IS NULL
          AND json_extract(g.body,'$.origin.project_id')=?1 AND json_extract(g.body,'$.accepted')=1
          AND (instr(lower(json_extract(g.body,'$.objective')),?2)>0
               OR instr(lower(json_extract(g.body,'$.outputs[#-1]')),?2)>0)
        ORDER BY g.updated DESC,g.id LIMIT 6",
        )
        .map_err(storage)?;
    for id in goals
        .query_map(params![project, term], |r| r.get::<_, String>(0))
        .map_err(storage)?
    {
        let id = id.map_err(storage)?;
        let g = super::super::goals::read(c, &id)?;
        if !g.accepted || g.pending.is_some() {
            return Err(changed());
        }
        let final_text = g.outputs.last().ok_or_else(changed)?;
        let excerpt = if term.is_empty() {
            None
        } else {
            matched_excerpt(final_text, &term)
        }
        .unwrap_or_else(|| final_text[..final_text.floor_char_boundary(1200)].into());
        let restricted = g
            .outputs
            .iter()
            .chain(&g.steps)
            .chain([&g.objective, &g.criterion, &g.proposal])
            .any(|s| super::super::gateway::requires_local(s));
        out.push(source(
            "results",
            query,
            format!("goal/{id}"),
            format!(
                "定稿 · {}",
                g.objective.chars().take(36).collect::<String>()
            ),
            excerpt,
            &g.revision,
            restricted,
        )?);
    }
    let mut receipts=c.prepare(
        "WITH receipts AS (
           SELECT session, kind, digest, created FROM studio_deliveries_v1
            WHERE project=?1 AND state IN ('completed','applied','passed')
           UNION ALL SELECT session,'sales',report,created FROM studio_sales_outputs_v1 WHERE project=?1 AND confirmed=1)
         SELECT s.id,s.title,s.revision,r.kind,r.digest FROM receipts r JOIN studio_sessions_v1 s ON s.id=r.session
         WHERE s.project=?1 AND s.archived=0 AND s.pending IS NULL AND
            (instr(lower(s.title),?2)>0 OR instr(lower(r.kind),?2)>0)
         ORDER BY r.created DESC,r.digest LIMIT 8").map_err(storage)?;
    let rows = receipts
        .query_map(params![project, term], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
            ))
        })
        .map_err(storage)?;
    for row in rows {
        if out.len() >= MAX_HITS {
            break;
        }
        let (id, title, rev, kind, digest) = row.map_err(storage)?;
        let label = match kind.as_str() {
            "markdown" => "研究报告",
            "sales" => "销售报告",
            _ => "工程复测",
        };
        out.push(source(
            "results",
            query,
            format!("{id}/{digest}"),
            format!("{label} · {title}"),
            format!("已登记{label}，请打开原会话查看交付内容。"),
            &rev,
            true,
        )?);
    }
    Ok(out)
}

fn stats(c: &Connection, project: &str) -> Result<Vec<AssistantSource>> {
    let (sessions,turns,reports):(u32,u32,u32)=c.query_row(
        "WITH visible AS (SELECT id FROM studio_sessions_v1 WHERE project=?1 AND archived=0 AND pending IS NULL)
         SELECT (SELECT count(*) FROM visible),
          (SELECT count(*) FROM studio_usage_v1 WHERE session IN visible AND json_extract(usage,'$.selection.protocol') NOT LIKE 'partial:%'),
          (SELECT count(*) FROM studio_sales_outputs_v1 WHERE project=?1 AND session IN visible AND confirmed=1)",[project],
          |r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(storage)?;
    Ok(vec![source(
        "database",
        "",
        "summary".into(),
        "项目统计".into(),
        format!("可用会话 {sessions} 个，完整问答 {turns} 轮，已确认销售报告 {reports} 份。"),
        project,
        false,
    )?])
}

async fn files(grant: &WorkspaceGrant, query: &str) -> Result<Vec<AssistantSource>> {
    let req = WorkspaceRequest::SearchText(SearchTextArgs {
        path: ".".into(),
        query: query.into(),
        glob: None,
        limit: Some(32),
        regular_expression: Some(false),
        case_sensitive: Some(false),
    });
    let found = grant
        .execute(grant.owner(), grant.environment(), grant.policy(), req)
        .await
        .map_err(|_| failure("STUDIO_FILE_SEARCH"))?;
    let WorkspaceResult::SearchText(found) = found.result() else {
        return Err(invalid());
    };
    let mut out = vec![];
    for hit in &found.matches {
        if out.len() >= MAX_HITS {
            break;
        }
        if !allowed_file(&hit.path) {
            continue;
        }
        let line: u32 = hit.line.parse().map_err(|_| invalid())?;
        let read = WorkspaceRequest::ReadFile(ReadFileArgs {
            path: hit.path.clone(),
            max_bytes: Some(1700),
            start_byte: None,
            start_line: Some(line),
            end_line: Some(line.checked_add(6).ok_or_else(invalid)?),
            expected_sha256: Some(hit.sha256.clone()),
        });
        let file = grant
            .execute(grant.owner(), grant.environment(), grant.policy(), read)
            .await
            .map_err(|_| failure("STUDIO_FILE_CHANGED"))?;
        let WorkspaceResult::ReadFile(content) = file.result() else {
            return Err(invalid());
        };
        if grant.is_revoked()
            || content.path != hit.path
            || content.sha256 != hit.sha256
            || content.content.trim().is_empty()
            || content.content.contains('\0')
        {
            return Err(changed());
        }
        out.push(source(
            "files",
            query,
            format!("{}:{line}", hit.path),
            format!("{} · 第 {line} 行", hit.path),
            content.content.clone(),
            &hit.sha256,
            false,
        )?);
    }
    Ok(out)
}

fn turn_source(c: &Connection, scope: &StudioToolScope, ordinal: &str) -> Result<AssistantSource> {
    let sid = scope.session_id.as_deref().ok_or_else(changed)?;
    let room = read(c, sid)?;
    if room.head.project_id != scope.project_id
        || Some(&room.head.revision) != scope.session_revision.as_ref()
        || room.head.archived
        || room.head.unconfirmed
    {
        return Err(changed());
    }
    let n = ordinal.parse::<usize>().map_err(|_| invalid())?;
    let turn = room
        .turns
        .get(n.checked_sub(1).ok_or_else(invalid)?)
        .ok_or_else(changed)?;
    let selection = &turn.usage.as_ref().ok_or_else(changed)?.selection;
    if selection.protocol.starts_with("partial:") {
        return Err(changed());
    }
    let private = device::check_selected(&turn.question, &room.turns, selection).is_err()
        || super::super::gateway::requires_local(&turn.answer);
    let answer = long_context::extract(&turn.answer, 1500, &[]);
    source(
        "turn",
        ordinal,
        format!("{sid}/{n}"),
        format!("当前会话 · 第 {n} 轮"),
        answer,
        &room.head.revision,
        private,
    )
}

pub(crate) async fn query(
    handle: String,
    scope: StudioToolScope,
    kind: String,
    term: String,
) -> Result<Vec<AssistantSource>> {
    if kind == "turn" {
        // Only the UI's explicit "quote this answer" path. It is absent
        // from the model's tool vocabulary.
        return local(handle, move |h, c| {
            let auth = tools::ToolAuthority::capture(h, c, Some(scope.clone()))?;
            let row = turn_source(c, &scope, &term)?;
            auth.check(h, c)?;
            Ok(vec![row])
        })
        .await;
    }
    if tool(&kind)?.1 != "read" {
        return Err(invalid());
    }
    let single = serde_json::json!({"steps":[{"tool":kind,"query":term}]}).to_string();
    let h = handle.clone();
    let (answer, grant) = crate::actor::call(handle.clone(), move |r, _| {
        let host = r.current(&h)?;
        let c = super::super::goals::db(&host.root)?;
        let grant = verify_scope(host, &c, &scope)?;
        let call = decode(&single, grant.is_some())?.remove(0);
        let hits = match call.tool.as_str() {
            "history" => history(&c, &scope.project_id, &call.query)?,
            "results" => results(&c, &scope.project_id, &call.query)?,
            "database" => stats(&c, &scope.project_id)?,
            "sales_review" => sales::accounting(&c, &scope)?
                .into_iter()
                .map(|(id, v, text)| {
                    source(
                        "sales_review",
                        "",
                        format!("sales/{id}"),
                        format!("销售报告 · 第 {v} 版 · {}", &id[..12]),
                        text,
                        &id,
                        true,
                    )
                })
                .collect::<Result<Vec<_>>>()?,
            "files" => {
                return Ok((
                    vec![],
                    Some((grant.ok_or_else(changed)?, call.query, scope)),
                ));
            }
            _ => return Err(invalid()),
        };
        if grant.as_ref().is_some_and(WorkspaceGrant::is_revoked) {
            return Err(changed());
        }
        Ok((hits, None))
    })
    .await?;
    if let Some((guard, needle, scope)) = grant {
        let hits = files(&guard, &needle).await?;
        tools::validate(handle, scope).await?;
        if guard.is_revoked() {
            return Err(changed());
        }
        return Ok(hits);
    }
    Ok(answer)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn project_queries_exclude_pending_archived_partial_and_private_material() {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        let c = super::super::super::goals::db(dir.path()).unwrap();
        c.execute(
            "INSERT INTO studio_projects_v1(id,revision,title) VALUES('other','v','other')",
            [],
        )
        .unwrap();
        for (label, project, protocol) in [
            ("visible", "personal", "chat_completions"),
            ("private", "personal", "chat_completions"),
            ("partial", "personal", "partial:chat_completions"),
            ("archived", "personal", "chat_completions"),
            ("pending", "personal", "chat_completions"),
            ("other", "other", "chat_completions"),
        ] {
            let sid = insert(&c, project, label).unwrap();
            let req = key();
            let ctx = StudioContext {
                ordinals: vec![],
                protocol: "chat_completions".into(),
                output_limit: 256,
            };
            let source = if label == "private" {
                "[仅本机] 原文"
            } else {
                "原文"
            };
            let (rev, _) = reserve(
                &c,
                &sid,
                &read(&c, &sid).unwrap().head.revision,
                &req,
                "local",
                source,
                &ctx,
            )
            .unwrap();
            finish(
                &c,
                &sid,
                &rev,
                &req,
                "local",
                "编号 ORANGE73",
                &StudioUsage {
                    selection: StudioContext {
                        protocol: protocol.into(),
                        ..ctx
                    },
                    input_tokens: None,
                    output_tokens: None,
                    elapsed_ms: 0,
                },
            )
            .unwrap();
            if label == "archived" {
                c.execute(
                    "UPDATE studio_sessions_v1 SET archived=1 WHERE id=?",
                    [&sid],
                )
                .unwrap();
            }
            if label == "pending" {
                c.execute(
                    "UPDATE studio_sessions_v1 SET pending='waiting' WHERE id=?",
                    [&sid],
                )
                .unwrap();
            }
        }
        let hits = history(&c, "personal", "orange73").unwrap();
        assert_eq!(hits.len(), 2);
        assert_eq!(hits.iter().filter(|h| h.local_only).count(), 1);
        assert!(history(&c, "personal", "' or 1=1 --").unwrap().is_empty());
        assert!(
            stats(&c, "personal").unwrap()[0]
                .body
                .contains("完整问答 2 轮")
        );
        assert!(results(&c, "personal", "").unwrap().is_empty());
        let original = hits.iter().find(|e| !e.local_only).unwrap();
        let sid = original.locator.split('/').next().unwrap();
        let room = read(&c, sid).unwrap();
        let mut scope = StudioToolScope {
            project_id: "personal".into(),
            project_revision: String::new(),
            session_id: Some(sid.into()),
            session_revision: Some(room.head.revision),
        };
        assert!(
            turn_source(&c, &scope, "1")
                .unwrap()
                .body
                .contains("ORANGE73")
        );
        scope.project_id = "other".into();
        assert!(turn_source(&c, &scope, "1").is_err());
        let owner = hits[0].locator.split('/').next().unwrap();
        c.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [owner])
            .unwrap();
        assert!(
            history(&c, "personal", "orange73")
                .unwrap()
                .iter()
                .all(|v| v.digest != hits[0].digest)
        );
    }
    #[test]
    fn proposals_are_strict_and_cannot_inject_arguments() {
        for invalid in [
            r#"{"steps":[{"tool":"mcp","url":"https://example.org"}]}"#,
            r#"{"steps":[{"tool":"code","cmd":"echo hello"}]}"#,
            r#"{"steps":[{"tool":"files","query":"x"}]}"#,
            r#"{"steps":[{"tool":"database","query":"select 1"}]}"#,
            r#"{"steps":[{"tool":"history","query":"A"},{"tool":"history","query":"a"}]}"#,
            r#"{"steps":[{"tool":"missing"}]}"#,
        ] {
            assert!(decode(invalid, false).is_err())
        }
        let plan = decode(
            r#"{"steps":[{"tool":"history","query":"销售"},{"tool":"database"},{"tool":"sales"}]}"#,
            false,
        )
        .unwrap();
        assert_eq!(plan.len(), 3);
        assert_eq!(plan[2].permission, "files");
    }
}
