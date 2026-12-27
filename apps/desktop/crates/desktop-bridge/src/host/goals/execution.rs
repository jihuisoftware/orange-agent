//! Bind a reviewed device plan to one source goal. Only the reservation lives
//! in the goal body. The owned-run receipt owns progress and response expiry.
use super::*;
use crate::api::{goals::GoalExecution, owned_node::OwnedDevice};
use crate::host::owned_node;

pub(super) fn valid(goal: &Goal) -> bool {
    goal.execution.as_ref().is_none_or(|e| {
        Uuid::parse_str(&e.run_id).is_ok()
            && Uuid::parse_str(&e.peer).is_ok()
            && orange_protocol::valid_digest(&e.fingerprint)
            && orange_protocol::valid_digest(&e.model_sha256)
            && (1..=4).contains(&e.total)
            && (64..=1024).contains(&e.token_limit)
            && goal.pending.is_none()
            && !goal.accepted
            && !goal.proposal.trim().is_empty()
            && goal.steps.is_empty()
            && goal.outputs.is_empty()
    })
}

pub(super) fn hydrate(c: &Connection, mut goal: Goal) -> Result<Goal> {
    let Some(link) = &mut goal.execution else {
        return Ok(goal);
    };
    let (state,done,paired,expires,validation):(String,u32,bool,Option<i64>,Option<String>)=c.query_row(
        "SELECT r.state,r.completed,EXISTS(SELECT 1 FROM owned_peers p WHERE p.peer=r.peer AND p.state='ready'),r.expires,r.validation
          FROM owned_runs r WHERE r.id=? AND r.peer=? AND r.source_goal=? AND r.fingerprint=? AND r.run_model=? AND r.total=?",
        params![link.run_id,link.peer,goal.id,link.fingerprint,link.model_sha256,link.total],
        |r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).optional().map_err(storage)?.ok_or_else(conflict)?;
    if done > link.total {
        return Err(conflict());
    }
    let now = runs::now()?;
    link.completed = done;
    link.state = if !paired {
        "unavailable".into()
    } else if state == "completed" && expires.is_none_or(|e| e <= now) {
        "expired".into()
    } else {
        state
    };
    link.validation = if link.state == "completed" {
        validation
    } else {
        None
    };
    Ok(goal)
}

pub(in crate::host) fn bind(
    tx: &rusqlite::Transaction<'_>,
    id: &str,
    revision: &str,
    link: GoalExecution,
) -> Result<()> {
    let saved = change_in(tx, id, revision, |g| {
        if g.execution.is_some() {
            return Err(conflict());
        }
        g.execution = Some(link);
        Ok(())
    })?;
    // No commit unless both sides of the relation and all fixed pins agree.
    let snapshot = hydrate(tx, saved)?;
    if !snapshot
        .execution
        .is_some_and(|s| s.state == "unconfirmed" && s.completed == 0)
    {
        return Err(conflict());
    }
    Ok(())
}

pub(in crate::host) fn authorize_run(
    host: &Host,
    c: &Connection,
    run: &str,
) -> Result<Option<Goal>> {
    let owner: Option<String> = c
        .query_row(
            "SELECT source_goal FROM owned_runs WHERE id=?",
            [run],
            |row| row.get(0),
        )
        .map_err(storage)?;
    if let Some(id) = owner {
        let goal = read(c, &id)?;
        origin::authorize(host, c, &goal)?;
        if goal.execution.as_ref().is_none_or(|e| e.run_id != run) {
            return Err(conflict());
        }
        return Ok(Some(goal));
    }
    Ok(None)
}

pub(crate) async fn device(handle: String, id: String, revision: String) -> Result<OwnedDevice> {
    origin::scoped(handle, id, move |c, id| {
        let g = read(c, id)?;
        if g.revision != revision {
            return Err(conflict());
        }
        let link = g.execution.ok_or_else(conflict)?;
        c.query_row(
            "SELECT peer,device,endpoint,state,backend,model_sha256
            FROM owned_peers WHERE peer=? AND state='ready'",
            [link.peer],
            owned_node::public,
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(conflict)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::HostRegistry;

    #[test]
    fn one_source_one_reserved_execution_orphaned_results_are_not_readable() {
        let dir = tempfile::tempdir().unwrap();
        let mut registry = HostRegistry::default();
        let handle = registry
            .initialize(&dir.path().join("profile"))
            .unwrap()
            .handle;
        let host = registry.current(&handle).unwrap();
        let mut c = db(&host.root).unwrap();
        drop(owned_node::db(host).unwrap());
        let peer = key();
        let sha = owned_node::QWEN35_9B;
        c.execute(
            "INSERT INTO owned_peers(peer,device,endpoint,cert,secret,state,backend,model_sha256)
            VALUES(?,?,'fixture','','','ready','nvidia-llama.cpp',?)",
            params![peer, "d".repeat(64), sha],
        )
        .unwrap();
        let g = insert(&mut c, "draft".into(), String::new()).unwrap();
        let g = change(&mut c, &g.id, &g.revision, |g| {
            g.proposal = "first\nreview".into();
            Ok(())
        })
        .unwrap();
        let r = GoalExecution {
            validation: None,
            run_id: key(),
            peer: peer.clone(),
            fingerprint: "a".repeat(64),
            model_sha256: sha.into(),
            token_limit: 256,
            total: 2,
            state: String::new(),
            completed: 0,
        };
        let reserve = |c: &mut Connection, run: GoalExecution| -> Result<()> {
            let tx = c.transaction().map_err(storage)?;
            tx.execute("INSERT INTO owned_runs(id,peer,fingerprint,state,completed,total,deadline,run_model,source_goal)
                VALUES(?,?,?,'unconfirmed',0,2,1,?,?)",params![run.run_id,peer,r.fingerprint,sha,g.id]).map_err(storage)?;
            bind(&tx, &g.id, &g.revision, run)?;
            tx.commit().map_err(storage)
        };
        assert!(
            reserve(
                &mut c,
                GoalExecution {
                    fingerprint: "b".repeat(64),
                    ..r.clone()
                }
            )
            .is_err()
        );
        assert_eq!(read(&c, &g.id).unwrap().revision, g.revision);
        reserve(&mut c, r.clone()).unwrap();
        assert!(
            reserve(
                &mut c,
                GoalExecution {
                    run_id: key(),
                    ..r.clone()
                }
            )
            .is_err()
        );
        assert_eq!(
            c.query_row("SELECT COUNT(*) FROM owned_runs", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
        drop(c);
        let c = db(&host.root).unwrap();
        let saved = read(&c, &g.id).unwrap();
        assert_ne!(saved.revision, g.revision);
        assert!(device_draft(&c, &g.id, &saved.revision, 4).is_err());
        assert!(origin::summary(saved.clone(), 0).uncertain);
        assert_eq!(saved.execution.as_ref().unwrap().run_id, r.run_id);
        c.execute("UPDATE owned_runs SET state='running', completed=1", [])
            .unwrap();
        let summary = origin::summary(read(&c, &g.id).unwrap(), 0);
        assert_eq!(
            (summary.total, summary.completed, summary.uncertain),
            (2, 1, false)
        );
        authorize_run(host, &c, &r.run_id).unwrap();
        c.execute("UPDATE owned_runs SET state='unknown'", [])
            .unwrap();
        assert!(origin::summary(read(&c, &g.id).unwrap(), 0).uncertain);
        remove(&c, &g.id, &saved.revision).unwrap();
        assert!(authorize_run(host, &c, &r.run_id).is_err());
    }
}
