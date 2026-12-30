//! A rebuildable foreground index. Every row points back to an authoritative
//! record. No new tables, model loading, checkpoint writes or automatic resume.
use super::*;
use crate::api::host::RunSummary;
use crate::host::{LOCAL_OWNER, collaboration, goals};

fn exists(c: &Connection, table: &str) -> Result<bool> {
    c.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?)",
        [table],
        |r| r.get(0),
    )
    .map_err(storage)
}

// Read metadata without calling the mutable queue recovery or retrieving a
// prompt. Active jobs have one unique row per session, including unknowns.
fn sessions(host: &Host, c: &Connection, project: &str) -> Result<Vec<SessionRecovery>> {
    let sql=format!("WITH visible AS ({HEAD} WHERE project=?1 AND archived=0)
        SELECT v.*,j.id,j.lane,d.task,
          CASE
            WHEN j.phase IN ('running','stopping') AND j.owner=?2 THEN j.phase
            WHEN d.task IS NOT NULL THEN 'device_pending'
            WHEN j.request IS NOT NULL OR s.pending IS NOT NULL OR j.phase='unknown' THEN 'unknown'
            WHEN j.phase IN ('queued','paused') AND (j.owner<>?2 OR j.expires<=?3) THEN 'review'
            WHEN j.phase IN ('queued','paused') THEN j.phase
            ELSE 'draft'
          END AS state
        FROM visible v JOIN studio_sessions_v1 s ON s.id=v.id
        LEFT JOIN studio_jobs_v1 j ON j.session=s.id AND j.phase IN ('queued','paused','running','stopping','unknown')
        LEFT JOIN studio_device_pending_v1 d ON d.session=s.id AND d.task=s.pending
        WHERE j.id IS NOT NULL OR s.pending IS NOT NULL OR trim(s.draft)<>''
        ORDER BY s.pending IS NOT NULL DESC,j.id IS NOT NULL DESC,s.pinned DESC,s.updated DESC,s.rowid DESC");
    let mut q = c.prepare(&sql).map_err(storage)?;
    let rows = q
        .query_map(params![project, queue::owner(host), runs::now()?], |r| {
            Ok(SessionRecovery {
                head: head(r)?,
                job_id: r.get(10)?,
                device: r
                    .get::<_, Option<String>>(11)?
                    .is_some_and(|lane| lane != "local")
                    || r.get::<_, Option<String>>(12)?.is_some(),
                state: r.get(13)?,
            })
        })
        .map_err(storage)?;
    rows.collect::<rusqlite::Result<Vec<_>>>().map_err(storage)
}

/// Keep each parent once. The child receipt remains addressable in the
/// original journal, including while a lost reply is being investigated.
pub(super) fn tools(c: &Connection, project: &str) -> Result<Vec<ToolRecovery>> {
    let mut visible = std::collections::HashMap::new();
    let mut q = c
        .prepare(&format!(
            "{HEAD} WHERE project=? AND archived=0 AND pending IS NULL"
        ))
        .map_err(storage)?;
    for row in q.query_map([project], head).map_err(storage)? {
        let item = row.map_err(storage)?;
        visible.insert(item.id.clone(), item);
    }
    let mut queries = Vec::new();
    if exists(c, "studio_service_links_v1")? {
        // Only a local observation. The profile, socket and remote job id never
        // enter this index. There is no timestamp on the link, so order it last.
        queries.push(
            "SELECT 'service' kind,l.tag id,l.session,l.phase state,NULL record,0 created
            FROM studio_service_links_v1 l JOIN studio_sessions_v1 s ON s.id=l.session
            WHERE s.project=?1 AND l.phase NOT IN ('done','cancelled','failed','mission:accepted','mission:cancelled','mission:expired','mission:deleted')",
        );
    }
    if exists(c, "studio_extension_flows_v1")? {
        queries.push("SELECT 'flow' kind,id,session,state,record,created FROM studio_extension_flows_v1 WHERE project=?1 AND state IN ('unknown','ready','tool_error')");
    }
    // The journal may predate scoped tools, or the user may never have
    // opened that panel. Inspection must never install or migrate tables.
    if c.query_row("SELECT count(*)=2 FROM pragma_table_info('extension_calls_v1') WHERE name IN ('project','session')",[],|r|r.get::<_,bool>(0)).map_err(storage)?{
        queries.push("SELECT 'mcp' kind,id,session,state,NULL,issued AS created FROM extension_calls_v1 WHERE project=?1 AND state='unknown'");
    }
    if exists(c, "studio_work_v1")? {
        queries.push(
            "SELECT 'research_read' kind,ticket AS id,session,'unknown' state,NULL,0 created
             FROM studio_work_v1 WHERE project=?1 AND tool='research.page.v1' AND state='pending'",
        );
    }
    if exists(c, "studio_sales_outputs_v1")? {
        queries.push("SELECT 'sales' kind,report AS id,session,'unknown' state,NULL,created FROM studio_sales_outputs_v1 WHERE project=?1 AND confirmed=0");
    }
    if exists(c, "studio_deliveries_v1")? {
        queries.push(
            "SELECT kind,id,session,state,NULL,created FROM studio_deliveries_v1
          WHERE project=?1 AND kind='markdown' AND state='unknown'",
        );
    }
    if queries.is_empty() {
        return Ok(vec![]);
    }
    let mut result = vec![];
    let mut grouped = std::collections::HashSet::new();
    let mut q = c
        .prepare(&format!(
            "SELECT * FROM ({}) ORDER BY state IN ('unknown','unconfirmed') DESC,created DESC,id",
            queries.join(" UNION ALL ")
        ))
        .map_err(storage)?;
    let mut rows = q.query([project]).map_err(storage)?;
    while let Some(row) = rows.next().map_err(storage)? {
        let kind: String = row.get(0).map_err(storage)?;
        let id: String = row.get(1).map_err(storage)?;
        let session: Option<String> = row.get(2).map_err(storage)?;
        let head = match session.as_ref() {
            None => None,
            Some(s) => match visible.get(s) {
                Some(h) => Some(h.clone()),
                None => continue,
            },
        };
        let state: String = row.get(3).map_err(storage)?;
        let mut item = ToolRecovery {
            kind,
            id,
            head,
            state,
            completed: 0,
            total: 1,
            pending_call: None,
        };
        if item.kind == "research_read" {
            // Never expose a live observation ticket in the recovery index.
            item.id = work::digest(format!("research-recovery-v1:{}", item.id));
        }
        if item.kind == "flow" {
            let run = crate::host::extensions::flows::decode(
                item.id.clone(),
                item.state.clone(),
                row.get(4).map_err(storage)?,
            )?;
            item.completed = run.completed;
            item.total = run.steps.len() as u32 + u32::from(run.skill_digest.is_some());
            if item.state == "tool_error" && run.calls.len() >= run.steps.len() {
                continue;
            }
            if item.state == "unknown" {
                let call = run.calls.last().ok_or_else(changed)?.clone();
                grouped.insert((session, call.clone()));
                item.pending_call = Some(call);
            } else if item.completed as usize == run.steps.len() {
                item.state = "skill".into();
            }
        }
        result.push(item);
    }
    result.retain(|t| {
        t.kind != "mcp" || !grouped.contains(&(t.head.as_ref().map(|h| h.id.clone()), t.id.clone()))
    });
    Ok(result)
}

pub(crate) async fn inspect(handle: String, id: String, rev: String) -> Result<StudioRecovery> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let mut conn = personal_jobs::read_only(&host.root)?;
        let c = conn.transaction().map_err(storage)?;
        let guard = access(host, &c, &id)?;
        let workspace: Option<String> = c
            .query_row(
                "SELECT workspace FROM studio_projects_v1 WHERE id=? AND revision=?",
                params![id, rev],
                |row| row.get(0),
            )
            .optional()
            .map_err(storage)?
            .ok_or_else(changed)?;
        let mut targets = Vec::new();
        if exists(&c, "local_text_goals_v1")? {
            // An explicit memory binding and an editor origin can refer to
            // the same goal. Never infer a memory grant from a session link.
            let memory = if exists(&c, "studio_goal_memory_v1")? {
                "EXISTS(SELECT 1 FROM studio_goal_memory_v1 m WHERE m.goal=g.id AND m.project=?1)"
            } else {
                "0"
            };
            let sql = format!(
                "SELECT g.id,g.updated FROM local_text_goals_v1 g WHERE
                json_extract(g.body,'$.origin.project_id')=?1 OR
                (json_extract(g.body,'$.origin') IS NULL AND {memory})
                ORDER BY g.updated DESC,g.id LIMIT 32"
            );
            let mut stmt = c.prepare(&sql).map_err(storage)?;
            let mut rows = stmt.query([&id]).map_err(storage)?;
            while let Some(row) = rows.next().map_err(storage)? {
                let goal = goals::read(
                    &c,
                    row.get_ref(0).map_err(storage)?.as_str().map_err(storage)?,
                )?;
                if goal.accepted || goals::origin::authorize(host, &c, &goal).is_err() {
                    continue;
                }
                targets.push(goals::origin::summary(goal, row.get(1).map_err(storage)?));
            }
        }
        // Standalone personal missions are profile-wide. A chat-bound
        // mission may appear only inside its still-authorized project.
        let mut missions = Vec::new();
        if exists(&c, "missions_v1")? {
            let mut stmt = c
                .prepare("SELECT id FROM missions_v1 ORDER BY updated DESC,rowid DESC")
                .map_err(storage)?;
            let mut rows = stmt.query([]).map_err(storage)?;
            while let Some(row) = rows.next().map_err(storage)? {
                let m = collaboration::read(
                    &c,
                    row.get_ref(0).map_err(storage)?.as_str().map_err(storage)?,
                )?;
                if m.origin.as_ref().is_some_and(|o| o.project_id != id)
                    || !collaboration::origin::visible(host, &c, &m)?
                {
                    continue;
                }
                if !matches!(m.state.as_str(), "accepted" | "expired" | "cancelled") {
                    missions.push(collaboration::summary(m));
                }
            }
        }
        let mut result = StudioRecovery {
            sessions: sessions(host, &c, &id)?,
            tools: tools(&c, &id)?,
            goals: targets,
            missions,
            runs: vec![],
            batch: None,
        };
        if let Some(ws) = workspace {
            let grant = guard.as_ref().ok_or_else(changed)?;
            #[cfg(target_os = "macos")]
            if exists(&c, "codex_repairs_v1")? {
                result.batch = crate::host::project_desk::repair::batch::progress(&c, &id, &ws)?;
            }
            let page = host
                .journal
                .list_agent_runs(LOCAL_OWNER, Some(&ws), None, 32)
                .map_err(super::super::workspace_error)?;
            result.runs = page
                .runs
                .into_iter()
                .filter(|r| r.active || r.phase == "recovery_required")
                .map(|r| RunSummary {
                    run_id: r.run_id,
                    workspace_id: r.workspace_id,
                    phase: r.phase,
                    steps: r.steps,
                    invocations: r.invocations,
                    active: r.active,
                })
                .collect();
            if grant.is_revoked() {
                return Err(failure("STUDIO_LOCKED"));
            }
        }
        Ok(result)
    })
    .await
}
