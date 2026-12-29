//! One explicit, previewed, device request per assignment. A mission is
//! permanently bound to its original credential; its plan grants no I/O.
use super::*;
use crate::api::owned_node::{OwnedReview, OwnedTask};
use crate::host::owned_node::{self, QWEN35_9B};

pub(super) const DEVICE: &str = "owned-9b:";
const GPU: &str = "nvidia-llama.cpp";

pub(super) fn peer(m: &Mission) -> Option<&str> {
    m.model_id.strip_prefix(DEVICE)
}

pub(super) fn valid_target(m: &Mission) -> bool {
    if let Some(routes) = &m.placements {
        return placement::valid(m, routes);
    }
    if m.model_id == origin::UNASSIGNED {
        return m.state == "draft";
    }
    match peer(m) {
        None => m
            .model_id
            .strip_prefix("local-")
            .is_some_and(orange_protocol::valid_digest),
        Some(key) => {
            Uuid::parse_str(key).is_ok_and(|u| u.get_version_num() == 4 && u.to_string() == key)
                && !m.plan.automatic
                && m.plan.parallel != Some(true)
                && m.plan.engine.is_none()
        }
    }
}

pub(super) fn paired(c: &Connection, key: &str) -> Result<String> {
    c.query_row("SELECT endpoint FROM owned_peers WHERE peer=? AND state='ready' AND backend=? AND model_sha256=?",
        params![key, GPU, QWEN35_9B], |row| row.get(0)).optional().map_err(storage)?
        .ok_or_else(|| failure("MISSION_DEVICE_CHANGED"))
}

pub(super) fn check_target(h: &Host, c: &Connection, m: &Mission) -> Result<()> {
    if m.placements.is_some() {
        return placement::check_target(h, c, m);
    }
    if m.model_id == origin::UNASSIGNED {
        return Err(failure("MISSION_TARGET_REQUIRED"));
    }
    if let Some(key) = peer(m) {
        paired(c, key)?;
    } else if model(h)?.0 != m.model_id {
        return Err(failure("CHAT_MODEL_CHANGED"));
    }
    Ok(())
}

pub(crate) async fn create(handle: String, plan: MissionPlan, key: String) -> Result<Mission> {
    local(handle, move |_, c| {
        let endpoint = paired(c, &key)?;
        let m = draft(
            plan,
            format!("{DEVICE}{key}"),
            format!("Qwen3.5 9B · {endpoint}"),
        )?;
        if gateway::requires_local(&m.plan.objective) {
            return Err(failure("MISSION_PRIVATE"));
        }
        insert(c, &m)?;
        Ok(m)
    })
    .await
}

pub(crate) struct Link {
    id: String,
    revision: String,
}

// Called first on an in-memory copy and then on the exact reviewed revision
// in the same SQLite transaction as owned_tasks. No partial reservation.
pub(super) fn simulate(m: &mut Mission, now: i64) -> Result<(Work, String)> {
    let index = *next_group(m).first().ok_or_else(conflict)?;
    placement::assigned(m, index)
        .strip_prefix(DEVICE)
        .ok_or_else(conflict)?;
    let work = reserve(m, false, now)?.ok_or_else(|| failure("MISSION_DEVICE_LIMIT"))?;
    let message = format!("{}\n{}", work.system, work.prompt);
    if gateway::requires_local(&message)
        || input_indices(m, work.index)?.into_iter().any(|i| {
            m.progress[i]
                .output
                .as_deref()
                .is_some_and(|s| gateway::requires_local(s))
        })
    {
        return Err(failure("MISSION_PRIVATE"));
    }
    if message.len() > 3000 {
        return Err(failure("MISSION_DEVICE_LIMIT"));
    }
    Ok((work, message))
}

pub(super) fn prepare_slot(c: &Connection, m: &mut Mission) -> Result<String> {
    let index = if m.state == "uncertain" {
        let i = placement::overlap(c, m)?.ok_or_else(conflict)?;
        // A transient state only while reserving the other device. The
        // original receipt and reservation remain untouched in the journal.
        m.state = "active".into();
        i
    } else {
        *next_group(m).first().ok_or_else(conflict)?
    };
    placement::assigned(m, index)
        .strip_prefix(DEVICE)
        .map(str::to_owned)
        .ok_or_else(conflict)
}

pub(crate) async fn preview(handle: String, id: String, revision: String) -> Result<OwnedReview> {
    let (key, message, limit, link) = origin::scoped(handle.clone(), id.clone(), move |_, c| {
        let mut m = read_at(c, &id, Some(&revision))?;
        let key = prepare_slot(c, &mut m)?;
        paired(c, &key)?;
        let (work, message) = simulate(&mut m, runs::now()?)?;
        Ok((key, message, work.limit, Link { id, revision }))
    })
    .await?;
    owned_node::review_mission(handle, key, message, limit, link).await
}

impl Link {
    pub(in crate::host) fn reserve_checked(
        self,
        h: &Host,
        tx: &rusqlite::Transaction<'_>,
        review: &OwnedReview,
    ) -> Result<()> {
        let guard = origin::authorize(h, tx, &read_at(tx, &self.id, Some(&self.revision))?)?;
        self.reserve(tx, review)?;
        origin::live(&guard)
    }
    fn reserve(self, tx: &rusqlite::Transaction<'_>, review: &OwnedReview) -> Result<()> {
        crate::host::resources::before_dispatch(tx)?;
        change_in(tx, &self.id, &self.revision, |m| {
            if prepare_slot(tx, m)? != review.peer
                || paired(tx, &review.peer)? != review.endpoint
                || review.backend != GPU
                || review.model_sha256 != QWEN35_9B
            {
                return Err(conflict());
            }
            let (work, message) = simulate(m, runs::now()?)?;
            if review.output_limit != Some(work.limit) || review.question.as_ref() != Some(&message)
            {
                return Err(conflict());
            }
            m.progress[work.index].request = Some(review.review_id.clone());
            Ok(())
        })?;
        Ok(())
    }
}

fn pending(m: &Mission) -> Result<(usize, String, String)> {
    if m.state != "uncertain" {
        return Err(conflict());
    }
    let i = m
        .progress
        .iter()
        .position(|p| p.state == "uncertain")
        .ok_or_else(conflict)?;
    let key = placement::assigned(m, i)
        .strip_prefix(DEVICE)
        .ok_or_else(conflict)?;
    Ok((
        i,
        key.to_owned(),
        m.progress[i].request.clone().ok_or_else(conflict)?,
    ))
}

fn reconcile(
    c: &mut Connection,
    id: &str,
    revision: &str,
    row: OwnedTask,
    now: i64,
) -> Result<Mission> {
    let tx = c
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(storage)?;
    let m = read_at(&tx, id, Some(revision))?;
    let (i, key, request) = pending(&m)?;
    paired(&tx, &key)?;
    if request!=row.id || key!=row.peer || !tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM owned_tasks WHERE id=? AND peer=? AND approval=? AND phase=?)",
        params![request,key,row.approval,row.phase], |r|r.get::<_,bool>(0)).map_err(storage)? {
        return Err(conflict());
    }
    match row.phase.as_str() {
        "running" | "waiting_gpu" => return Ok(m),
        "completed"
            if row.result.is_some()
                && row
                    .expires_unix
                    .as_deref()
                    .and_then(|s| s.parse::<i64>().ok())
                    .is_some_and(|t| t > now) =>
        {
            ()
        }
        "failed" | "cancelled" | "expired" if row.result.is_none() => (),
        _ => return Err(failure("MISSION_DEVICE_UNKNOWN")),
    }
    let next = change_in(&tx, id, revision, |m| {
        if let Some(answer) = row.result {
            let work = Work {
                index: i,
                request,
                limit: m.plan.assignments[i].limit,
                system: String::new(),
                prompt: String::new(),
            };
            finish(m, &work, &answer, None, now)?;
        } else {
            m.progress[i].state = "failed".into();
            m.progress[i].issue = Some("device".into());
            m.progress[i].estimated = true;
            m.state = if expired(m, now)? {
                "expired"
            } else {
                "active"
            }
            .into();
            refresh(m);
        }
        Ok(())
    })?;
    tx.commit().map_err(storage)?;
    Ok(next)
}

pub(crate) async fn sync(handle: String, id: String, revision: String) -> Result<Mission> {
    let m = selected(handle.clone(), id.clone(), revision.clone()).await?;
    let (_, key, request) = pending(&m)?;
    let row = owned_node::task(handle.clone(), key, request, owned_node::Action::Read).await?;
    origin::scoped(handle, id.clone(), move |_, c| {
        reconcile(c, &id, &revision, row, runs::now()?)
    })
    .await
}

#[cfg(test)]
mod checks {
    use super::super::tests::plan;
    use super::*;

    fn manual() -> MissionPlan {
        MissionPlan {
            automatic: false,
            delay_seconds: 0,
            ..plan()
        }
    }
    fn active(key: &str) -> Mission {
        let mut m = draft(manual(), format!("{DEVICE}{key}"), "device".into()).expect("manual");
        let proof = m.approval.clone();
        authorize(&mut m, &proof, runs::now().expect("clock")).expect("activate");
        m
    }
    #[test]
    fn a_device_cannot_inherit_automatic_execution_or_local_grants() {
        let id = key();
        for mode in [
            plan(),
            MissionPlan {
                parallel: Some(true),
                ..manual()
            },
            MissionPlan {
                engine: Some("codex".into()),
                ..manual()
            },
        ] {
            assert!(draft(mode, format!("{DEVICE}{id}"), "GPU".into()).is_err());
        }
        let now = runs::now().expect("clock");
        let mut local = super::super::tests::active(manual());
        assert!(simulate(&mut local, 120).is_err());
        for input in [
            "[仅本机] report",
            "[LOCAL-ONLY] note",
            "API_KEY = example",
            "密码：示例",
            "Authorization: Bearer example",
        ] {
            let mut m = active(&id);
            m.plan.assignments[0].instruction = input.into();
            assert!(matches!(simulate(&mut m,now),Err(e) if e.code=="MISSION_PRIVATE"));
        }
        let mut m = active(&id);
        let (work, _) = simulate(&mut m, now).expect("work");
        finish(&mut m, &work, "ok\n[仅本机] text", None, now).expect("complete");
        assert!(matches!(simulate(&mut m,now),Err(e) if e.code=="MISSION_PRIVATE"));
    }

    #[test]
    fn claim_and_receipt_survive_restart_but_not_revocation_or_replay() {
        let dir = tempfile::tempdir().expect("test");
        let root = dir.path().canonicalize().expect("root");
        let mut c = db(&root).expect("open");
        let user = key();
        let m = active(&user);
        insert(&c, &m).expect("insert");
        let now = runs::now().expect("clock");
        c.execute_batch("CREATE TABLE owned_peers(peer TEXT,endpoint TEXT,backend TEXT,model_sha256 TEXT,state TEXT);
          CREATE TABLE owned_tasks(id TEXT PRIMARY KEY,peer TEXT,approval TEXT,phase TEXT);").expect("schema");
        c.execute(
            "INSERT INTO owned_peers VALUES(?,'device',?,?,'ready')",
            params![user, GPU, QWEN35_9B],
        )
        .expect("ready");
        let link = || Link {
            id: m.id.clone(),
            revision: m.revision.clone(),
        };
        let (w, question) = simulate(&mut m.clone(), now).expect("preview");
        let review = OwnedReview {
            path_label: Some("局域网".into()),
            network_review: None,
            review_id: key(),
            peer: user.clone(),
            device: "test".into(),
            endpoint: "device".into(),
            backend: GPU.into(),
            model_sha256: QWEN35_9B.into(),
            question: Some(question),
            output_limit: Some(w.limit),
            digest: "proof".into(),
            expires_unix: (now + 50).to_string(),
        };
        let tx = c.transaction().expect("transaction");
        let mut changed = review.clone();
        changed.question = Some("changed".into());
        assert!(link().reserve(&tx, &changed).is_err());
        link().reserve(&tx, &review).expect("approved");
        tx.rollback()
            .expect("failed receipt insert rolls back whole claim");
        assert_eq!(read(&c, &m.id).expect("original").spent, 0);
        let tx = c.transaction().expect("transaction");
        link().reserve(&tx, &review).expect("approved");
        tx.execute(
            "INSERT INTO owned_tasks VALUES(?,?,'proof','unknown')",
            params![review.review_id, user],
        )
        .expect("owned claim");
        tx.commit().expect("durable");
        drop(c);
        let mut c = db(&root).expect("reopen");
        let mut current = read(&c, &m.id).expect("restart");
        assert_eq!(current.spent, w.limit);
        assert!(retry_step(&mut current, "outline", now).is_err());
        assert!(
            link()
                .reserve(&c.transaction().expect("tx"), &review)
                .is_err()
        );
        let mut row = OwnedTask {
            peer: user,
            id: review.review_id,
            pool_model: None,
            approval: "proof".into(),
            phase: "unknown".into(),
            result: None,
            expires_unix: None,
        };
        assert!(reconcile(&mut c, &m.id, &current.revision, row.clone(), now).is_err());
        row.phase = "completed".into();
        row.expires_unix = Some((now + 50).to_string());
        row.result = Some("ok".into());
        c.execute_batch(
            "UPDATE owned_tasks SET phase='completed'; UPDATE owned_peers SET state='revoked';",
        )
        .expect("revoke");
        assert!(reconcile(&mut c, &m.id, &current.revision, row.clone(), now).is_err());
        c.execute_batch(
            "UPDATE owned_peers SET state='ready'; UPDATE owned_tasks SET phase='delete_pending';",
        )
        .expect("delete fixture");
        assert!(reconcile(&mut c, &m.id, &current.revision, row.clone(), now).is_err());
        c.execute_batch("UPDATE owned_tasks SET phase='completed'")
            .expect("clean fixture");
        let done = reconcile(&mut c, &m.id, &current.revision, row.clone(), now).expect("accept");
        assert_eq!(done.progress[0].state, "passed");
        assert_eq!(done.spent, w.limit);
        assert!(reconcile(&mut c, &m.id, &current.revision, row, now).is_err());
    }
}
