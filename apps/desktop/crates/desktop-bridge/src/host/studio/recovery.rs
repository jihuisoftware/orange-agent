//! A rebuildable foreground index. Every row points back to an authoritative
//! record. No new tables, model loading, checkpoint writes or automatic resume.
use super::*;
use crate::api::{goals::GoalSummary, host::RunSummary};
use crate::host::{LOCAL_OWNER, collaboration, goals};

fn exists(c: &Connection, table: &str) -> Result<bool> {
    c.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?)",
        [table],
        |r| r.get(0),
    )
    .map_err(storage)
}

pub(crate) async fn inspect(handle: String, id: String, rev: String) -> Result<StudioRecovery> {
    crate::actor::call(handle.clone(),move|registry,_|{
        let host=registry.current(&handle)?;
        let mut conn=personal_jobs::read_only(&host.root)?;
        let c=conn.transaction().map_err(storage)?;
        let guard=access(host,&c,&id)?;
        let workspace:Option<String>=c.query_row("SELECT workspace FROM studio_projects_v1 WHERE id=? AND revision=?",
            params![id,rev],|row|row.get(0)).optional().map_err(storage)?.ok_or_else(changed)?;
        let mut targets=Vec::new();
        if exists(&c,"studio_goal_memory_v1")?{
            let mut stmt=c.prepare("SELECT g.id,g.updated FROM studio_goal_memory_v1 l JOIN local_text_goals_v1 g ON g.id=l.goal WHERE l.project=? ORDER BY g.updated DESC,g.id LIMIT 32").map_err(storage)?;
            let mut rows=stmt.query([&id]).map_err(storage)?;
            while let Some(row)=rows.next().map_err(storage)? {
                let goal=goals::read(&c,row.get_ref(0).map_err(storage)?.as_str().map_err(storage)?)?;
                if goal.accepted{continue;}
                targets.push(GoalSummary{id:goal.id,revision:goal.revision,title:goal.objective.chars().take(48).collect(),
                    completed:goal.outputs.len() as u32,total:goal.steps.len() as u32,uncertain:goal.pending.is_some(),
                    accepted:false,updated_unix:row.get::<_,i64>(1).map_err(storage)?.to_string()});
            }
        }
        // Personal text missions are profile-wide and labelled separately
        // from project-local tasks. Project review roles use another store.
        let mut missions=Vec::new();
        if exists(&c,"missions_v1")?{
            let mut stmt=c.prepare("SELECT id FROM missions_v1 ORDER BY updated DESC,rowid DESC").map_err(storage)?;
            let mut rows=stmt.query([]).map_err(storage)?;
            while let Some(row)=rows.next().map_err(storage)? {
                let m=collaboration::read(&c,row.get_ref(0).map_err(storage)?.as_str().map_err(storage)?)?;
                if !matches!(m.state.as_str(),"accepted"|"expired"|"cancelled"){
                    missions.push(collaboration::summary(m));
                }
            }
        }
        let mut result=StudioRecovery{goals:targets,missions,runs:vec![],batch:None};
        if let Some(ws)=workspace{
            let grant=guard.as_ref().ok_or_else(changed)?;
            #[cfg(target_os="macos")]
            if exists(&c,"codex_repairs_v1")?{
                result.batch=crate::host::project_desk::repair::batch::progress(&c,&id,&ws)?;
            }
            let page=host.journal.list_agent_runs(LOCAL_OWNER,Some(&ws),None,32).map_err(super::super::workspace_error)?;
            result.runs=page.runs.into_iter().filter(|r|r.active || r.phase=="recovery_required")
                .map(|r|RunSummary{run_id:r.run_id,workspace_id:r.workspace_id,phase:r.phase,steps:r.steps,invocations:r.invocations,active:r.active}).collect();
            if grant.is_revoked(){return Err(failure("STUDIO_LOCKED"));}
        }
        Ok(result)
    }).await
}
