//! Bind one separately approved Cargo run to a published, verified goal.
//! Source, credentials and remote test logs stay out of the goal database.
use super::*;
use crate::api::{checks::GoalRemoteView, owned_node::VirtualProject};
use crate::host::owned_node::workspace_wire::{CARGO_PIN, CargoReport, Workspace};
use std::collections::{BTreeMap, BTreeSet};

pub(super) fn status(conn: &Connection, goal: &Goal) -> Result<Option<GoalRemoteView>> {
    let Some(id) = &goal.remote_id else {
        return Ok(None);
    };
    let now = runs::now()?;
    let row=conn.query_row("SELECT v.peer,p.device,v.state,v.proof,l.verdict,l.sha,l.expires
        FROM virtual_projects v JOIN virtual_goal_links l ON v.id=l.id JOIN owned_peers p ON v.peer=p.peer
        WHERE v.id=?1 AND l.goal=?2 AND v.workspace=?3 AND v.permission=?4 AND p.state='ready'",
        params![id,goal.id,goal.workspace,goal.version],|r|{
            let mut state:String=r.get(2)?;
            if state=="completed" && r.get::<_,Option<i64>>(6)?.is_none_or(|v|v<=now){state="expired".into()}
            let complete=state=="completed";
            Ok(GoalRemoteView{id:id.clone(),peer:r.get(0)?,device:r.get(1)?,state,fingerprint:r.get(3)?,
                verdict:if complete{r.get(4)?}else{None},result_sha256:if complete{r.get(5)?}else{None}})
        }).optional().map_err(storage)?;
    Ok(Some(row.unwrap_or_else(|| GoalRemoteView {
        id: String::new(),
        peer: String::new(),
        device: String::new(),
        state: "unavailable".into(),
        fingerprint: String::new(),
        verdict: None,
        result_sha256: None,
    })))
}
pub(super) fn accept(conn: &Connection, goal: &Goal) -> Result<()> {
    if goal.linux_required && goal.remote_id.is_none() {
        return Err(failure("PROJECT_GOAL_REMOTE_REQUIRED"));
    }
    if let Some(v) = status(conn, goal)?
        && (v.state != "completed"
            || v.verdict.as_deref() != Some("matched")
            || !v.result_sha256.as_deref().is_some_and(valid_digest))
    {
        return Err(failure("PROJECT_GOAL_REMOTE_REQUIRED"));
    }
    Ok(())
}
fn matches_goal(g: &Goal, w: &Workspace) -> Result<()> {
    let files: BTreeMap<_, _> = w.items().map(|f| (&f.name, &f.sha256)).collect();
    if !w.valid()
        || !w.cargo()
        || w.vm_pin() != Some(CARGO_PIN)
        || g.language != "rust"
        || g.paused
        || g.pending.is_some()
        || !matches!(g.stage.as_str(), "verified" | "accepted")
        || g.published.as_ref() != Some(&hash(&files)?)
        || g.suite.is_none()
        || g.verified == 0
    {
        return Err(changed());
    }
    Ok(())
}
pub(crate) fn preview(
    conn: &Connection,
    s: &HostWorkspaceRef,
    access: &WorkspaceGrant,
    w: &Workspace,
    revision: &str,
) -> Result<()> {
    let g = read(conn, s, access)?.ok_or_else(changed)?;
    if g.revision != revision
        || g.stage != "verified"
        || status(conn, &g)?
            .is_some_and(|v| !matches!(v.state.as_str(), "deleted" | "expired" | "unavailable"))
    {
        return Err(changed());
    }
    matches_goal(&g, w)
}
/// Run inside the virtual-project INSERT transaction, before network activity.
pub(crate) fn bind(
    conn: &Connection,
    s: &HostWorkspaceRef,
    access: &WorkspaceGrant,
    w: &Workspace,
    revision: &str,
) -> Result<()> {
    preview(conn, s, access, w, revision)?;
    let mut g = read(conn, s, access)?.ok_or_else(changed)?;
    conn.execute(
        "INSERT INTO virtual_goal_links(id,goal) VALUES(?1,?2)",
        params![w.id, g.id],
    )
    .map_err(storage)?;
    g.remote_id = Some(w.id.clone());
    g.save(conn, false)
}
fn owner(conn: &Connection, id: &str) -> Result<Option<String>> {
    conn.query_row(
        "SELECT goal FROM virtual_goal_links WHERE id=?1",
        [id],
        |r| r.get(0),
    )
    .optional()
    .map_err(storage)
}
pub(crate) fn guard(
    conn: &Connection,
    s: &HostWorkspaceRef,
    access: &WorkspaceGrant,
    w: &Workspace,
) -> Result<()> {
    if let Some(id) = owner(conn, &w.id)? {
        let g = read(conn, s, access)?.ok_or_else(changed)?;
        if g.id != id || g.remote_id.as_ref() != Some(&w.id) {
            return Err(changed());
        }
        matches_goal(&g, w)?;
    }
    Ok(())
}

type Manifests = BTreeMap<String, String>;

// Check each guest test executable against the hash-checked source snapshot.
// A package may expose both lib.rs and main.rs with the same crate name.
fn unit_targets(
    manifests: &Manifests,
    files: &[crate::api::owned_node::VirtualInput],
) -> Option<BTreeMap<String, String>> {
    let mut names = BTreeMap::new();
    for (path, body) in manifests {
        let prefix = path.strip_suffix("Cargo.toml")?;
        let manifest = body.parse::<toml::Table>().ok()?;
        let Some(package) = manifest.get("package") else {
            continue;
        };
        let name = match manifest.get("lib").and_then(|lib| lib.get("name")) {
            Some(value) => value.as_str()?.to_owned(),
            None => package.get("name")?.as_str()?.replace('-', "_"),
        };
        let mut found = false;
        for (entry, stem) in [
            ("lib.rs", name),
            ("main.rs", package.get("name")?.as_str()?.replace('-', "_")),
        ] {
            let path = format!("{prefix}src/{entry}");
            if files.iter().any(|f| f.path == path) {
                if stem.is_empty()
                    || !stem.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
                    || names.insert(format!("{entry}:{stem}"), path).is_some()
                {
                    return None;
                }
                found = true;
            }
        }
        if !found {
            return None;
        }
    }
    Some(names)
}

fn suite(
    log: &str,
    files: &[crate::api::owned_node::VirtualInput],
    manifests: &Manifests,
) -> Option<String> {
    let libraries = unit_targets(manifests, files)?;
    let mut seen_executables = BTreeSet::new();
    let mut seen_targets = BTreeSet::new();
    let mut names = BTreeSet::new();
    let mut selected = None;
    for line in log.lines() {
        if let Some(header) = line.trim_start().strip_prefix("Running ") {
            if selected.is_some() {
                return None;
            }
            let (target, exe) = header.rsplit_once(" (")?;
            let executable = exe.strip_suffix(')')?;
            let (kind, path) = target
                .strip_prefix("unittests ")
                .map_or(("", target), |p| ("unittests ", p));
            let absolute = path.starts_with("/project/");
            let path = path.strip_prefix("/project/").unwrap_or(path);
            if kind.is_empty() && !(path.starts_with("tests/") || path.contains("/tests/")) {
                return None;
            }
            let library = if (!kind.is_empty() || absolute) && !libraries.is_empty() {
                let artifact = executable
                    .strip_prefix("/work/")
                    .unwrap_or(executable)
                    .strip_prefix("out/x86_64-unknown-linux-musl/debug/deps/")?;
                let (name, suffix) = artifact.rsplit_once('-')?;
                if !seen_executables.insert(artifact)
                    || suffix.len() != 16
                    || !suffix
                        .bytes()
                        .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
                {
                    return None;
                }
                if !kind.is_empty() {
                    let entry = path.rsplit('/').next()?;
                    Some(libraries.get(&format!("{entry}:{}", name.replace('-', "_")))?)
                } else {
                    let rest = path
                        .strip_prefix("tests/")
                        .or_else(|| path.split_once("/tests/").map(|(_, r)| r))?;
                    let expected = rest
                        .strip_suffix("/main.rs")
                        .or_else(|| rest.strip_suffix(".rs"))?;
                    if expected.contains('/')
                        || (expected != name && expected.replace('-', "_") != name)
                    {
                        return None;
                    }
                    None
                }
            } else {
                None
            };
            let mut roots = files.iter().filter(|f| {
                library.is_none_or(|p| p == &f.path)
                    && (f.path == path
                        || (!absolute
                            && f.path.strip_suffix(path).is_some_and(|p| p.ends_with('/'))))
            });
            let file = roots.next()?;
            if roots.next().is_some()
                || !file.path.ends_with(".rs")
                || !seen_targets.insert(&file.path)
            {
                return None;
            }
            selected = Some(format!("{kind}{}", file.path));
        } else if line.starts_with("test result: ") {
            selected.take()?;
        } else if let Some((name, outcome)) = line
            .strip_prefix("test ")
            .and_then(|v| v.rsplit_once(" ... "))
            && (outcome != "ok"
                || name.is_empty()
                || !names.insert(format!("{}::{name}", selected.as_ref()?)))
        {
            return None;
        }
    }
    if selected.is_some()
        || names.is_empty()
        || !libraries.values().all(|path| seen_targets.contains(path))
    {
        return None;
    }
    hash(&names).ok()
}
fn verdict(
    r: &CargoReport,
    files: &[crate::api::owned_node::VirtualInput],
    manifests: &Manifests,
    expected: &str,
    count: u32,
) -> &'static str {
    if r.verdict != "passed" || r.failed != 0 || r.ignored != 0 {
        return "failed";
    }
    if r.passed == count && suite(&r.log, files, manifests).as_deref() == Some(expected) {
        "matched"
    } else {
        "mismatch"
    }
}
/// Only a verified node reply may supply evidence. Pin the first result so a
/// later response cannot silently replace failed tests with a different result.
pub(crate) fn record(
    conn: &Connection,
    s: &HostWorkspaceRef,
    access: &WorkspaceGrant,
    v: &VirtualProject,
    manifests: &Manifests,
) -> Result<()> {
    let Some(id) = owner(conn, &v.id)? else {
        return Ok(());
    };
    let g = read(conn, s, access)?.ok_or_else(changed)?;
    if g.id != id
        || g.remote_id.as_ref() != Some(&v.id)
        || g.pending.is_some()
        || g.paused
        || !matches!(g.stage.as_str(), "verified" | "accepted")
        || v.vm_sha256.as_deref() != Some(CARGO_PIN)
        || g.published.as_ref()
            != Some(&hash(
                &v.files
                    .iter()
                    .map(|f| (&f.path, &f.sha256))
                    .collect::<BTreeMap<_, _>>(),
            )?)
    {
        return Err(changed());
    }
    if v.state == "completed" {
        let body = v.result.as_ref().ok_or_else(changed)?;
        let r: CargoReport = serde_json::from_str(body).map_err(storage)?;
        let sha = digest(body);
        let expires = v
            .expiry
            .as_ref()
            .and_then(|n| n.parse::<i64>().ok())
            .ok_or_else(changed)?;
        let outcome = verdict(
            &r,
            &v.files,
            manifests,
            g.suite.as_deref().ok_or_else(changed)?,
            g.verified,
        );
        if expires<=runs::now()? || v.result_sha256.as_ref()!=Some(&sha) || conn.execute(
            "UPDATE virtual_goal_links SET verdict=?1,sha=?2,expires=?3 WHERE id=?4 AND goal=?5 AND
             (sha IS NULL OR (sha=?2 AND verdict=?1 AND expires=?3))",params![outcome,sha,expires,v.id,g.id]).map_err(storage)?!=1{
            return Err(changed())
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::owned_node::VirtualInput;
    fn input(name: &str) -> VirtualInput {
        VirtualInput {
            path: name.into(),
            bytes: 50,
            sha256: digest(name),
        }
    }
    #[test]
    fn executable_and_library_accept_only_distinct_canonical_integration_artifacts() {
        let files = vec![
            input("a/src/main.rs"),
            input("a/src/lib.rs"),
            input("b/src/lib.rs"),
            input("a/tests/rules.rs"),
            input("b/tests/rules.rs"),
        ];
        let manifests = Manifests::from([
            ("a/Cargo.toml".into(), "[package]\nname='alpha-app'".into()),
            ("b/Cargo.toml".into(), "[package]\nname='beta'".into()),
        ]);
        let mut log = String::new();
        let mut expected = BTreeSet::new();
        for (index, (source, exe)) in [
            ("a/src/main.rs", "alpha_app"),
            ("a/src/lib.rs", "alpha_app"),
            ("b/src/lib.rs", "beta"),
            ("a/tests/rules.rs", "rules"),
            ("b/tests/rules.rs", "rules"),
        ]
        .into_iter()
        .enumerate()
        {
            let kind = if source.contains("/src/") {
                "unittests "
            } else {
                ""
            };
            log.push_str(&format!("Running {kind}/project/{source} (out/x86_64-unknown-linux-musl/debug/deps/{exe}-{index:016x})\ntest shared ... ok\ntest result: ok\n"));
            expected.insert(format!("{kind}{source}::shared"));
        }
        assert_eq!(
            suite(&log, &files, &manifests),
            Some(hash(&expected).expect("digest"))
        );
        for bad in [
            log.replace("rules-", "wrong-"),
            log.replace("/project/b/tests/", "tests/"),
            log.replace("0000000000000004", "0000000000000003"),
            log.replace("a/src/main.rs", "a/src/lib.rs"),
        ] {
            assert!(suite(&bad, &files, &manifests).is_none());
        }
    }
    #[test]
    fn workspace_library_identity_requires_unique_manifest_and_executable() {
        let files = vec![input("one/src/lib.rs"), input("two/src/lib.rs")];
        let mut manifests = Manifests::from([
            ("Cargo.toml".into(), "[workspace]".into()),
            (
                "one/Cargo.toml".into(),
                "[package]\nname='first-lib'".into(),
            ),
            (
                "two/Cargo.toml".into(),
                "[package]\nname='second'\n[lib]\nname='renamed'".into(),
            ),
        ]);
        let unit = |name: &str| {
            format!(
                " Running unittests src/lib.rs (out/x86_64-unknown-linux-musl/debug/deps/{name}-0123456789abcdef)\nrunning 1 test\ntest tests::same ... ok\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;\n"
            )
        };
        let log = unit("renamed") + &unit("first_lib");
        let expected = hash(&vec![
            "unittests one/src/lib.rs::tests::same",
            "unittests two/src/lib.rs::tests::same",
        ])
        .expect("suite");
        assert_eq!(suite(&log, &files, &manifests), Some(expected));
        for bad in [
            unit("renamed"),
            log.replace("first_lib", "renamed"),
            log.replace("renamed", "second"),
            log.replace("0123456789abcdef", "0123456789abcdeg"),
            log.replace("deps/", "deps/../"),
            log.replace("unittests ", ""),
            log.replace("src/lib.rs", "two/src/lib.rs"),
        ] {
            assert!(suite(&bad, &files, &manifests).is_none());
        }
        assert!(suite(&log, &files, &Manifests::new()).is_none());
        manifests.insert(
            "two/Cargo.toml".into(),
            "[package]\nname='first_lib'".into(),
        );
        assert!(suite(&log, &files, &manifests).is_none());
    }
    #[test]
    fn identical_totals_do_not_identify_a_suite() {
        let log = "     Running unittests src/lib.rs (/work/out/demo)\nrunning 0 tests\ntest result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;\n     Running tests/a.rs (/work/out/a)\nrunning 1 test\ntest example ... ok\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;\n";
        let f = vec![input("src/lib.rs"), input("tests/a.rs")];
        let no_metadata = Manifests::new();
        let expected = hash(&vec!["tests/a.rs::example"]).expect("suite");
        let report = CargoReport::from_guest(0, 0, log.into()).expect("report");
        assert_eq!(verdict(&report, &f, &no_metadata, &expected, 1), "matched");
        assert_eq!(verdict(&report, &f, &no_metadata, &expected, 2), "mismatch");
        let renamed =
            CargoReport::from_guest(0, 0, log.replace("example", "other")).expect("renamed");
        assert_eq!(
            verdict(&renamed, &f, &no_metadata, &expected, 1),
            "mismatch"
        );
        let mut duplicates = f;
        duplicates.push(input("crates/nested/tests/a.rs"));
        assert_eq!(
            verdict(&report, &duplicates, &no_metadata, &expected, 1),
            "mismatch"
        );
        assert!(
            suite(
                &log.replace("tests/a.rs", "../tests/a.rs"),
                &duplicates,
                &no_metadata
            )
            .is_none()
        );
        let failed = CargoReport::from_guest(101, -1, "compile error".into()).expect("compile");
        assert_eq!(
            verdict(&failed, &duplicates, &no_metadata, &expected, 1),
            "failed"
        );
    }
}
