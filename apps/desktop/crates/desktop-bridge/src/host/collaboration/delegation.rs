//! A desktop approval does not grant the independent daemon execution rights.
//! Only a consumed local preview can insert a mission plus its dispatch proof.
use super::*;

pub(super) fn approved(c: &Connection, m: &Mission) -> Result<bool> {
    if m.origin.is_some()
        || !m.plan.automatic
        || m.plan.engine.is_some()
        || m.plan.parallel == Some(true)
        || device::peer(m).is_some()
    {
        return Ok(false);
    }
    c.query_row(
        "SELECT EXISTS(SELECT 1 FROM mission_delegations_v1 WHERE id=? AND approval=?)",
        params![m.id, m.approval],
        |r| r.get(0),
    )
    .map_err(storage)
}

fn persist(c: &mut Connection, draft: &Mission, now: i64) -> Result<Mission> {
    let tx = c
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(storage)?;
    // A second preview must not create a second active job if the original
    // acknowledgement was lost, including across a daemon restart.
    let pending: bool = tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM missions_v1 m JOIN mission_delegations_v1 d USING(id)
         WHERE json_extract(m.body,'$.plan.objective')=? AND
         json_extract(m.body,'$.state') NOT IN ('accepted','cancelled','expired'))",
            [&draft.plan.objective],
            |row| row.get(0),
        )
        .map_err(storage)?;
    if pending {
        return Err(failure("MISSION_ALREADY_LINKED"));
    }
    insert(&tx, draft)?;
    let m = change_in(&tx, &draft.id, &draft.revision, |m| {
        authorize(m, &draft.approval, now)
    })?;
    tx.execute(
        "INSERT INTO mission_delegations_v1(id,approval) VALUES(?,?)",
        params![m.id, m.approval],
    )
    .map_err(storage)?;
    if !approved(&tx, &m)? {
        return Err(conflict());
    }
    tx.commit().map_err(storage)?;
    Ok(m)
}

fn control(
    c: &mut Connection,
    id: &str,
    rev: &str,
    action: &str,
    proof: Option<&str>,
    now: i64,
) -> Result<Mission> {
    let tx = c
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(storage)?;
    let original = read_at(&tx, id, Some(rev))?;
    if !approved(&tx, &original)? {
        return Err(conflict());
    }
    if action == "preview_replan" && proof.is_none() {
        return replan::repair_set(&original, now);
    }
    if action == "delete"
        && proof.is_none()
        && matches!(
            original.state.as_str(),
            "accepted" | "cancelled" | "expired"
        )
    {
        tx.execute(
            "DELETE FROM missions_v1 WHERE id=? AND revision=?",
            params![id, rev],
        )
        .map_err(storage)?;
        tx.commit().map_err(storage)?;
        return Ok(original);
    }
    let changed = change_in(&tx, id, rev, |m| match (action, proof) {
        ("apply_replan", Some(p)) => replan::apply_set(m, p, now),
        // Mark the workflow as ended, never the pending call as successful
        // or refunded. No retry authorization survives this transition.
        ("end_uncertain", None) if m.state == "uncertain" => command(m, "cancel", now),
        ("cancel", None) if m.state == "uncertain" => Err(conflict()),
        ("pause" | "resume" | "cancel" | "accept" | "accept_conflicts", None) => {
            command(m, action, now)
        }
        _ => Err(conflict()),
    })?;
    if action == "apply_replan" {
        tx.execute(
            "UPDATE mission_delegations_v1 SET approval=? WHERE id=? AND approval=?",
            params![changed.approval, id, original.approval],
        )
        .map_err(storage)?;
    }
    if !approved(&tx, &changed)? {
        return Err(conflict());
    }
    tx.commit().map_err(storage)?;
    Ok(changed)
}

pub struct DaemonMission(Mission);
impl DaemonMission {
    pub async fn enable(handle: String) -> Result<()> {
        crate::actor::call(handle.clone(), move |registry, _| {
            registry.current(&handle)?.delegated_only = true;
            Ok(())
        })
        .await
    }
    pub fn plan(&self) -> &Mission {
        &self.0
    }
    pub async fn preview(handle: String, objective: String) -> Result<Self> {
        local(handle, move |h, _| {
            if !h.delegated_only {
                return Err(conflict());
            }
            let (id, label) = model(h)?;
            let mut p = graph::pair(objective.trim().to_owned(), String::new(), false)?;
            p.automatic = true;
            Ok(Self(draft(p, id, label)?))
        })
        .await
    }
    pub async fn submit(self, handle: String) -> Result<Mission> {
        local(handle, move |h, c| {
            if !h.delegated_only || model(h)?.0 != self.0.model_id {
                return Err(conflict());
            }
            persist(c, &self.0, runs::now()?)
        })
        .await
    }
    pub async fn inspect(handle: String, id: String) -> Result<Mission> {
        local(handle, move |h, c| {
            let m = read(c, &id)?;
            if !h.delegated_only || !approved(c, &m)? {
                return Err(conflict());
            }
            Ok(m)
        })
        .await
    }
    pub async fn control(
        handle: String,
        id: String,
        revision: String,
        action: String,
        proof: Option<String>,
    ) -> Result<Mission> {
        local(handle, move |h, c| {
            if !h.delegated_only {
                return Err(conflict());
            }
            if action == "resume" && model(h)?.0 != read_at(c, &id, Some(&revision))?.model_id {
                return Err(failure("CHAT_MODEL_CHANGED"));
            }
            control(c, &id, &revision, &action, proof.as_deref(), runs::now()?)
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ending_an_interrupted_branch_retains_its_exact_reservation() {
        let dir = tempfile::tempdir().unwrap();
        let mut c = db(&dir.path().canonicalize().unwrap()).unwrap();
        let p = graph::pair("review".into(), String::new(), false).unwrap();
        let draft = draft(p, format!("local-{}", "a".repeat(64)), "local".into()).unwrap();
        let m = persist(&mut c, &draft, 100).unwrap();
        assert!(control(&mut c, &m.id, &m.revision, "end_uncertain", None, 101).is_err());
        let lost = change(&mut c, &m.id, &m.revision, |m| {
            reserve_group(m, true, 101)?;
            Ok(())
        })
        .unwrap();
        assert!(control(&mut c, &m.id, &m.revision, "end_uncertain", None, 102).is_err());
        assert!(control(&mut c, &m.id, &lost.revision, "cancel", None, 102).is_err());
        let ended = control(&mut c, &m.id, &lost.revision, "end_uncertain", None, 102).unwrap();
        assert_eq!(ended.state, "cancelled");
        assert_eq!(ended.spent, lost.spent);
        assert!(ended.spent > 0);
        assert_eq!(ended.progress[0].state, "uncertain");
        assert_eq!(ended.progress[0].request, lost.progress[0].request);
        assert!(control(&mut c, &m.id, &ended.revision, "resume", None, 103).is_err());
        assert!(control(&mut c, &m.id, &ended.revision, "preview_replan", None, 103).is_err());
    }

    #[test]
    fn only_delegated_receipts_resume_and_replan_spends_the_original_budget() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let mut c = db(&root).unwrap();
        let mut plan = graph::pair("比较部署方案".into(), String::new(), false).unwrap();
        plan.automatic = true;
        let draft = draft(plan, format!("local-{}", "a".repeat(64)), "local".into()).unwrap();
        let ordinary = super::super::tests::active(draft.plan.clone());
        insert(&c, &ordinary).unwrap();
        assert!(!approved(&c, &ordinary).unwrap());
        let m = persist(&mut c, &draft, 100).unwrap();
        assert!(persist(&mut c, &draft, 100).is_err());
        let step = |c: &mut Connection, m: &Mission, text: &str| {
            change(c, &m.id, &m.revision, |v| {
                let jobs = reserve_group(v, true, 101)?;
                assert_eq!(jobs.len(), 1);
                finish(v, &jobs[0], text, Some(20), 102)
            })
            .unwrap()
        };
        let m = step(&mut c, &m, "方案\nprice: 10");
        let first = m.progress[0].request.clone();
        drop(c);
        let mut c = db(&root).unwrap();
        let m = read(&c, &m.id).unwrap();
        assert!(approved(&c, &m).unwrap());
        assert_eq!(m.next_slots.as_ref().unwrap(), &["audit"]);
        let m = step(&mut c, &m, "missing heading");
        assert_eq!(m.state, "failed");
        let proposal = control(&mut c, &m.id, &m.revision, "preview_replan", None, 104).unwrap();
        assert!(
            control(
                &mut c,
                &m.id,
                &m.revision,
                "apply_replan",
                Some("wrong"),
                104
            )
            .is_err()
        );
        let paused = control(
            &mut c,
            &m.id,
            &m.revision,
            "apply_replan",
            Some(&proposal.approval),
            104,
        )
        .unwrap();
        assert_eq!(paused.state, "paused");
        assert!(control(&mut c, &m.id, &m.revision, "resume", None, 104).is_err());
        let live = control(&mut c, &m.id, &paused.revision, "resume", None, 104).unwrap();
        let m = step(&mut c, &live, "风险\nprice: 20");
        let m = step(&mut c, &m, "结论 [proposal] [audit]");
        assert_eq!(m.spent, 80);
        assert_eq!(m.plan.budget, draft.plan.budget);
        assert_eq!(m.progress[0].request, first);
        assert_eq!(m.progress[0].attempts, 1);
        assert_eq!(m.state, "review");
        assert!(!m.merge_conflicts.is_empty());
        assert!(control(&mut c, &m.id, &m.revision, "accept", None, 110).is_err());
        assert!(control(&mut c, &m.id, &m.revision, "accept_conflicts", None, 110).is_ok());
    }
}
