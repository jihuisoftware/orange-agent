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
