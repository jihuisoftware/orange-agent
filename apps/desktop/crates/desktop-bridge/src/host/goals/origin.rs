//! Session-owned text goals. The editor revisions pin creation; a saved goal
//! then follows the session identity, not the mutable text of its next draft.
use super::*;
use crate::api::goals::GoalOrigin;
use crate::host::{Host, gateway, studio};
use orange_agent_runtime::workspace::WorkspaceGrant;

pub(super) fn install(c: &Connection) -> Result<()> {
    // Keep the source on the authoritative goal itself. A restored/forked
    // session has a fresh id and may never acquire a deleted session's goals.
    c.execute_batch(
        "CREATE UNIQUE INDEX IF NOT EXISTS goal_editor_revision_v1
           ON local_text_goals_v1(json_extract(body,'$.origin.session_id'),
                                  json_extract(body,'$.origin.session_revision'))
           WHERE json_extract(body,'$.origin.session_id') IS NOT NULL;
         CREATE TRIGGER IF NOT EXISTS studio_delete_session_goals_v1
           BEFORE DELETE ON studio_sessions_v1 BEGIN
             DELETE FROM local_text_goals_v1 WHERE json_extract(body,'$.origin.session_id')=OLD.id;
           END;",
    )
    .map_err(storage)
}

fn live(grant: &Option<WorkspaceGrant>) -> Result<()> {
    if grant.as_ref().is_some_and(WorkspaceGrant::is_revoked) {
        return Err(failure("STUDIO_LOCKED"));
    }
    Ok(())
}

fn in_project(c: &Connection, project: &str, session: &str) -> Result<()> {
    let visible:bool=c.query_row(
        "SELECT EXISTS(SELECT 1 FROM studio_sessions_v1 WHERE project=? AND id=? AND archived=0)",
        params![project,session],|row|row.get(0)).map_err(storage)?;
    visible.then_some(()).ok_or_else(conflict)
}

pub(in crate::host) fn authorize(
    host: &Host,
    c: &Connection,
    goal: &Goal,
) -> Result<Option<WorkspaceGrant>> {
    let Some(source) = &goal.origin else {
        return Ok(None);
    };
    let guard = studio::access(host, c, &source.project_id)?;
    in_project(c, &source.project_id, &source.session_id)?;
    live(&guard)?;
    Ok(guard)
}

pub(in crate::host) fn check(host: &Host, c: &Connection, id: &str) -> Result<()> {
    authorize(host, c, &read(c, id)?)?;
    Ok(())
}

pub(super) async fn scoped<T: Send + 'static>(
    handle: String,
    id: String,
    work: impl FnOnce(&mut Connection, &str) -> Result<T> + Send + 'static,
) -> Result<T> {
    local(handle, move |host, c| {
        let guard = authorize(host, c, &read(c, &id)?)?;
        let answer = work(c, &id)?;
        live(&guard)?;
        Ok(answer)
    })
    .await
}

fn check_project(c: &Connection, id: &str, rev: &str) -> Result<()> {
    let current: bool = c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM studio_projects_v1 WHERE id=? AND revision=?)",
            params![id, rev],
            |r| r.get(0),
        )
        .map_err(storage)?;
    current.then_some(()).ok_or_else(conflict)
}

fn create_in(
    c: &Connection,
    source: GoalOrigin,
    objective: String,
    criterion: String,
) -> Result<Goal> {
    check_project(c, &source.project_id, &source.project_revision)?;
    let draft:String=c.query_row(
        "SELECT draft FROM studio_sessions_v1 WHERE id=? AND project=? AND revision=? AND archived=0 AND pending IS NULL",
        params![source.session_id,source.project_id,source.session_revision],|r|r.get(0))
        .optional().map_err(storage)?.ok_or_else(conflict)?;
    if draft.trim().is_empty()
        || orange_agent_host::journal::active(c, &source.session_id)
            .map_err(storage)?
            .is_some()
    {
        return Err(conflict());
    }
    gateway::allow_outbound(&draft)?;
    gateway::allow_outbound(&objective)?;
    let exists:bool=c.query_row(
        "SELECT EXISTS(SELECT 1 FROM local_text_goals_v1 WHERE json_extract(body,'$.origin.session_id')=?
          AND json_extract(body,'$.origin.session_revision')=?)",
        params![source.session_id,source.session_revision],|r|r.get(0)).map_err(storage)?;
    if exists {
        return Err(failure("GOAL_ALREADY_LINKED"));
    }
    insert_with_origin(c, objective, criterion, Some(source))
}

pub(crate) async fn create(
    handle: String,
    source: GoalOrigin,
    objective: String,
    criterion: String,
) -> Result<Goal> {
    local(handle, move |host, c| {
        let tx = c
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        let guard = studio::access(host, &tx, &source.project_id)?;
        let goal = create_in(&tx, source, objective, criterion)?;
        live(&guard)?;
        tx.commit().map_err(storage)?;
        Ok(goal)
    })
    .await
}

pub(in crate::host) fn summary(g: Goal, time: i64) -> GoalSummary {
    GoalSummary {
        delivery_state: delivery::status(&g),
        id: g.id,
        revision: g.revision,
        origin: g.origin,
        title: g.objective.chars().take(48).collect(),
        total: g
            .execution
            .as_ref()
            .map_or(g.steps.len() as u32, |e| e.total),
        completed: g
            .execution
            .as_ref()
            .map_or(g.outputs.len() as u32, |e| e.completed),
        uncertain: g.pending.is_some()
            || g.execution.as_ref().is_some_and(|e| {
                matches!(
                    e.state.as_str(),
                    "unconfirmed" | "unknown" | "cancel_pending" | "delete_pending"
                )
            }),
        execution: g.execution,
        accepted: g.accepted,
        updated_unix: time.to_string(),
    }
}

pub(crate) async fn list(
    handle: String,
    project: String,
    revision: String,
    session: Option<String>,
) -> Result<Vec<GoalSummary>> {
    local(handle, move |host, c| {
        let tx = c.transaction().map_err(storage)?;
        let guard = studio::access(host, &tx, &project)?;
        check_project(&tx, &project, &revision)?;
        if let Some(s) = session.as_deref() {
            in_project(&tx, &project, s)?;
        }
        let mut rows = Vec::new();
        let mut q = tx
            .prepare(
                "SELECT g.id,g.updated FROM local_text_goals_v1 g
             JOIN studio_sessions_v1 s ON s.id=json_extract(g.body,'$.origin.session_id')
             WHERE s.project=?1 AND json_extract(g.body,'$.origin.project_id')=?1 AND s.archived=0
               AND (?2 IS NULL OR s.id=?2)
             ORDER BY g.updated DESC,g.rowid DESC",
            )
            .map_err(storage)?;
        let mut found = q.query(params![project, session]).map_err(storage)?;
        while let Some(row) = found.next().map_err(storage)? {
            let id: String = row.get(0).map_err(storage)?;
            rows.push(summary(read(&tx, &id)?, row.get(1).map_err(storage)?));
        }
        live(&guard)?;
        Ok(rows)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_draft_one_goal_delete_and_rollback_are_atomic() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let mut c = db(&root).unwrap();
        let independent = insert(&mut c, "other".into(), String::new()).unwrap();
        c.execute_batch("INSERT INTO studio_projects_v1(id,revision,title) VALUES('p','r','project');
            INSERT INTO studio_sessions_v1(id,project,revision,title,updated,draft)
            VALUES ('s','p','v','source',1,'write'),('private','p','v','private',1,'[仅本机] sample');").unwrap();
        let source = GoalOrigin {
            project_id: "p".into(),
            project_revision: "r".into(),
            session_id: "s".into(),
            session_revision: "v".into(),
        };
        let create = |db: &Connection, from| create_in(db, from, "write".into(), String::new());
        for other in [
            GoalOrigin {
                session_revision: "old".into(),
                ..source.clone()
            },
            GoalOrigin {
                project_revision: "old".into(),
                ..source.clone()
            },
            GoalOrigin {
                session_id: "private".into(),
                ..source.clone()
            },
            GoalOrigin {
                project_id: "personal".into(),
                project_revision: "initial".into(),
                ..source.clone()
            },
        ] {
            assert!(create(&c, other).is_err());
        }
        let tx = c.transaction().unwrap();
        let saved = create(&tx, source.clone()).unwrap();
        assert_eq!(saved.origin.as_ref(), Some(&source));
        assert_eq!(
            create(&tx, source.clone()).unwrap_err().code,
            "GOAL_ALREADY_LINKED"
        );
        tx.commit().unwrap();
        c.execute(
            "UPDATE studio_sessions_v1 SET revision='v2',draft='next' WHERE id='s'",
            [],
        )
        .unwrap();
        assert!(create(&c, source.clone()).is_err());
        let second = create(
            &c,
            GoalOrigin {
                session_revision: "v2".into(),
                ..source.clone()
            },
        )
        .unwrap();
        drop(c);
        let mut c = db(&root).unwrap();
        assert_eq!(read(&c, &saved.id).unwrap().origin.unwrap(), source);
        let tx = c.transaction().unwrap();
        tx.execute("DELETE FROM studio_sessions_v1 WHERE id='s'", [])
            .unwrap();
        assert!(read(&tx, &second.id).is_err());
        tx.rollback().unwrap();
        assert!(read(&c, &second.id).is_ok());
        c.execute("DELETE FROM studio_projects_v1 WHERE id='p'", [])
            .unwrap();
        assert!(read(&c, &saved.id).is_err() && read(&c, &second.id).is_err());
        assert!(read(&c, &independent.id).is_ok());
    }
}
