//! A saved studio input grants no model access. It follows the lifetime of
//! the original session, including archived and revoked workspace boundaries.
use super::*;
use crate::api::{goals::GoalOrigin, studio::StudioToolScope};
use orange_agent_runtime::workspace::WorkspaceGrant;

pub(super) const UNASSIGNED: &str = "unassigned";

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch(
        "CREATE UNIQUE INDEX IF NOT EXISTS studio_mission_input_v1
           ON missions_v1(json_extract(body,'$.origin.session_id'),json_extract(body,'$.origin.session_revision'))
           WHERE json_extract(body,'$.origin.session_id') IS NOT NULL;
         CREATE TRIGGER IF NOT EXISTS studio_delete_session_missions_v1
           BEFORE DELETE ON studio_sessions_v1 BEGIN
             DELETE FROM missions_v1 WHERE json_extract(body,'$.origin.session_id')=OLD.id;
           END;"
    ).map_err(storage)
}

pub(super) fn live(guard: &Option<WorkspaceGrant>) -> Result<()> {
    if guard.as_ref().is_some_and(WorkspaceGrant::is_revoked) {
        return Err(failure("STUDIO_LOCKED"));
    }
    Ok(())
}

fn membership(c: &Connection, project: &str, session: &str) -> Result<()> {
    let active:bool=c.query_row(
        "SELECT EXISTS(SELECT 1 FROM studio_sessions_v1 WHERE id=? AND project=? AND archived=0)",
        params![session,project],|r|r.get(0)).map_err(storage)?;
    active
        .then_some(())
        .ok_or_else(|| failure("STUDIO_CHANGED"))
}

pub(super) fn authorize(h: &Host, c: &Connection, m: &Mission) -> Result<Option<WorkspaceGrant>> {
    placement::check_peers(c, m)?;
    let Some(source) = &m.origin else {
        return Ok(None);
    };
    let guard = studio::access(h, c, &source.project_id)?;
    membership(c, &source.project_id, &source.session_id)?;
    live(&guard)?;
    Ok(guard)
}

pub(in crate::host) fn visible(h: &Host, c: &Connection, m: &Mission) -> Result<bool> {
    match authorize(h, c, m) {
        Ok(_) => Ok(true),
        Err(e)
            if matches!(
                e.code.as_str(),
                "STUDIO_CHANGED" | "STUDIO_LOCKED" | "MISSION_DEVICE_CHANGED"
            ) =>
        {
            Ok(false)
        }
        Err(e) => Err(e),
    }
}

pub(super) async fn scoped<T: Send + 'static>(
    handle: String,
    id: String,
    f: impl FnOnce(&Host, &mut Connection) -> Result<T> + Send + 'static,
) -> Result<T> {
    local(handle, move |h, c| {
        let original = read(c, &id)?;
        let guard = authorize(h, c, &original)?;
        let result = f(h, c)?;
        if original.origin.is_some() {
            authorize(h, c, &original)?;
        }
        live(&guard)?;
        Ok(result)
    })
    .await
}

fn save(c: &Connection, source: GoalOrigin, plan: MissionPlan) -> Result<Mission> {
    let body:String=c.query_row(
        "SELECT draft FROM studio_sessions_v1 WHERE id=? AND project=? AND revision=? AND archived=0 AND pending IS NULL",
        params![source.session_id,source.project_id,source.session_revision],|r|r.get(0)
    ).optional().map_err(storage)?.ok_or_else(conflict)?;
    if body.trim() != plan.objective
        || orange_agent_host::journal::active(c, &source.session_id)
            .map_err(storage)?
            .is_some()
    {
        return Err(conflict());
    }
    gateway::allow_outbound(&body)?;
    let duplicate:bool=c.query_row(
        "SELECT EXISTS(SELECT 1 FROM missions_v1 WHERE json_extract(body,'$.origin.session_id')=? AND json_extract(body,'$.origin.session_revision')=?)",
        params![source.session_id,source.session_revision],|r|r.get(0)
    ).map_err(storage)?;
    if duplicate {
        return Err(failure("MISSION_ALREADY_LINKED"));
    }
    let mut m = draft(plan, UNASSIGNED.into(), "尚未选择模型".into())?;
    m.origin = Some(source);
    m.approval = digest(&m)?;
    insert(c, &m)?;
    Ok(m)
}

pub(crate) async fn create(
    handle: String,
    source: GoalOrigin,
    plan: MissionPlan,
) -> Result<MissionSummary> {
    local(handle, move |h, c| {
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(storage)?;
        let guard = studio::tools::verify_scope(
            h,
            &tx,
            &StudioToolScope {
                project_id: source.project_id.clone(),
                project_revision: source.project_revision.clone(),
                session_id: Some(source.session_id.clone()),
                session_revision: Some(source.session_revision.clone()),
            },
        )?;
        let m = save(&tx, source, plan)?;
        live(&guard)?;
        tx.commit().map_err(storage)?;
        Ok(summary(m))
    })
    .await
}

pub(crate) async fn list(
    handle: String,
    project: String,
    revision: String,
    session: String,
) -> Result<Vec<MissionSummary>> {
    local(handle,move|h,c|{
        let tx=c.transaction().map_err(storage)?;
        let guard=studio::tools::verify_scope(h,&tx,&StudioToolScope{
            project_id:project.clone(),project_revision:revision,session_id:None,session_revision:None,
        })?;
        membership(&tx,&project,&session)?;
        let mut q=tx.prepare(
           "SELECT id FROM missions_v1 WHERE json_extract(body,'$.origin.project_id')=? AND json_extract(body,'$.origin.session_id')=?
            ORDER BY updated DESC,rowid DESC").map_err(storage)?;
        let mut found=vec![];
        for id in q.query_map(params![project,session],|r|r.get::<_,String>(0)).map_err(storage)?{
            let m=read(&tx,&id.map_err(storage)?)?;
            if visible(h,&tx,&m)?{found.push(summary(m));}
        }
        live(&guard)?;
        Ok(found)
    }).await
}

fn bind(m: &mut Mission, model_id: String, label: String) -> Result<()> {
    if m.state != "draft"
        || m.spent != 0
        || m.progress
            .iter()
            .any(|r| r.attempts != 0 || r.request.is_some())
    {
        return Err(conflict());
    }
    if model_id.starts_with(device::DEVICE) {
        if m.plan.engine.is_some() {
            return Err(failure("MISSION_ENGINE_CHANGED"));
        }
        gateway::allow_outbound(&m.plan.objective)?;
        for step in &m.plan.assignments {
            for value in [&step.instruction, &step.required_text, &step.forbidden_text] {
                gateway::allow_outbound(value)?;
            }
        }
        // This is an explicitly selected serial target, never an automatic fallback.
        m.plan.parallel = None;
        m.plan.automatic = false;
        m.plan.delay_seconds = 0;
    }
    m.placements = None;
    m.model_id = model_id;
    m.model_label = label;
    Ok(())
}

pub(crate) async fn assign(
    handle: String,
    id: String,
    revision: String,
    peer: Option<String>,
) -> Result<Mission> {
    scoped(handle, id.clone(), move |h, c| {
        let (target, label) = match peer {
            Some(key) => {
                let endpoint = device::paired(c, &key)?;
                (
                    format!("{}{key}", device::DEVICE),
                    format!("Qwen3.5 9B · {endpoint}"),
                )
            }
            None => model(h)?,
        };
        change(c, &id, &revision, move |m| bind(m, target, label))
    })
    .await
}

// Archiving must not implicitly restart previously automatic work on restore.
// Run inside the same write transaction as the session change.
pub(in crate::host) fn pause_session(c: &Connection, id: &str) -> Result<()> {
    let exists: bool = c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='missions_v1')",
            [],
            |r| r.get(0),
        )
        .map_err(storage)?;
    if !exists {
        return Ok(());
    }
    let mut q=c.prepare("SELECT id FROM missions_v1 WHERE json_extract(body,'$.origin.session_id')=? AND json_extract(body,'$.state')='active'").map_err(storage)?;
    let ids = q
        .query_map([id], |r| r.get::<_, String>(0))
        .map_err(storage)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(storage)?;
    drop(q);
    for key in ids {
        let m = read(c, &key)?;
        change_in(c, &key, &m.revision, |v| command(v, "pause", runs::now()?))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn one_binding_no_target_no_dispatch_archive_pauses_delete_removes() {
        let dir = tempfile::tempdir().unwrap();
        let mut c = db(&dir.path().canonicalize().unwrap()).unwrap();
        let text = "评估成本；核对风险；然后比较方案；最后给出选择";
        c.execute("INSERT INTO studio_sessions_v1(id,project,revision,title,updated,draft) VALUES('s','personal','v','test',0,?)",[text]).unwrap();
        let source = GoalOrigin {
            project_id: "personal".into(),
            project_revision: "initial".into(),
            session_id: "s".into(),
            session_revision: "v".into(),
        };
        let p = graph::suggest(text.into(), "结论".into(), false).unwrap();
        assert_eq!(p.parallel, Some(true));
        assert_eq!(p.assignments[3].inputs, ["plan", "part_a", "part_b"]);
        assert_eq!(p.assignments[4].inputs, ["plan", "part_c"]);
        let m = save(&c, source.clone(), p.clone()).unwrap();
        assert!(save(&c, source, p).is_err());
        assert!(authorize_plan(&mut m.clone(), &m.approval, 100).is_err());
        let mut tampered = m.clone();
        tampered.origin = None;
        assert!(validate(&tampered).is_err());
        let local = change(&mut c, &m.id, &m.revision, |m| {
            bind(m, format!("local-{}", "b".repeat(64)), "local".into())
        })
        .unwrap();
        assert_ne!(local.approval, m.approval);
        assert!(
            change(&mut c, &m.id, &local.revision, |v| authorize_plan(
                v,
                &m.approval,
                100
            ))
            .is_err()
        );
        let live = change(&mut c, &m.id, &local.revision, |v| {
            authorize_plan(v, &local.approval, 100)
        })
        .unwrap();
        let mut branch = live.clone();
        super::super::tests::step(&mut branch, "outline");
        populate(&mut branch);
        assert_eq!(branch.next_slots.as_deref().unwrap(), ["part_a", "part_b"]);
        let jobs = reserve_group(&mut branch, false, 125).unwrap();
        assert_eq!(jobs.len(), 2);
        assert_eq!(branch.spent, 266);
        let tx = c.transaction().unwrap();
        pause_session(&tx, "s").unwrap();
        tx.execute("UPDATE studio_sessions_v1 SET archived=1 WHERE id='s'", [])
            .unwrap();
        tx.commit().unwrap();
        assert!(membership(&c, "personal", "s").is_err());
        assert_eq!(read(&c, &m.id).unwrap().state, "paused");
        c.execute("DELETE FROM studio_sessions_v1 WHERE id='s'", [])
            .unwrap();
        assert!(read(&c, &m.id).is_err());
    }

    #[test]
    fn selecting_an_owned_node_is_explicit_serial_and_never_carries_codex() {
        let mut p = super::super::tests::plan();
        p.parallel = Some(true);
        let mut m = draft(p, UNASSIGNED.into(), "choose".into()).unwrap();
        let node = format!("{}{id}", device::DEVICE, id = key());
        bind(&mut m, node.clone(), "9B".into()).unwrap();
        assert_eq!(
            (m.plan.parallel, m.plan.automatic, m.plan.delay_seconds),
            (None, false, 0)
        );
        m.plan.engine = Some(Engine::Codex.text_profile());
        assert!(bind(&mut m, node, "9B".into()).is_err());
    }
    use super::super::authorize as authorize_plan;
}
