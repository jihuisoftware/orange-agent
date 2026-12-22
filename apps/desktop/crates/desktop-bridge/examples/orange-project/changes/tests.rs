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
        scoped_suite: None,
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

#[test]
fn workspace_interruption_binds_the_other_package_and_lock() -> Result<()> {
    let dir = tempfile::Builder::new()
        .prefix("oa-publication-")
        .tempdir_in("/private/tmp")?;
    let root = dir.path();
    let mut files=Files::from([
        ("Cargo.toml".into(),"[workspace]\nmembers=['units/*']\nresolver='2'\n".into()),
        ("Cargo.lock".into(),"version=4\n[[package]]\nname='a'\nversion='0.1.0'\n[[package]]\nname='b'\nversion='0.1.0'\ndependencies=['a']\n".into())
    ]);
    for pkg in ["a", "b"] {
        let dependency = if pkg == "b" {
            "[dependencies]\na={path='../a'}\n"
        } else {
            ""
        };
        files.insert(
            format!("units/{pkg}/Cargo.toml"),
            format!("[package]\nname='{pkg}'\nversion='0.1.0'\nedition='2024'\n{dependency}"),
        );
        files.insert(
            format!("units/{pkg}/src/lib.rs"),
            "pub fn add(x:u32)->u32 {x - 1}".into(),
        );
        files.insert(
            format!("units/{pkg}/tests/test.rs"),
            format!("#[test] fn check(){{assert_eq!({pkg}::add(2),3);}}"),
        );
    }
    materialize(root, &files)?;
    let before = read_tree(root, "rust")?;
    let mut after = before.clone();
    for pkg in ["a", "b"] {
        let key = format!("units/{pkg}/src/lib.rs");
        after.insert(key.clone(), before[&key].replace(" - ", " + "));
    }
    let baseline = runner::verify(&before, "rust")?;
    let verified = runner::verify(&after, "rust")?;
    assert_eq!(baseline.failed, 2);
    assert_eq!(verified.passed, 2);
    assert_eq!(coding::suite(&baseline)?, coding::suite(&verified)?);
    let mut proposal = Report {
        scoped_suite: None,
        version: 1,
        language: "rust".into(),
        phase: "checked".into(),
        files: hashes(&before),
        baseline,
        verified: Some(verified),
        attempts: 2,
        coding: None,
        diff: String::new(),
        receipt: None,
    };
    let s = state(root);
    s.propose(root, &before, &after, &mut proposal)?;
    crash(
        root,
        "apply",
        &proposal.receipt.ok_or("missing token")?,
        "between",
    )?;
    let record = s.load()?;
    let partial = read_tree(root, "rust")?;
    assert_eq!(partial.iter().filter(|(p, b)| before[*p] != **b).count(), 1);
    let resume = record.resume_id(root, &partial)?;
    let undo = record.id(root, true)?;
    for path in ["Cargo.lock", "units/b/Cargo.toml", "units/a/tests/test.rs"] {
        fs::write(root.join(path), format!("{}\n", before[path]))?;
        assert!(s.publish(root, "rust", &resume, Action::Resume).is_err());
        assert!(s.publish(root, "rust", &undo, Action::Rollback).is_err());
        fs::write(root.join(path), &before[path])?;
        assert_eq!(read_tree(root, "rust")?, partial);
    }
    assert_eq!(
        s.publish(root, "rust", &resume, Action::Resume)?.phase,
        "applied"
    );
    assert_eq!(read_tree(root, "rust")?, after);
    crash(root, "rollback", &undo, "between")?;
    assert_eq!(
        s.publish(root, "rust", &undo, Action::Rollback)?.phase,
        "reverted"
    );
    assert_eq!(read_tree(root, "rust")?, before);
    assert!(!s.path.exists());
    println!("PASS workspace interrupted twice, drift refused and both packages restored");
    Ok(())
}

fn prepared_creation() -> Result<(tempfile::TempDir, String, Files)> {
    let dir = tempfile::Builder::new()
        .prefix("oa-publication-")
        .tempdir_in("/private/tmp")?;
    let root = dir.path();
    let mut before=Files::from([
      ("Cargo.toml".into(),"[package]\nname='tools'\nversion='0.1.0'\nedition='2024'\n".into()),
      ("Cargo.lock".into(),"version=4\n[[package]]\nname='tools'\nversion='0.1.0'\n".into()),
      ("src/lib.rs".into(),"pub fn prior(x:i32)->i32 {x-1}\n".into()),
      ("tests/jobs.rs".into(),"#[test] fn all(){ assert_eq!(tools::alpha::triple(4),12); assert_eq!(tools::beta::twice(5),10); assert_eq!(tools::prior(3),4); }\n".into()),
    ]);
    materialize(root, &before)?;
    let mut next = before.clone();
    next.insert(
        "src/alpha.rs".into(),
        "pub fn triple(x:i32)->i32 {x*3}\n".into(),
    );
    next.insert(
        "src/beta.rs".into(),
        "pub fn twice(x:i32)->i32 {x*2}\n".into(),
    );
    next.insert(
        "src/lib.rs".into(),
        "pub fn prior(x:i32)->i32 {x+1}\npub mod alpha;\npub mod beta;\n".into(),
    );
    let (baseline, faults) = runner::compiler::inspect(&before, "rust")?;
    assert!(!faults.is_empty());
    let verified = runner::verify(&next, "rust")?;
    assert!(verified.success());
    let created = ["src/alpha.rs", "src/beta.rs"]
        .into_iter()
        .map(|p| (p.to_string(), digest(&next[p])))
        .collect();
    let steps = [
        ("src/alpha.rs", "triple", "create", "generated"),
        ("src/beta.rs", "twice", "create", "compiled"),
        ("src/lib.rs", "prior", "model", "verified"),
    ]
    .into_iter()
    .map(|(path, symbol, method, state)| Trial {
        method: method.into(),
        path: path.into(),
        symbol: symbol.into(),
        state: state.into(),
        passed: if state == "verified" { Some(1) } else { None },
    })
    .collect();
    let trace = Coding {
        goal: "new source test".into(),
        model_sha256: digest("testing"),
        suite_sha256: coding::suite(&verified)?,
        steps,
        created,
    };
    let mut report = Report {
        scoped_suite: None,
        version: 4,
        language: "rust".into(),
        phase: "checked".into(),
        files: hashes(&before),
        baseline,
        verified: Some(verified),
        attempts: 3,
        diff: String::new(),
        receipt: None,
        coding: Some(trace),
    };
    state(root).propose(root, &before, &next, &mut report)?;
    assert!(report.valid());
    let mut altered = report.clone();
    altered.diff = altered.diff.replace("x*3", "x*9");
    assert!(!altered.valid());
    let mut hidden = report.clone();
    hidden
        .files
        .insert("src/alpha.rs".into(), digest(&next["src/alpha.rs"]));
    assert!(!hidden.valid());
    Ok((
        dir,
        report.receipt.ok_or("proposal missing")?,
        std::mem::take(&mut before),
    ))
}

#[test]
fn create_recovery() -> Result<()> {
    for point in [
        "create-intent",
        "create-partial",
        "create-prepared",
        "create-moved",
        "create-synced",
        "create-cleanup",
        "create-retired",
        "create-between",
    ] {
        let (dir, id, before) = prepared_creation()?;
        let root = dir.path();
        let s = state(root);
        crash(root, "apply", &id, point)?;
        s.status(root)?;
        let record = s.load()?;
        let undo = record.id(root, true)?;
        let resume = record.resume_id(root, &read_tree(root, "rust")?)?;
        assert!(s.publish(root, "rust", &id, Action::Apply).is_err());
        let after = s.publish(root, "rust", &resume, Action::Resume)?;
        assert_eq!(after.phase, "applied");
        assert!(after.valid());
        assert!(root.join("src/alpha.rs").is_file() && root.join("src/beta.rs").is_file());
        assert!(s.publish(root, "rust", &resume, Action::Resume).is_err());
        if point != "create-partial" {
            crash(root, "rollback", &undo, point)?;
            s.status(root)?;
            assert!(s.publish(root, "rust", &resume, Action::Resume).is_err());
        }
        let report = s.publish(root, "rust", &undo, Action::Rollback)?;
        assert!(report.valid());
        assert_eq!(read_tree(root, "rust")?, before);
        assert!(!s.path.exists());
        assert!(
            !fs::read_dir(root)?
                .flatten()
                .any(|p| p.file_name().to_string_lossy().starts_with(".orange-swap-"))
        );
        println!("CREATE_RECOVERY {point} restored=true");
    }
    Ok(())
}
#[test]
fn refuse_collisions_before_publish_and_same_bytes_afterwards() -> Result<()> {
    let (dir, id, before) = prepared_creation()?;
    let root = dir.path();
    let s = state(root);
    let file = root.join("src/alpha.rs");
    let exact = s.load()?.after["src/alpha.rs"].clone();
    fs::write(&file, &exact)?;
    assert!(s.publish(root, "rust", &id, Action::Apply).is_err());
    assert_eq!(fs::read_to_string(&file)?, exact);
    fs::remove_file(&file)?;
    std::os::unix::fs::symlink("../Cargo.toml", &file)?;
    assert!(s.publish(root, "rust", &id, Action::Apply).is_err());
    fs::remove_file(&file)?;
    fs::rename(root.join("src"), root.join("old_src"))?;
    fs::create_dir(root.join("src"))?;
    fs::write(root.join("src/lib.rs"), &before["src/lib.rs"])?;
    assert!(s.publish(root, "rust", &id, Action::Apply).is_err());
    fs::rename(root.join("src"), root.join("replacement"))?;
    fs::rename(root.join("old_src"), root.join("src"))?;
    let applied = s.publish(root, "rust", &id, Action::Apply)?;
    let undo = applied.receipt.ok_or("no undo")?;
    fs::rename(&file, root.join("held"))?;
    fs::write(&file, &exact)?;
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600))?;
    let now = read_tree(root, "rust")?;
    assert!(s.publish(root, "rust", &undo, Action::Rollback).is_err());
    assert_eq!(read_tree(root, "rust")?, now);
    fs::rename(root.join("held"), &file)?;
    s.publish(root, "rust", &undo, Action::Rollback)?;
    assert_eq!(read_tree(root, "rust")?, before);
    Ok(())
}
