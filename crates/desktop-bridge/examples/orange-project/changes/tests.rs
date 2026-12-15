use super::*;

fn state(root: &Path) -> State {
    State {
        path: root.join("journal.json"),
        _lock: File::open(root).expect("test root"),
    }
}

fn setup() -> Result<(tempfile::TempDir, String, Files)> {
    let dir = tempfile::Builder::new()
        .prefix("oa-publication-")
        .tempdir_in("/private/tmp")?;
    let root = dir.path();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../examples/project-checks/rust")
        .canonicalize()?;
    let before = read_tree(&fixture, "rust")?;
    materialize(root, &before)?;
    let mut after = before.clone();
    for (file, from, to) in [
        ("src/sum.rs", " - ", " + "),
        ("src/product.rs", " + ", " * "),
    ] {
        after.insert(file.into(), before[file].replace(from, to));
    }
    let baseline = runner::verify(&before, "rust")?;
    let verified = runner::verify(&after, "rust")?;
    assert_eq!(baseline.failed, 2);
    assert!(verified.success());
    let mut r = Report {
        version: 1,
        language: "rust".into(),
        phase: "checked".into(),
        files: hashes(&before),
        baseline,
        attempts: 2,
        verified: Some(verified),
        diff: String::new(),
        receipt: None,
        coding: None,
    };
    state(root).propose(root, &before, &after, &mut r)?;
    Ok((dir, r.receipt.ok_or("proposal")?, before))
}

fn crash(root: &Path, op: &str, id: &str, point: &str) -> Result<()> {
    let status = Command::new(env::current_exe()?)
        .args(["--exact", "changes::tests::interrupted", "--nocapture"])
        .env("OA_TEST_PROJECT_CRASH", point)
        .env("OA_RECOVERY_TEST_ROOT", root)
        .env("OA_RECOVERY_TEST_ID", id)
        .env("OA_RECOVERY_TEST_ACTION", op)
        .status()?;
    assert_eq!(status.code(), Some(71), "{op} did not reach {point}");
    Ok(())
}

#[test]
fn interrupted() -> Result<()> {
    if let Some(path) = env::var_os("OA_RECOVERY_TEST_ROOT") {
        let root = PathBuf::from(path);
        assert_eq!(root.canonicalize()?, root);
        assert_eq!(root.parent(), Some(Path::new("/private/tmp")));
        assert!(
            root.file_name()
                .expect("root")
                .to_string_lossy()
                .starts_with("oa-publication-")
        );
        let op = match env::var("OA_RECOVERY_TEST_ACTION")?.as_str() {
            "apply" => Action::Apply,
            "rollback" => Action::Rollback,
            _ => panic!("invalid test action"),
        };
        state(&root).publish(&root, "rust", &env::var("OA_RECOVERY_TEST_ID")?, op)?;
        panic!("expected interruption");
    }
    for (i, point) in [
        "intent",
        "partial",
        "prepared",
        "exchanged",
        "synced",
        "between",
    ]
    .iter()
    .enumerate()
    {
        let (dir, apply, before) = setup()?;
        let root = dir.path();
        let state = state(root);
        crash(root, "apply", &apply, point)?;
        state.status(root)?;
        let r = state.load()?;
        let current = read_tree(root, "rust")?;
        let completed = r.after.iter().filter(|(k, v)| current[*k] == **v).count();
        assert_eq!(completed, usize::from(i >= 3));
        let undo = r.id(root, true)?;
        let resume = r.resume_id(root, &current)?;
        assert!(state.retire(root, &undo).is_err());
        assert!(state.publish(root, "rust", &apply, Action::Apply).is_err());
        assert!(state.publish(root, "rust", &undo, Action::Resume).is_err());
        assert_eq!(current, read_tree(root, "rust")?);
        if i % 2 == 1 {
            let applied = state.publish(root, "rust", &resume, Action::Resume)?;
            assert_eq!(applied.phase, "applied");
            assert!(
                state
                    .publish(root, "rust", &resume, Action::Resume)
                    .is_err()
            );
            crash(root, "rollback", &undo, point)?;
            assert_eq!(state.load()?.stage, "reverting");
            assert!(
                state
                    .publish(root, "rust", &resume, Action::Resume)
                    .is_err()
            );
        }
        let restored = state.publish(root, "rust", &undo, Action::Rollback)?;
        assert_eq!(restored.phase, "reverted");
        assert_eq!(before, read_tree(root, "rust")?);
        assert!(!state.path.exists());
        assert!(
            !fs::read_dir(root)?
                .flatten()
                .any(|p| p.file_name().to_string_lossy().starts_with(".orange-swap-"))
        );
        println!(
            "PASS crash at {point} resumed={} source_restored=true",
            i % 2 == 1
        );
    }
    Ok(())
}

#[test]
fn external_edits_block_both_recovery_paths() -> Result<()> {
    let (dir, id, _) = setup()?;
    let root = dir.path();
    let s = state(root);
    crash(root, "apply", &id, "exchanged")?;
    let r = s.load()?;
    let undo = r.id(root, true)?;
    let resume = r.resume_id(root, &read_tree(root, "rust")?)?;
    for path in [
        root.join("src/sum.rs"),
        r.flight.as_ref().ok_or("intent")?.dir(root).join("piece"),
    ] {
        let old = fs::read(&path)?;
        fs::write(&path, "external change")?;
        assert!(s.status(root).is_err());
        assert!(s.publish(root, "rust", &resume, Action::Resume).is_err());
        assert!(s.publish(root, "rust", &undo, Action::Rollback).is_err());
        assert_eq!(fs::read_to_string(&path)?, "external change");
        fs::write(&path, old)?;
    }
    s.publish(root, "rust", &undo, Action::Rollback)?;
    Ok(())
}
