use super::*;
use std::fs;
use std::os::unix::fs::symlink;

fn sample(root: &std::path::Path) -> DigestOffer {
    let schedule = Schedule {
        target: format!("peer-{}", "a".repeat(64)),
        instruction: "Summarize".into(),
        files: vec!["a.md".into(), "b.txt".into()],
        times: vec![110, 170],
        limit: 128,
        mode: Mode::Series,
    };
    let snap = inbox::snapshot(root, &schedule, None).unwrap();
    DigestOffer {
        id: key(),
        plan: Plan {
            folder: snap.folder,
            hashes: snap.hashes,
            schedule,
            model: "lab".into(),
            engine: Engine::Orange.text_profile(),
        },
        expires: Instant::now() + Duration::from_secs(90),
    }
}
fn fixture() -> tempfile::TempDir {
    let root = tempfile::tempdir_in("/private/tmp").unwrap();
    inbox::names(root.path(), true).unwrap();
    fs::write(root.path().join("inbox/a.md"), "batch 1").unwrap();
    fs::write(root.path().join("inbox/b.txt"), "batch 2").unwrap();
    root
}
fn enqueue(c: &Connection, root: &std::path::Path, row: &Row) -> String {
    let source = inbox::snapshot(root, &row.plan.schedule, Some(row.cursor)).unwrap();
    let sid = insert(c, "personal", "test").unwrap();
    c.execute(
        "UPDATE studio_sessions_v1 SET draft=? WHERE id=?",
        params![source.prompts[0], sid],
    )
    .unwrap();
    let room = read(c, &sid).unwrap();
    let job = Job {
        id: key(),
        engine: Engine::Orange.text_profile(),
        session: sid,
        revision: room.head.revision,
        lane: "gpu".into(),
        model: "test".into(),
        route: "local-test".into(),
        selection: StudioContext {
            ordinals: vec![],
            protocol: "chat_completions".into(),
            output_limit: 128,
        },
        phase: "queued".into(),
        owner: "prior".into(),
        request: None,
    };
    add(c, &job, None, false, "personal", 1, 110).unwrap();
    record(c, row, 110, Some(&job.id), Some(&source.hashes[0]), None).unwrap();
    job.id
}

#[test]
fn only_explicit_regular_files_can_be_disclosed() {
    let tmp = fixture();
    let root = tmp.path();
    let mut s = sample(root).plan.schedule;
    let snap = inbox::snapshot(root, &s, None).unwrap();
    assert_eq!(snap.prompts.len(), 2);
    assert!(snap.prompts[0].contains("batch 1") && !snap.prompts[0].contains("batch 2"));
    assert!(!snap.prompts[0].contains("a.md"));
    fs::write(root.join("inbox/b.txt"), "[local-only] private").unwrap();
    assert_eq!(
        inbox::snapshot(root, &s, None).err().unwrap().code,
        "TEXT_LOCAL_ONLY"
    );
    assert!(inbox::snapshot(root, &s, Some(0)).is_ok());
    assert!(inbox::snapshot(root, &s, Some(1)).is_err());
    s.target = format!("local-{}", "b".repeat(64));
    s.mode = Mode::Changes;
    let changed = inbox::snapshot(root, &s, None).unwrap();
    assert_eq!(changed.prompts.len(), 1);
    assert!(changed.prompts[0].contains("private"));
    fs::hard_link(root.join("inbox/a.md"), root.join("other")).unwrap();
    assert!(inbox::snapshot(root, &s, None).is_err());
    symlink(root.join("inbox/b.txt"), root.join("inbox/link.txt")).unwrap();
    s.files = vec!["link.txt".into()];
    assert!(inbox::snapshot(root, &s, None).is_err());
    fs::rename(root.join("inbox"), root.join("otherbox")).unwrap();
    symlink(root.join("otherbox"), root.join("inbox")).unwrap();
    assert!(inbox::names(root, true).is_err());
}

#[test]
fn rollback_crash_and_unconfirmed_job_never_create_a_second_call() {
    let tmp = fixture();
    let root = tmp.path();
    let mut c = db(root).unwrap();
    let id = commit_plan(&c, sample(root), 100).unwrap();
    assert!(commit_plan(&c, sample(root), 100).is_err());
    let initial = state(&c, &id).unwrap();
    let tx = c.transaction().unwrap();
    enqueue(&tx, root, &initial);
    tx.rollback().unwrap();
    assert_eq!(state(&c, &id).unwrap().cursor, 0);
    assert_eq!(
        c.query_row("SELECT count(*) FROM studio_jobs_v1", [], |row| row
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    let tx = c.transaction().unwrap();
    let job = enqueue(&tx, root, &initial);
    tx.execute(
        "UPDATE studio_jobs_v1 SET phase='running',request='held'",
        [],
    )
    .unwrap();
    tx.commit().unwrap();
    drop(c);
    let c = db(root).unwrap();
    recover(&c, "new-owner", 170).unwrap();
    assert_eq!(get(&c, &job).unwrap().phase, "unknown");
    assert!(advance_calendar(&c, &id, 170).unwrap().is_none());
    assert!(advance_calendar(&c, &id, 2000).unwrap().is_none());
    assert_eq!(state(&c, &id).unwrap().cursor, 1);
    let info = view(&c, state(&c, &id).unwrap()).unwrap();
    assert_eq!(info["reserved"], 128);
    assert_eq!(info["budget"], 256);
    assert!(control(&c, &id, &initial.revision, "revoke").is_err());
    control(&c, &id, &state(&c, &id).unwrap().revision, "revoke").unwrap();
    assert!(control(&c, &id, &state(&c, &id).unwrap().revision, "delete").is_err());
    assert_eq!(get(&c, &job).unwrap().phase, "unknown");
}

#[test]
fn stale_material_and_revoked_queued_work_are_fenced() {
    let tmp = fixture();
    let root = tmp.path();
    let mut c = db(root).unwrap();
    let id = commit_plan(&c, sample(root), 100).unwrap();
    let row = state(&c, &id).unwrap();
    control(&c, &id, &row.revision, "pause").unwrap();
    assert!(advance_calendar(&c, &id, 110).unwrap().is_none());
    control(&c, &id, &state(&c, &id).unwrap().revision, "resume").unwrap();
    let row = state(&c, &id).unwrap();
    let tx = c.transaction().unwrap();
    let job = enqueue(&tx, root, &row);
    tx.commit().unwrap();
    let sid = get(&c, &job).unwrap().session;
    let text = read(&c, &sid).unwrap().draft;
    verify_input(root, &c, &job, &text).unwrap();
    fs::write(root.join("inbox/a.md"), "different").unwrap();
    assert!(verify_input(root, &c, &job, &text).is_err());
    control(&c, &id, &state(&c, &id).unwrap().revision, "revoke").unwrap();
    assert_eq!(get(&c, &job).unwrap().phase, "cancelled");
    assert!(advance_calendar(&c, &id, 170).unwrap().is_none());
    let tx = c.transaction().unwrap();
    control(&tx, &id, &state(&tx, &id).unwrap().revision, "delete").unwrap();
    tx.commit().unwrap();
    assert!(state(&c, &id).is_err() && read(&c, &sid).is_err());
    assert!(root.join("inbox/a.md").exists());
}
