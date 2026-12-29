use super::*;

fn assignment(slot: &str, role: &str, inputs: &[&str]) -> AgentAssignment {
    AgentAssignment {
        slot: slot.into(),
        role: role.into(),
        inputs: inputs.iter().map(|s| s.to_string()).collect(),
        instruction: format!("Act as {role} and write the {slot} artifact"),
        required_text: "ok".into(),
        quote_input: None,
        forbidden_text: "forbidden".into(),
        limit: 64,
        repair_once: false,
    }
}
pub(super) fn plan() -> MissionPlan {
    MissionPlan {
        parallel: None,
        engine: None,
        objective: "Compose a report".into(),
        budget: 512,
        automatic: true,
        delay_seconds: 10,
        window_seconds: 600,
        assignments: vec![
            assignment("outline", "planner", &[]),
            assignment("draft", "writer", &["outline"]),
            assignment("review", "critic", &["draft"]),
            assignment("other", "writer", &[]),
            assignment("report", "editor", &["draft", "review", "other"]),
        ],
    }
}
fn new(p: MissionPlan) -> Mission {
    draft(p, format!("local-{}", "a".repeat(64)), "local-model".into()).expect("valid draft")
}
pub(super) fn active(p: MissionPlan) -> Mission {
    let mut m = new(p);
    let proof = m.approval.clone();
    authorize(&mut m, &proof, 100).expect("approved");
    m
}
pub(super) fn start(m: &mut Mission) -> Work {
    let w = reserve(m, false, 120).expect("claim").expect("ready");
    validate(m).expect("recoverable intent");
    w
}
pub(super) fn step(m: &mut Mission, out: &str) -> Work {
    let w = start(m);
    finish(m, &w, out, Some(10), 125).expect("settled");
    validate(m).expect("valid checkpoint");
    w
}
#[test]
fn a_plan_rejects_resource_collision_forward_references_orphans_and_invalid_budget() {
    let mut p = plan();
    p.assignments[1].slot = "outline".into();
    assert_eq!(
        validate_plan(&p).expect_err("writer collision").code,
        "MISSION_CONFLICT"
    );
    let mut p = plan();
    p.assignments[0].inputs.push("report".into());
    assert_eq!(
        validate_plan(&p).expect_err("cycle").code,
        "MISSION_DEPENDENCY"
    );
    let mut p = plan();
    p.assignments[4].inputs.pop();
    assert_eq!(
        validate_plan(&p).expect_err("unmerged").code,
        "MISSION_ORPHAN"
    );
    let mut p = plan();
    p.budget = 319;
    assert_eq!(
        validate_plan(&p).expect_err("budget").code,
        "MISSION_BUDGET"
    );
    let mut m = new(plan());
    assert!(reserve(&mut m, false, 120).is_err());
    assert!(authorize(&mut m, "wrong", 100).is_err());
    m.plan.assignments[2].instruction.push_str("changed");
    assert!(validate(&m).is_err());
}
#[test]
fn dependencies_hide_unrelated_work_and_require_review() {
    let mut m = active(plan());
    let w = step(&mut m, "ok PRIVATE_OUTLINE");
    assert_eq!(w.index, 0);
    let w = step(&mut m, "ok first draft");
    assert!(w.prompt.contains("PRIVATE_OUTLINE"));
    let w = step(&mut m, "ok specific feedback");
    assert!(w.prompt.contains("first draft") && !w.prompt.contains("PRIVATE_OUTLINE"));
    let w = step(&mut m, "ok independent");
    assert!(!w.prompt.contains("first draft") && !w.prompt.contains("feedback"));
    let w = step(&mut m, "ok final");
    assert!(
        w.prompt.contains("first draft")
            && w.prompt.contains("specific feedback")
            && w.prompt.contains("independent")
    );
    assert_eq!(m.state, "review");
    assert_eq!(m.spent, 50);
    assert!(reserve(&mut m, true, 230).is_err());
    command(&mut m, "accept", 250).expect("reviewed");
    assert!(command(&mut m, "accept", 250).is_err());
    assert!(retry_step(&mut m, "report", 250).is_err());
}
#[test]
fn a_failure_blocks_descendants_but_independent_work_can_commit() {
    let mut m = active(plan());
    step(&mut m, "ok forbidden");
    assert_eq!(m.progress[0].issue.as_deref(), Some("forbidden"));
    for i in [1, 2, 4] {
        assert_eq!(m.progress[i].state, "blocked");
    }
    assert_eq!(step(&mut m, "ok unrelated").index, 3);
    assert_eq!(m.state, "failed");
    assert!(command(&mut m, "accept", 145).is_err());
    retry_step(&mut m, "outline", 125).expect("explicit repair");
    let w = step(&mut m, "ok recovered");
    assert!(w.prompt.contains("previous attempt"));
    assert_eq!(m.progress[1].state, "ready");
    assert_eq!(m.progress[3].attempts, 1);
}
#[test]
fn repair_is_opt_in_and_preserves_other_reservations() {
    let mut p = plan();
    p.assignments[0].repair_once = true;
    let mut m = active(p.clone());
    step(&mut m, "bad");
    assert_eq!(m.progress[0].state, "repair");
    step(&mut m, "still bad");
    assert_eq!(m.progress[0].state, "failed");
    p.budget = 320;
    let mut m = active(p);
    step(&mut m, "bad");
    assert_eq!(m.progress[0].state, "failed");
    assert_eq!(
        retry_step(&mut m, "outline", 125)
            .expect_err("cannot borrow")
            .code,
        "MISSION_BUDGET"
    );
    assert_eq!(step(&mut m, "ok").index, 3);
}
#[test]
fn timers_pause_and_expiry_are_authoritative() {
    let mut m = active(plan());
    assert_eq!(
        reserve(&mut m, true, 109).err().expect("early").code,
        "MISSION_EARLY"
    );
    assert_eq!(m.spent, 0);
    command(&mut m, "pause", 110).expect("pause");
    assert!(reserve(&mut m, true, 115).is_err());
    command(&mut m, "resume", 120).expect("resume");
    let w = reserve(&mut m, true, 121)
        .expect("automatic")
        .expect("first");
    assert!(reserve(&mut m, true, 122).is_err());
    finish(&mut m, &w, "ok", Some(1), 710).expect("late");
    assert_eq!(m.state, "expired");
    assert!(m.progress[0].output.is_none());
    assert_eq!(m.spent, 64);
    assert!(retry_step(&mut m, "outline", 711).is_err());
    let mut p = plan();
    p.automatic = false;
    p.delay_seconds = 0;
    let mut paused = active(p);
    assert!(reserve(&mut paused, true, 121).is_err());
    command(&mut paused, "cancel", 122).expect("cancel");
    assert!(reserve(&mut paused, false, 123).is_err());
}
#[test]
fn a_crash_keeps_the_reservation_and_only_a_settled_failure_allows_a_new_attempt() {
    let dir = tempfile::tempdir().expect("temp");
    let root = dir.path().canonicalize().expect("canonical");
    let mut c = db(&root).expect("open");
    let m = active(plan());
    insert(&c, &m).expect("save");
    let mut prior = None;
    let claimed = change(&mut c, &m.id, &m.revision, |g| {
        prior = Some(start(g));
        Ok(())
    })
    .expect("save interrupted");
    drop(c);
    let mut c = db(&root).expect("reopen");
    let lost = read(&c, &m.id).expect("checkpoint");
    assert_eq!(lost.state, "uncertain");
    assert_eq!(lost.spent, 64);
    assert!(
        change(&mut c, &m.id, &lost.revision, |g| reserve(g, true, 130)
            .map(|_| ()))
        .is_err()
    );
    assert!(
        change(&mut c, &m.id, &lost.revision, |g| retry_step(
            g, "outline", 135
        ))
        .is_err()
    );
    let preserved = read(&c, &m.id).unwrap();
    assert_eq!(preserved.revision, lost.revision);
    assert_eq!(preserved.progress[0].request, lost.progress[0].request);
    assert_eq!(preserved.progress[0].attempts, 1);
    assert_eq!(preserved.spent, lost.spent);
    // Only an actual result on that reservation can move this branch to
    // failed. A new permit must still fence off its late duplicates.
    let failed = change(&mut c, &m.id, &lost.revision, |g| {
        finish(
            g,
            prior.as_ref().unwrap(),
            "missing required word",
            None,
            139,
        )
    })
    .unwrap();
    assert_eq!(failed.progress[0].state, "failed");
    let fresh = change(&mut c, &m.id, &failed.revision, |g| {
        retry_step(g, "outline", 140)
    })
    .expect("retry");
    let mut new_request = None;
    let active = change(&mut c, &m.id, &fresh.revision, |g| {
        new_request = Some(start(g));
        Ok(())
    })
    .expect("new permit");
    let old = prior.as_ref().expect("old permit");
    for v in [&claimed.revision, &active.revision] {
        assert!(
            change(&mut c, &m.id, v, |g| finish(
                g,
                old,
                "ok stale",
                Some(2),
                160
            ))
            .is_err()
        );
    }
    let w = new_request.as_ref().expect("new request");
    let done = change(&mut c, &m.id, &active.revision, |g| {
        finish(g, w, "ok fresh", None, 165)
    })
    .expect("commit");
    assert_eq!(done.spent, 128);
    assert!(done.progress[0].estimated);
    assert!(
        change(&mut c, &m.id, &done.revision, |g| finish(
            g,
            w,
            "ok again",
            Some(2),
            166
        ))
        .is_err()
    );
}
#[test]
fn simultaneous_triggers_have_at_most_one_winner() {
    let dir = tempfile::tempdir().expect("temp");
    let root = dir.path().canonicalize().expect("canonical");
    let c = db(&root).expect("open");
    let m = active(plan());
    insert(&c, &m).expect("save");
    let second = db(&root).expect("second");
    let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
    let threads = [c, second].map(|mut c| {
        let b = barrier.clone();
        let m = m.clone();
        std::thread::spawn(move || {
            b.wait();
            change(&mut c, &m.id, &m.revision, |g| {
                reserve(g, true, 120).map(|_| ())
            })
            .is_ok()
        })
    });
    let winners = threads
        .into_iter()
        .map(|t| t.join().expect("thread"))
        .filter(|won| *won)
        .count();
    assert_eq!(winners, 1);
    let readback = read(&db(&root).expect("db"), &m.id).expect("read");
    assert_eq!(readback.spent, 64);
    assert_eq!(readback.progress[0].attempts, 1);
    let other = tempfile::tempdir().expect("temp");
    assert!(
        read(
            &db(&other.path().canonicalize().expect("other")).expect("db"),
            &m.id
        )
        .is_err()
    );
}

#[test]
fn required_evidence_is_checked_against_the_authorized_input() {
    let mut p = plan();
    p.assignments[1].quote_input = Some("other".into());
    assert!(validate_plan(&p).is_err());
    p.assignments[1].quote_input = Some("outline".into());
    let mut m = active(p);
    step(&mut m, "ok 84376");
    let w = step(&mut m, "ok the number is right");
    assert!(w.prompt.contains("ok 84376"));
    assert_eq!(m.progress[1].issue.as_deref(), Some("quotation"));
    assert_eq!(m.progress[2].state, "blocked");
    retry_step(&mut m, "draft", 130).expect("retry");
    step(&mut m, "ok 84376 matches");
    assert_eq!(m.progress[1].state, "passed");
}

#[test]
fn in_place_edits_rotate_approval_and_never_replace_live_or_deleted_records() {
    let dir = tempfile::tempdir().expect("profile");
    let root = dir.path().canonicalize().expect("canonical profile path");
    let mut c = db(&root).expect("db");
    let original = new(plan());
    insert(&c, &original).expect("insert");
    let mut next = plan();
    next.automatic = false;
    next.delay_seconds = 0;
    next.assignments[1].inputs.clear();
    next.assignments[4].inputs.push("outline".into());
    let edited = replace_draft(&mut c, &original.id, &original.revision, next).expect("save");
    assert_eq!(edited.id, original.id);
    assert_eq!(edited.model_id, original.model_id);
    assert_eq!(edited.state, "draft");
    assert_eq!(edited.spent, 0);
    assert_eq!(edited.progress[1].state, "ready");
    assert_ne!(edited.revision, original.revision);
    assert_ne!(edited.approval, original.approval);
    assert!(replace_draft(&mut c, &edited.id, &original.revision, plan()).is_err());
    let mut invalid = plan();
    invalid.budget = 1;
    assert!(replace_draft(&mut c, &edited.id, &edited.revision, invalid).is_err());
    let back = replace_draft(&mut c, &edited.id, &edited.revision, plan())
        .expect("restore original content");
    assert_ne!(back.approval, original.approval);
    assert!(
        change(&mut c, &back.id, &back.revision, |m| authorize(
            m,
            &original.approval,
            100
        ))
        .is_err()
    );
    let live = change(&mut c, &back.id, &back.revision, |m| {
        authorize(m, &back.approval, 100)
    })
    .expect("approval");
    assert!(replace_draft(&mut c, &live.id, &live.revision, plan()).is_err());
    let other = new(plan());
    insert(&c, &other).expect("second draft");
    c.execute("DELETE FROM missions_v1 WHERE id=?", [&other.id])
        .expect("delete");
    assert!(replace_draft(&mut c, &other.id, &other.revision, plan()).is_err());
    assert_eq!(
        read(&c, &live.id).expect("preserved").revision,
        live.revision
    );
}

#[test]
fn codex_profile_is_approved_and_cannot_downgrade_or_cross_roles() {
    let mut p = plan();
    p.engine = Some("codex".into());
    let mut m = active(p);
    assert_eq!(m.plan.engine, Some(Engine::Codex.text_profile()));
    let mut modified = m.clone();
    modified.plan.engine = None;
    assert!(validate(&modified).is_err());
    let mut unavailable = m.plan.clone();
    unavailable.engine = Some(format!("codex.text.v1.{}", "0".repeat(64)));
    assert_eq!(
        ready_engine(&unavailable).expect_err("stale engine").code,
        "MISSION_ENGINE_CHANGED"
    );
    let mut invalid_engine = plan();
    invalid_engine.engine = Some("unsupported".into());
    assert!(pin(invalid_engine).is_err());
    step(&mut m, "ok outline");
    step(&mut m, "ok private first draft");
    step(&mut m, "ok reviewed");
    let independent = start(&mut m);
    assert_eq!(independent.index, 3);
    assert!(!independent.prompt.contains("private first draft"));
    let charged = m.spent;
    command(&mut m, "cancel", 127).expect("cancel");
    assert!(finish(&mut m, &independent, "late", Some(1), 128).is_err());
    assert!(reserve(&mut m, false, 129).is_err());
    assert_eq!(m.spent, charged);
    assert!(m.progress[3].output.is_none());
    validate(&m).expect("cancelled with no replay");
}

#[test]
fn group_reservation_is_atomic_and_completed_sibling_survives_interruption() {
    let mut p = plan();
    p.parallel = Some(true);
    p.assignments[3].inputs = vec!["outline".into()];
    let mut m = active(p);
    step(&mut m, "ok outline");
    let group = reserve_group(&mut m, true, 122).unwrap();
    assert_eq!(group.len(), 2);
    assert_eq!(m.spent, 138);
    assert_ne!(group[0].request, group[1].request);
    assert!(group.iter().all(|w| w.prompt.contains("ok outline")));
    validate(&m).unwrap();
    assert!(reserve_group(&mut m, true, 124).is_err());
    finish(&mut m, &group[1], "ok sibling", Some(9), 125).unwrap();
    validate(&m).unwrap();
    assert_eq!(m.state, "uncertain");
    assert_eq!(m.spent, 83);
    let mut restarted: Mission = serde_json::from_str(&serde_json::to_string(&m).unwrap()).unwrap();
    assert!(reserve_group(&mut restarted, true, 126).is_err());
    let lost_slot = restarted.plan.assignments[group[0].index].slot.clone();
    assert!(retry_step(&mut restarted, &lost_slot, 126).is_err());
    assert_eq!(
        restarted.progress[group[0].index].request.as_ref(),
        Some(&group[0].request)
    );
    assert!(finish(&mut restarted, &group[1], "ok duplicate", Some(9), 126).is_err());
    command(&mut restarted, "cancel", 127).unwrap();
    assert!(finish(&mut restarted, &group[0], "ok late", Some(4), 128).is_err());
    assert_eq!(restarted.progress[3].state, "passed");
    assert_eq!(restarted.spent, 83);
}

#[test]
fn suggested_graph_preserves_dependencies_and_flags_competing_claims() {
    let ordered =
        graph::suggest("先把信息分类，然后校对分类".into(), "done".into(), false).unwrap();
    assert_ne!(ordered.parallel, Some(true));
    assert!(
        ordered.assignments[2]
            .inputs
            .contains(&"part_a".to_string())
    );
    let p = graph::suggest("费用核算；风险评估".into(), "done".into(), false).unwrap();
    let mut m = active(p);
    let issued = m.start_unix.parse::<i64>().unwrap();
    assert_eq!(issued, 100);
    step(&mut m, "outline");
    let jobs = reserve_group(&mut m, false, 126).unwrap();
    assert_eq!(jobs.len(), 2);
    finish(&mut m, &jobs[1], "cost: 10", Some(4), 127).unwrap();
    finish(&mut m, &jobs[0], "cost: 30", Some(5), 128).unwrap();
    let review = step(&mut m, "conflict");
    assert!(review.prompt.contains("cost: 30") && review.prompt.contains("cost: 10"));
    step(&mut m, "done");
    assert_eq!(m.state, "review");
    assert_eq!(graph::conflicts(&m), vec!["cost · part_a / part_b"]);
    assert!(command(&mut m, "accept", 130).is_err());
    command(&mut m, "accept_conflicts", 130).unwrap();
    assert_eq!(m.state, "accepted");
}

#[test]
fn six_distinct_requests_run_in_pairs_with_partitioned_review() {
    let p = graph::suggest(
        "outline; risks; cost; delivery; validation; rollback".into(),
        "done".into(),
        false,
    )
    .unwrap();
    assert_eq!(p.assignments.len(), 10);
    let mut m = active(p);
    step(&mut m, "work plan");
    for n in 0..3 {
        let pair = reserve_group(&mut m, false, 127).unwrap();
        assert_eq!(pair.len(), 2);
        for (i, work) in pair.iter().enumerate() {
            finish(&mut m, work, &format!("proof-{}", 2 * n + i), Some(5), 128).unwrap();
        }
    }
    let a = step(&mut m, "summary-a");
    let b = step(&mut m, "summary-b");
    assert!(a.prompt.contains("proof-2") && !a.prompt.contains("proof-3"));
    assert!(b.prompt.contains("proof-3") && !b.prompt.contains("proof-2"));
    let end = step(&mut m, "done");
    assert!(end.prompt.contains("summary-a") && end.prompt.contains("summary-b"));
    assert!(!end.prompt.contains("proof-"));
    assert_eq!(m.state, "review");
    assert!(m.spent < m.plan.budget);
}

#[test]
fn longer_ready_branch_runs_first_without_claiming_dependent_or_serial_work() {
    let mut p = plan();
    p.assignments = vec![
        assignment("short", "writer", &[]),
        assignment("middle", "writer", &[]),
        assignment("long", "writer", &[]),
        assignment("dependent", "writer", &["long"]),
        assignment("critique", "critic", &["dependent", "middle"]),
        assignment("report", "editor", &["short", "critique"]),
    ];
    let mut serial = active(p.clone());
    assert_eq!(reserve_group(&mut serial, true, 120).unwrap()[0].index, 0);
    p.parallel = Some(true);
    let mut m = active(p);
    let group = reserve_group(&mut m, true, 120).unwrap();
    assert_eq!(
        group.iter().map(|w| w.index).collect::<Vec<_>>(),
        vec![2, 1]
    );
    assert_eq!(m.progress[3].state, "blocked");
    finish(&mut m, &group[1], "ok middle", Some(4), 122).unwrap();
    assert!(reserve_group(&mut m, true, 123).is_err());
    finish(&mut m, &group[0], "ok long", Some(7), 123).unwrap();
    let second = reserve_group(&mut m, true, 124).unwrap();
    assert_eq!(
        second.iter().map(|w| w.index).collect::<Vec<_>>(),
        vec![3, 0]
    );
    assert!(second[0].prompt.contains("ok long"));
    assert!(!second[0].prompt.contains("ok middle"));
    assert!(!second[1].prompt.contains("ok long"));
    validate(&m).unwrap();
}
