//! A reviewed DAG may need a factual or editorial change after its mechanical
//! checks have passed. No arbitrary graph, answer or ledger comes from the UI.
use super::*;

fn fingerprint(source: &Mission, slot: &str) -> Result<String> {
    orange_protocol::request_digest("personal-agent-review-source-v1", &(slot, source))
        .map_err(storage)
}

fn proposal(source: &Mission, slot: &str, instruction: &str, at: i64) -> Result<Mission> {
    validate(source)?;
    if source.state != "review" || source.resolution.is_some() || expired(source, at)? {
        return Err(conflict());
    }
    let instruction = instruction.trim();
    let start = source
        .plan
        .assignments
        .iter()
        .position(|a| a.slot == slot)
        .ok_or_else(conflict)?;
    if !text(instruction, 600)
        || instruction == source.plan.assignments[start].instruction.trim()
        || instruction.chars().any(|c| c.is_control() && c != '\n')
    {
        return Err(failure("MISSION_REVISION_INPUT"));
    }
    let mut next = source.clone();
    next.plan.assignments[start].instruction = instruction.to_owned();
    let mut affected = BTreeSet::new();
    let mut maximum = source.spent;
    // validate_plan requires topological order, so one forward pass computes
    // the transitive closure even when two dependent branches converge.
    for (index, (step, progress)) in next
        .plan
        .assignments
        .iter()
        .zip(&mut next.progress)
        .enumerate()
    {
        if index != start && !step.inputs.iter().any(|s| affected.contains(s)) {
            continue;
        }
        if progress.attempts >= 8 {
            return Err(failure("MISSION_REPLAN_LIMIT"));
        }
        affected.insert(step.slot.clone());
        maximum = maximum.checked_add(step.limit).ok_or_else(invalid)?;
        // Keep request history and accounting, but make the old answer
        // unavailable both to the next prompt and to the merge gate.
        progress.state = "waiting".into();
        progress.output = None;
        progress.issue = None;
    }
    if maximum > source.plan.budget {
        return Err(failure("MISSION_BUDGET"));
    }
    next.baseline = Some(MissionBaseline {
        revision: source.revision.clone(),
        slot: slot.to_owned(),
        digest: fingerprint(source, slot)?,
    });
    next.state = "paused".into();
    refresh(&mut next);
    next.approval_revision = Some(source.revision.clone());
    next.approval = digest(&next)?;
    next.merge_conflicts = graph::conflicts(&next);
    validate(&next)?;
    if next.state != "paused" || next.progress[start].state != "ready" {
        return Err(conflict());
    }
    if placement::assigned(&next, start).starts_with(device::DEVICE) {
        // This checks size and local-only markers on a clone. No owned task,
        // remote preview or persisted reservation is created here.
        let mut probe = next.clone();
        probe.state = "active".into();
        let (work, _) = device::simulate(&mut probe, at)?;
        if work.index != start {
            return Err(conflict());
        }
    } else {
        prompt(&next, start)?;
    }
    Ok(next)
}

fn apply(c: &mut Connection, source: &Mission, next: Mission, proof: &str) -> Result<Mission> {
    if next.approval != proof {
        return Err(conflict());
    }
    let tx = c
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(storage)?;
    let saved = change_in(&tx, &source.id, &source.revision, |live| {
        let reference = next.baseline.as_ref().ok_or_else(conflict)?;
        if fingerprint(live, &reference.slot)? != reference.digest || expired(live, runs::now()?)? {
            return Err(conflict());
        }
        tx.execute(
            "INSERT INTO mission_baselines_v1(id,body) VALUES(?,?)
            ON CONFLICT(id) DO UPDATE SET body=excluded.body",
            params![live.id, serde_json::to_string(live).map_err(storage)?],
        )
        .map_err(storage)?;
        *live = next;
        Ok(())
    })?;
    tx.commit().map_err(storage)?;
    Ok(saved)
}

pub(crate) async fn branch(
    handle: String,
    id: String,
    revision: String,
    slot: String,
    instruction: String,
    approval: Option<String>,
) -> Result<Mission> {
    origin::scoped(handle, id.clone(), move |h, c| {
        let source = read_at(c, &id, Some(&revision))?;
        let next = proposal(&source, &slot, &instruction, runs::now()?)?;
        let Some(proof) = approval else {
            return Ok(next);
        };
        ready_engine(&source.plan)?;
        device::check_target(h, c, &source)?;
        apply(c, &source, next, &proof)
    })
    .await
}

fn baseline(c: &Connection, current: &Mission) -> Result<Mission> {
    let reference = current.baseline.as_ref().ok_or_else(conflict)?;
    let body: String = c
        .query_row(
            "SELECT body FROM mission_baselines_v1 WHERE id=?",
            [&current.id],
            |r| r.get(0),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(conflict)?;
    let mut old: Mission = serde_json::from_str(&body).map_err(storage)?;
    validate(&old)?;
    if old.state != "review"
        || old.resolution.is_some()
        || old.id != current.id
        || old.revision != reference.revision
        || old.model_id != current.model_id
        || old.model_label != current.model_label
        || old.plan.budget != current.plan.budget
        || old.plan.engine != current.plan.engine
        || old.start_unix != current.start_unix
        || old.expires_unix != current.expires_unix
        || fingerprint(&old, &reference.slot)? != reference.digest
    {
        return Err(conflict());
    }
    old.merge_conflicts = graph::conflicts(&old);
    Ok(old)
}

pub(crate) async fn prior(handle: String, id: String, revision: String) -> Result<Mission> {
    origin::scoped(handle, id.clone(), move |_, c| {
        baseline(c, &read_at(c, &id, Some(&revision))?)
    })
    .await
}

fn restore_in(c: &mut Connection, id: &str, revision: &str, proof: &str) -> Result<Mission> {
    let tx = c
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(storage)?;
    let review = change_in(&tx, id, revision, |current| {
        if !matches!(current.state.as_str(), "paused" | "review" | "failed")
            || current.progress.iter().any(|p| p.state == "uncertain")
            || current.baseline.as_ref().is_none_or(|b| b.digest != proof)
        {
            return Err(conflict());
        }
        let mut prior = baseline(&tx, current)?;
        // Never drop an extra reviewer's spend. A graph expanded in a
        // subsequent replan stays available for comparison, not rollback.
        if current.plan.assignments.len() != prior.plan.assignments.len() {
            return Err(failure("MISSION_REVISION_GRAPH"));
        }
        for (i, (was, now)) in prior
            .plan
            .assignments
            .iter()
            .zip(&current.plan.assignments)
            .enumerate()
        {
            let old = &mut prior.progress[i];
            let live = &current.progress[i];
            if was.slot != now.slot
                || was.limit != now.limit
                || live.spent < old.spent
                || live.attempts < old.attempts
            {
                return Err(conflict());
            }
            old.attempts = live.attempts;
            old.spent = live.spent;
            old.estimated |= live.estimated;
        }
        prior.spent = current.spent;
        prior.baseline = None;
        prior.approval_revision = Some(current.revision.clone());
        prior.approval = digest(&prior)?;
        *current = prior;
        Ok(())
    })?;
    if tx
        .execute("DELETE FROM mission_baselines_v1 WHERE id=?", [id])
        .map_err(storage)?
        != 1
    {
        return Err(conflict());
    }
    tx.commit().map_err(storage)?;
    Ok(review)
}

pub(crate) async fn restore(
    handle: String,
    id: String,
    revision: String,
    proof: String,
) -> Result<Mission> {
    origin::scoped(handle, id.clone(), move |_, c| {
        restore_in(c, &id, &revision, &proof)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    fn review(now: i64) -> Mission {
        let mut m = super::super::tests::active(super::super::tests::plan());
        for text in [
            "ok outline",
            "ok first",
            "ok checked",
            "ok independent",
            "ok final",
        ] {
            super::super::tests::step(&mut m, text);
        }
        m.start_unix = (now - 20).to_string();
        m.expires_unix = (now + 580).to_string();
        validate(&m).unwrap();
        m
    }

    #[test]
    fn edit_only_descendants_and_restore_after_reopen_without_resetting_spend() {
        let profile = tempfile::tempdir().unwrap();
        let root = profile.path().canonicalize().unwrap();
        let mut c = db(&root).unwrap();
        let now = runs::now().unwrap();
        let source = review(now);
        insert(&c, &source).unwrap();
        let preview = proposal(&source, "draft", "Explain the conclusion", now).unwrap();
        assert_eq!(preview.state, "paused");
        assert_eq!(
            preview
                .progress
                .iter()
                .map(|p| p.state.as_str())
                .collect::<Vec<_>>(),
            ["passed", "ready", "waiting", "passed", "waiting"]
        );
        assert_eq!(preview.progress[3].request, source.progress[3].request);
        assert!(preview.progress[4].output.is_none());
        assert_eq!(preview.spent, source.spent);
        assert!(apply(&mut c, &source, preview.clone(), "wrong proof").is_err());
        let proof = preview.approval.clone();
        let saved = apply(&mut c, &source, preview.clone(), &proof).unwrap();
        assert!(apply(&mut c, &source, preview, &proof).is_err());
        drop(c);
        let mut c = db(&root).unwrap();
        let original = baseline(&c, &saved).unwrap();
        assert_eq!(original.revision, source.revision);
        let recovery = &saved.baseline.as_ref().unwrap().digest;
        let running = change(&mut c, &saved.id, &saved.revision, |m| {
            command(m, "resume", now)?;
            let work = reserve(m, false, now)?.ok_or_else(conflict)?;
            assert_eq!(work.index, 1);
            assert!(!work.prompt.contains("ok first") && !work.prompt.contains("ok independent"));
            assert!(work.prompt.contains("ok outline"));
            finish(m, &work, "ok revised", Some(11), now)?;
            command(m, "pause", now)
        })
        .unwrap();
        assert!(restore_in(&mut c, &running.id, &saved.revision, recovery).is_err());
        assert!(restore_in(&mut c, &running.id, &running.revision, "wrong proof").is_err());
        let restored = restore_in(&mut c, &running.id, &running.revision, recovery).unwrap();
        assert!(restored.baseline.is_none());
        assert_eq!(restored.spent, source.spent + 11);
        assert_eq!(restored.progress[1].attempts, 2);
        assert_eq!(restored.progress[1].output, source.progress[1].output);
        assert_eq!(restored.state, "review");
        assert!(baseline(&c, &saved).is_err());
        let next = proposal(&restored, "report", "Write the summary", now).unwrap();
        let key = next.approval.clone();
        let after = apply(&mut c, &restored, next, &key).unwrap();
        c.execute("DELETE FROM missions_v1 WHERE id=?", [&after.id])
            .unwrap();
        assert!(baseline(&c, &after).is_err());
    }

    #[test]
    fn no_revision_for_an_uncertain_result_a_spent_budget_or_expired_approval() {
        let now = runs::now().unwrap();
        let mut m = review(now);
        assert!(proposal(&m, "other", "Try again", now + 580).is_err());
        m.plan.budget = 320;
        // A full first reservation leaves room for the editor but not the
        // four steps depending on the outline.
        m.progress[0].estimated = true;
        m.spent += 64 - m.progress[0].spent;
        m.progress[0].spent = 64;
        m.approval = digest(&m).unwrap();
        assert_eq!(
            proposal(&m, "outline", "Replace the starting point", now)
                .unwrap_err()
                .code,
            "MISSION_BUDGET"
        );
        let mut next = proposal(&m, "report", "Revise only the report", now).unwrap();
        command(&mut next, "resume", now).unwrap();
        reserve(&mut next, false, now).unwrap().unwrap();
        assert_eq!(next.state, "uncertain");
        assert!(proposal(&next, "report", "Try again", now).is_err());
    }
}
