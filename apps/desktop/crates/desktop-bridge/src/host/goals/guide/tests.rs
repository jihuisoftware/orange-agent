use super::*;
use crate::api::goals::{GoalDelivery, GoalRules};

fn goal(c: &mut Connection, n: usize, peer: Option<String>) -> Goal {
    let g = insert(c, "保留订单编号和数量，最终给出汇总。".into(), "".into()).unwrap();
    change(c, &g.id, &g.revision, |g| {
        freeze(
            g,
            (1..=n).map(|i| format!("核对订单和数量 第{i}项")).collect(),
            peer,
            false,
        )
    })
    .unwrap()
}
fn pending(c: &mut Connection, g: &Goal, pin: &str, plan: bool) -> Goal {
    change(c, &g.id, &g.revision, |v| {
        let input = build(v, pin, plan)?;
        let proof = if v.guide.as_ref().unwrap().peer.is_some() {
            Some("e".repeat(64))
        } else {
            v.model_id = Some(format!("local-{}", "1".repeat(64)));
            None
        };
        reserve(v, input, key(), proof)
    })
    .unwrap()
}
fn reply(c: &mut Connection, g: &Goal, text: &str) -> Goal {
    let call = g.pending.as_ref().unwrap();
    change(c, &g.id, &g.revision, |v| settle(v, call, text.into())).unwrap()
}
#[test]
fn extractive_windows_retain_middle_facts_and_byte_provenance_across_reopen() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let mut c = db(dir.path()).unwrap();
    let g = goal(&mut c, 12, None);
    let p = pending(&mut c, &g, "", false);
    let note = "🎯标记«初稿»";
    let fact = "订单 QZ-9471 数量 83 件，必须保留。";
    let raw = format!(
        "{}{}{}{}{}",
        "文档🍊".repeat(480),
        note,
        "未作修改。".repeat(170),
        fact,
        "记录待查。".repeat(210)
    );
    let mut g = reply(&mut c, &p, &raw);
    for i in 2..=11 {
        let p = pending(&mut c, &g, "", false);
        g = reply(
            &mut c,
            &p,
            &format!("第{i}步已记录。{}", "样本。".repeat(130)),
        );
    }
    let next = build(&g, note, false).unwrap();
    assert!(
        next.question.len() <= 3000
            && next.question.contains("QZ-9471")
            && next.question.contains("Step 12 of 12")
    );
    assert!(next.question.contains(note) && next.question.contains("context shortened"));
    assert!(
        next.spans
            .iter()
            .any(|s| s.pinned && context::source(&g, s) == Some(note))
    );
    assert!(next.spans.iter().any(|s| s.step == 11));
    for span in &next.spans {
        let excerpt = context::source(&g, span).unwrap();
        assert!(
            next.question
                .contains(&serde_json::to_string(excerpt).unwrap())
        );
    }
    assert!(build(&g, "不在原文中的新指令", false).is_err());
    assert!(build(&g, &"🍊".repeat(97), false).is_err());
    drop(c);
    let c = db(dir.path()).unwrap();
    let reopened = read(&c, &g.id).unwrap();
    assert_eq!(reopened.outputs[0], raw);
    let same = build(&reopened, note, false).unwrap();
    assert_eq!(next.question, same.question);
    assert_eq!(next.digest, same.digest);
    assert_eq!(next.spans, same.spans);
}

#[test]
fn one_replan_preserves_prefix_and_limits_even_after_edit_and_process_loss() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let mut c = db(dir.path()).unwrap();
    let g = goal(&mut c, 3, None);
    assert!(build(&g, "", true).is_err());
    let p = pending(&mut c, &g, "", false);
    let g = reply(&mut c, &p, "总数 123");
    let prior = build(&g, "", false).unwrap();
    let p = pending(&mut c, &g, "123", true);
    drop(c);
    let mut c = db(dir.path()).unwrap();
    let p = read(&c, &p.id).unwrap();
    assert!(build(&p, "", false).is_err());
    assert!(
        change(&mut c, &p.id, &p.revision, |g| amend(
            g,
            vec!["wrong".into()]
        ))
        .is_err()
    );
    assert!(
        change(&mut c, &p.id, &p.revision, |g| settle(
            g,
            &key(),
            "wrong".into()
        ))
        .is_err()
    );
    let suggested = reply(&mut c, &p, "1. 只写结论");
    assert_eq!(suggested.steps, g.steps);
    assert_eq!(suggested.outputs, g.outputs);
    assert!(build(&suggested, "", true).is_err());
    for items in [
        vec![],
        vec!["a".to_owned(), "b".into(), "c".into()],
        vec![g.steps[0].clone()],
    ] {
        assert!(change(&mut c, &g.id, &suggested.revision, |v| amend(v, items)).is_err());
    }
    let revised = change(&mut c, &g.id, &suggested.revision, |v| {
        amend(v, vec!["只写结论".into()])
    })
    .unwrap();
    assert_eq!(revised.outputs, g.outputs);
    assert_eq!(
        revised.guide.as_ref().unwrap().amendments[0].replaced,
        g.steps[1..]
    );
    assert_ne!(prior.digest, build(&revised, "", false).unwrap().digest);
    assert!(
        change(&mut c, &g.id, &suggested.revision, |v| amend(
            v,
            vec!["stale".into()]
        ))
        .is_err()
    );
    assert!(
        change(&mut c, &g.id, &revised.revision, |v| begin(
            v,
            &key(),
            v.model_id.clone().unwrap(),
            false
        ))
        .is_err()
    );
    let p = pending(&mut c, &revised, "", false);
    let done = reply(&mut c, &p, "123");
    assert!(build(&done, "", false).is_err());
    assert_eq!(done.guide.unwrap().attempts.len(), 3);
}

#[test]
fn guided_correction_is_separate_and_only_once() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let mut c = db(dir.path()).unwrap();
    let g = goal(&mut c, 1, None);
    let g = change(&mut c, &g.id, &g.revision, |v| {
        v.delivery = Some(GoalDelivery {
            rules: GoalRules {
                format: "json".into(),
                fields: vec!["amount".into()],
                forbidden: "".into(),
                minimum_chars: 0,
                repair_once: true,
            },
            original: None,
            issues: vec![],
            original_issues: vec![],
        });
        Ok(())
    })
    .unwrap();
    let p = pending(&mut c, &g, "", false);
    let g = reply(&mut c, &p, "not json");
    let fixed = build(&g, "not json", false).unwrap();
    assert_eq!(fixed.kind, "repair");
    assert!(fixed.spans[0].rejected && fixed.question.contains("Failed checks: json"));
    assert!(change(&mut c, &g.id, &g.revision, |v| amend(v, vec!["new".into()])).is_err());
    let p = pending(&mut c, &g, "", false);
    let done = reply(&mut c, &p, r#"{"amount":42}"#);
    assert_eq!(delivery::status(&done).as_deref(), Some("passed"));
    assert_eq!(
        done.delivery.as_ref().unwrap().original.as_deref(),
        Some("not json")
    );
    assert!(build(&done, "", false).is_err());
}

#[test]
fn remote_never_bypasses_restrictions_by_shortening_or_pinning() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let mut c = db(dir.path()).unwrap();
    let g = goal(&mut c, 2, Some(key()));
    let p = pending(&mut c, &g, "", false);
    let g = reply(
        &mut c,
        &p,
        &format!(
            "first {} [仅本机] {} last",
            "r".repeat(5000),
            "e".repeat(5000)
        ),
    );
    for focus in ["", "first"] {
        let err = build(&g, focus, false).err().unwrap();
        assert_eq!(err.code, "TEXT_LOCAL_ONLY");
    }
    assert!(
        change(&mut c, &g.id, &g.revision, |v| amend(
            v,
            vec!["api_key=secret".into()]
        ))
        .is_err()
    );
}

#[test]
fn local_repair_permission_cannot_be_repurposed_for_remote_steps() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let mut c = db(dir.path()).unwrap();
    let mut g = insert(&mut c, "report".into(), "".into()).unwrap();
    g.delivery = Some(GoalDelivery {
        rules: GoalRules {
            format: "markdown".into(),
            fields: vec!["Report".into()],
            forbidden: "".into(),
            minimum_chars: 0,
            repair_once: true,
        },
        original: None,
        issues: vec![],
        original_issues: vec![],
    });
    for approval in [false, true] {
        let error = freeze(&mut g, vec!["write".into()], Some(key()), approval).unwrap_err();
        assert_eq!(error.code, "GOAL_LOCAL_CORRECTION");
    }
    g.delivery.as_mut().unwrap().rules.repair_once = false;
    freeze(&mut g, vec!["write".into()], Some(key()), true).unwrap();
    assert!(g.delivery.as_ref().unwrap().rules.repair_once);
    assert!(valid(&g));
}
