//! Resolve a selected test and its transitive, in-package imports.
//! Always traverse from an opened, no-follow repository descriptor.
use super::*;
use rustix::fs::{Mode, OFlags, openat};

fn member(dir: &File, name: &str) -> Result<String> {
    if !scope::supported(name) {
        return Err("invalid workspace path".into());
    }
    let mut names = name.split('/').peekable();
    let mut file = dir.try_clone()?;
    while let Some(part) = names.next() {
        let mut flags = OFlags::CLOEXEC | OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK;
        if names.peek().is_some() {
            flags |= OFlags::DIRECTORY;
        }
        file = File::from(openat(&file, part, flags, Mode::empty())?);
    }
    let meta = file.metadata()?;
    if !meta.is_file()
        || meta.nlink() != 1
        || meta.dev() != dir.metadata()?.dev()
        || meta.len() > scope::INPUT_FILE as u64
    {
        return Err("unsupported workspace input".into());
    }
    let mut text = String::new();
    file.take(scope::INPUT_FILE as u64 + 1)
        .read_to_string(&mut text)?;
    if text.len() != meta.len() as usize || text.contains('\0') {
        return Err("unstable source".into());
    }
    Ok(text)
}
/// A standalone desktop export has no Cargo manifest at its top level.
/// Probe only the two known manifests, using the same no-follow policy as
/// a scoped test. No directory traversal or implicit test selection.
pub(super) fn desktop_layout(root: &Path) -> bool {
    let Ok(dir) = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
        .open(root)
    else {
        return false;
    };
    ["apps/desktop/pubspec.yaml", "apps/desktop/pubspec.lock"]
        .iter()
        .all(|name| member(&dir, name).is_ok_and(|body| !body.trim().is_empty()))
}

pub(super) fn read_inputs(root: &Path, tests: &[String]) -> Result<Files> {
    desk::guard()?;
    let dir = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
        .open(root)?;
    let files = scope::collect(
        tests,
        |name| member(&dir, name),
        || "unsupported Flutter test scope".into(),
    )?;
    desk::guard()?;
    Ok(files)
}

pub(super) fn current(root: &Path, report: &Report) -> Result<Files> {
    if report.version != scope::VERSION {
        return read_tree(root, &report.language);
    }
    let tests = report
        .files
        .keys()
        .filter(|path| scope::test(path))
        .cloned()
        .collect::<Vec<_>>();
    let files = read_inputs(root, &tests)?;
    if !files.keys().eq(report.files.keys()) {
        return Err("stale change".into());
    }
    Ok(files)
}

pub(super) fn verify(report: &Report, files: &Files) -> Result<Outcome> {
    if report.version == scope::VERSION {
        runner::flutter::verify(files)
    } else {
        runner::verify(files, &report.language)
    }
}

fn baseline(files: &Files) -> Result<Report> {
    desk::before_test(files)?;
    let out = runner::flutter::verify(files)?;
    desk::compare_suite(&out)?;
    Ok(Report {
        version: scope::VERSION,
        scoped_suite: Some(coding::suite(&out)?),
        language: "dart".into(),
        phase: "checked".into(),
        files: hashes(files),
        baseline: out,
        verified: None,
        attempts: 0,
        diff: String::new(),
        receipt: None,
        coding: None,
    })
}

pub(super) fn check(root: &Path, tests: &[String]) -> Result<Report> {
    let files = read_inputs(root, tests)?;
    check_pinned(root, &files)
}
pub(super) fn check_pinned(root: &Path, files: &Files) -> Result<Report> {
    let report = baseline(files)?;
    if current(root, &report)? != *files {
        return Err("stale change".into());
    }
    Ok(report)
}

pub(super) fn propose(
    root: &Path,
    state: &changes::State,
    tests: &[String],
    patch: scope::Patch,
) -> Result<Report> {
    let before = read_inputs(root, tests)?;
    if scope::snapshot(&hashes(&before)) != patch.snapshot {
        return Err("stale change".into());
    }
    let after = scope::replace(&before, &patch).ok_or("invalid bounded replacement")?;
    let mut report = baseline(&before)?;
    if report.baseline.success() {
        return Err("provide failing acceptance tests for the requested change first".into());
    }
    let test = verify(&report, &after)?;
    coding::verify_suite(&report, &test)?;
    report.attempts = 1;
    if !test.success() {
        report.phase = "unresolved".into();
        report.baseline.diagnostics = rejection(&patch, &report.baseline, &test)?;
        return Ok(report);
    }
    report.verified = Some(test);
    state.propose(root, &before, &after, &mut report)?;
    Ok(report)
}

// Only the verified suite inventory supplies case identities. Prioritize
// regressions, then use deterministic order for remaining failures. Never
// infer a test name from the untrusted human-readable process output.
fn rejection(patch: &scope::Patch, baseline: &Outcome, test: &Outcome) -> Result<String> {
    use std::collections::BTreeSet;
    let passed: BTreeSet<_> = baseline
        .cases
        .iter()
        .filter(|(_, ok)| *ok)
        .map(|(id, _)| id)
        .collect();
    let mut failures = test
        .cases
        .iter()
        .filter(|(_, ok)| !ok)
        .map(|(id, _)| (!passed.contains(id), digest(id)))
        .collect::<Vec<_>>();
    if failures.is_empty() || failures.len() != test.failed as usize {
        return Err("missing test identity".into());
    }
    failures.sort_unstable();
    let cases = if failures.len() > scope::MAX_TESTS {
        "multiple".into()
    } else {
        failures
            .into_iter()
            .map(|(_, case)| case)
            .collect::<Vec<_>>()
            .join(",")
    };
    let proof = digest(serde_json::to_vec(patch)?);
    let prefix = format!("candidate rejected\norange-test {proof} {cases}\n");
    const DIVIDER: &str = "\noriginal failure\n";
    let limit = ((6000 - prefix.len() - DIVIDER.len()) / 2).min(2850);
    let first = &test.diagnostics[..test.diagnostics.floor_char_boundary(limit)];
    let prior = &baseline.diagnostics[..baseline.diagnostics.floor_char_boundary(limit)];
    Ok(format!("{prefix}{first}{DIVIDER}{prior}"))
}

// The paired process accepts digests, not filesystem paths from a model or
// UI. Only conventional test roots are enumerated, through no-follow FDs.
pub(super) fn test_paths(root: &Path, keys: &[String]) -> Result<Vec<String>> {
    use rustix::fs::{Dir, FileType};
    use std::collections::{BTreeSet, VecDeque};
    if !(1..=scope::MAX_TESTS).contains(&keys.len())
        || keys.iter().any(|key| !orange_protocol::valid_digest(key))
    {
        return Err("invalid test selection".into());
    }
    let mut wanted = keys.iter().map(String::as_str).collect::<BTreeSet<_>>();
    if wanted.len() != keys.len() {
        return Err("duplicate test".into());
    }
    let dir = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
        .open(root)?;
    let mut queue = VecDeque::from([(String::new(), dir)]);
    let mut budget = 10000_usize;
    let mut found = vec![];
    while let Some((path, dir)) = queue.pop_front() {
        for entry in Dir::read_from(&dir)? {
            budget = budget.checked_sub(1).ok_or("test directory limit")?;
            let entry = entry?;
            let Ok(part) = entry.file_name().to_str() else {
                continue;
            };
            if part.starts_with('.') {
                continue;
            }
            let name = format!("{path}{part}");
            if name.len() > 220 {
                continue;
            }
            if entry.file_type() == FileType::RegularFile
                && scope::test(&name)
                && wanted.remove(digest(&name).as_str())
            {
                found.push(name);
                if wanted.is_empty() {
                    found.sort();
                    return Ok(found);
                }
            } else if entry.file_type() == FileType::Directory
                && match path.as_str() {
                    "" => matches!(part, "test" | "apps" | "packages"),
                    "apps/" | "packages/" => true,
                    s if s.starts_with("test/") || s.contains("/test/") => {
                        s.split('/').count() < 12
                    }
                    _ => part == "test",
                }
            {
                if queue.len() > 128 {
                    return Err("test directory limit".into());
                }
                let flags = OFlags::RDONLY
                    | OFlags::NONBLOCK
                    | OFlags::NOFOLLOW
                    | OFlags::DIRECTORY
                    | OFlags::CLOEXEC;
                let child = File::from(openat(&dir, part, flags, Mode::empty())?);
                queue.push_back((name + "/", child));
            }
        }
    }
    Err("test selection changed".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn failed_cases_are_bound_to_the_patch_and_regressions_come_first() {
        let patch = scope::Patch {
            snapshot: "example".into(),
            edits: vec![],
        };
        let outcome = |ok| Outcome {
            passed: u32::from(ok),
            failed: if ok { 1 } else { 2 },
            cases: vec![("first".into(), false), ("new".into(), ok)],
            diagnostics: "orange-test untrusted 中文".repeat(1000),
        };
        let mut next = outcome(false);
        let message = rejection(&patch, &outcome(true), &next).unwrap();
        let proof = digest(serde_json::to_vec(&patch).unwrap());
        assert!(message.starts_with(&format!(
            "candidate rejected\norange-test {proof} {},{}\n",
            digest("new"),
            digest("first")
        )));
        assert!(message.len() <= 6000);
        next.failed = 1;
        assert!(rejection(&patch, &outcome(true), &next).is_err());
    }
    #[test]
    fn test_lookup_and_reads_refuse_linked_inputs() -> Result<()> {
        let tmp = tempfile::tempdir_in("/private/tmp")?;
        let root = tmp.path();
        let test = "test/a_test.dart";
        fs::create_dir(root.join("test"))?;
        fs::write(root.join("pubspec.yaml"), "name: app")?;
        fs::write(root.join("pubspec.lock"), "lock")?;
        fs::write(root.join(test), "import '../lib/file.dart';")?;
        fs::create_dir(root.join("actual"))?;
        fs::write(root.join("actual/file.dart"), "const value=1;")?;
        std::os::unix::fs::symlink(root.join("actual"), root.join("lib"))?;
        assert_eq!(test_paths(root, &[digest(test)])?, vec![test]);
        assert!(test_paths(root, &[digest("../test/a_test.dart")]).is_err());
        assert!(read_inputs(root, &[test.into()]).is_err());
        Ok(())
    }
    #[test]
    fn bounded_replacement_only_targets_a_unique_source_fragment() {
        let files = Files::from([
            (
                "lib/target.dart".into(),
                "import 'dart:math';\nint value() => 12 + 12;".into(),
            ),
            ("test/a_test.dart".into(), "test 12".into()),
            ("lib/src/rust/api/host.dart".into(), "generated".into()),
        ]);
        let replace = |path: &str, old: &str, new: &str| {
            scope::replace(
                &files,
                &scope::Patch {
                    snapshot: scope::snapshot(&hashes(&files)),
                    edits: vec![scope::Replacement {
                        key: digest(path),
                        before: old.into(),
                        after: new.into(),
                    }],
                },
            )
        };
        assert!(replace("lib/target.dart", "12 + 12", "12 + 14").is_some());
        for (path, old) in [
            ("lib/target.dart", "12"),
            ("lib/target.dart", "dart:math"),
            ("test/a_test.dart", "test"),
            ("lib/src/rust/api/host.dart", "generated"),
            ("lib/not_listed.dart", "x"),
        ] {
            assert!(replace(path, old, "changed").is_none());
        }
    }
}
