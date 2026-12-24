//! Derive a reviewable repair branch from a settled failure. The caller can
//! select a slot and accept a digest, never replace the graph or its limits.
use super::*;

fn proposal(original: &Mission, slot: &str, at: i64) -> Result<Mission> {
    validate(original)?;
    if !matches!(original.state.as_str(), "failed" | "paused")
        || expired(original, at)?
        || original.progress.iter().any(|p| p.state == "uncertain")
    {
        return Err(conflict());
    }
    let mut m = original.clone();
    let index = m
        .plan
        .assignments
        .iter()
        .position(|a| a.slot == slot)
        .ok_or_else(conflict)?;
    let target = &m.plan.assignments[index];
    let prior = &m.progress[index];
    if prior.state != "failed"
        || prior.attempts == 0
        || prior.attempts >= 8
        || prior.output.is_none()
        || target.inputs.len() >= 4
        || m.plan.assignments.len() >= 10
        || target.inputs.iter().any(|s| s.starts_with("check_fix_"))
    {
        return Err(failure("MISSION_REPLAN_LIMIT"));
    }
    if !target.forbidden_text.is_empty()
        && quotation(&m, index).is_some_and(|s| s.contains(&target.forbidden_text))
    {
        return Err(failure("MISSION_CONTRADICTION"));
    }
    let goal = match prior.issue.as_deref() {
        Some("missing") => format!(
            "List a short correction checklist. The answer must contain this exact phrase: {}",
            serde_json::to_string(&target.required_text).map_err(storage)?
        ),
        Some("quotation") => format!(
            "Check that the next draft will quote {} verbatim. Do not rewrite the quoted words.",
            target.quote_input.as_deref().ok_or_else(invalid)?
        ),
        Some("forbidden") => format!(
            "Suggest alternative wording. The next answer must exclude this phrase: {}",
            serde_json::to_string(&target.forbidden_text).map_err(storage)?
        ),
        _ => return Err(conflict()),
    };
    let name = (1..=10)
        .map(|i| format!("check_fix_{i}"))
        .find(|s| !m.plan.assignments.iter().any(|a| &a.slot == s))
        .ok_or_else(conflict)?;
    let helper = AgentAssignment {
        slot: name.clone(),
        role: "critic".into(),
        inputs: target.inputs.clone(),
        instruction: goal,
        limit: 64,
        repair_once: false,
        required_text: String::new(),
        forbidden_text: String::new(),
        quote_input: None,
    };
    // The original role still has to satisfy every check on the same inputs.
    // Never promote the rejected response to an accepted input.
    m.plan.assignments[index].inputs.push(name);
    m.plan.assignments.insert(index, helper);
    validate_plan(&m.plan)?;
    let mut t = initial_progress(&m.plan).swap_remove(index);
    t.state = "ready".into();
    m.progress.insert(index, t);
    let prior = &mut m.progress[index + 1];
    prior.state = "waiting".into();
    prior.output = None;
    prior.issue = None;
    m.state = "paused".into();
    refresh(&mut m);
    let remaining: u32 = m
        .progress
        .iter()
        .zip(&m.plan.assignments)
        .filter(|(p, _)| p.state != "passed")
        .map(|(_, a)| a.limit)
        .sum();
    if m.spent + remaining > m.plan.budget {
        return Err(failure("MISSION_BUDGET"));
    }
    prompt(&m, index)?;
    m.approval_revision = Some(original.revision.clone());
    m.approval = digest(&m)?;
    m.merge_conflicts = graph::conflicts(&m);
    validate(&m)?;
    Ok(m)
}

fn apply(m: &mut Mission, slot: &str, proof: &str, at: i64) -> Result<()> {
    let next = proposal(m, slot, at)?;
    if next.approval != proof {
        return Err(conflict());
    }
    *m = next;
    Ok(())
}

pub(crate) async fn review(
    handle: String,
    id: String,
    revision: String,
    slot: String,
    approval: Option<String>,
) -> Result<Mission> {
    local(handle, move |h, c| {
        if let Some(proof) = approval {
            change(c, &id, &revision, |m| {
                if model(h)?.0 != m.model_id {
                    return Err(failure("CHAT_MODEL_CHANGED"));
                }
                ready_engine(&m.plan)?;
                apply(m, &slot, &proof, runs::now()?)
            })
        } else {
            let m = read_at(c, &id, Some(&revision))?;
            proposal(&m, &slot, runs::now()?)
        }
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> Mission {
        let mut plan = super::super::tests::plan();
        plan.parallel = Some(true);
        let mut m = super::super::tests::active(plan);
        super::super::tests::step(&mut m, "ok outline");
        super::super::tests::step(&mut m, "missing value");
        super::super::tests::step(&mut m, "ok independent");
        assert_eq!(m.state, "failed");
        m
    }
    #[test]
    fn replan_preserves_completed_outputs_budget_and_deadline_and_merges_once() {
        use super::super::tests::step;
        let mut m = fixture();
        let original = m.clone();
        let prev = proposal(&m, "draft", 130).unwrap();
        assert_eq!(m.plan.assignments.len(), 5);
        assert!(apply(&mut m, "draft", &original.approval, 130).is_err());
        apply(&mut m, "draft", &prev.approval, 130).unwrap();
        assert!(apply(&mut m, "draft", &prev.approval, 130).is_err());
        assert_eq!(m.state, "paused");
        assert_eq!(m.plan.budget, original.plan.budget);
        assert_eq!(m.expires_unix, original.expires_unix);
        assert_eq!(m.spent, original.spent);
        assert_eq!(m.progress[2].attempts, 1);
        assert_eq!(m.progress[2].spent, original.progress[1].spent);
        assert_eq!(m.progress[4].output, original.progress[3].output);
        assert_eq!(
            m.plan.assignments[1].inputs,
            original.plan.assignments[1].inputs
        );
        assert_eq!(m.plan.assignments[2].required_text, "ok");
        assert!(reserve(&mut m, false, 131).is_err());
        command(&mut m, "resume", 132).unwrap();
        step(&mut m, "include ok");
        let revision = step(&mut m, "ok revised");
        assert!(revision.prompt.contains("include ok"));
        step(&mut m, "ok reviewed");
        step(&mut m, "ok final");
        assert_eq!(m.state, "review");
        assert_eq!(m.progress[4].request, original.progress[3].request);
        assert!(m.spent <= m.plan.budget);
        command(&mut m, "accept", 133).unwrap();
        assert_eq!(m.state, "accepted");
    }
    #[test]
    fn no_extra_approval_for_expired_unknown_or_over_budget_work() {
        let mut m = fixture();
        assert!(proposal(&m, "draft", 710).is_err());
        m.plan.budget = 320;
        m.approval = digest(&m).unwrap();
        assert_eq!(
            proposal(&m, "draft", 130).unwrap_err().code,
            "MISSION_BUDGET"
        );
        let mut live = super::super::tests::active(super::super::tests::plan());
        super::super::tests::start(&mut live);
        assert!(proposal(&live, "outline", 130).is_err());
    }
}
