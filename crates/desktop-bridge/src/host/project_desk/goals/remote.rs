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

// The VM's Cargo output can omit a package prefix. Never guess which package
// owns a duplicated relative target. A count alone cannot establish equality.
fn suite(log: &str, files: &[crate::api::owned_node::VirtualInput]) -> Option<String> {
    let mut names = BTreeSet::new();
    let mut selected = None;
    for line in log.lines() {
        if let Some(header) = line.trim_start().strip_prefix("Running ") {
            if selected.is_some() {
                return None;
            }
            let (target, exe) = header.rsplit_once(" (")?;
            if !exe.ends_with(')') {
                return None;
            }
            let (kind, path) = target
                .strip_prefix("unittests ")
                .map_or(("", target), |p| ("unittests ", p));
            let path = path.strip_prefix("/project/").unwrap_or(path);
            let mut roots = files.iter().filter(|f| {
                f.path == path || f.path.strip_suffix(path).is_some_and(|p| p.ends_with('/'))
            });
            let file = roots.next()?;
            if roots.next().is_some() || !file.path.ends_with(".rs") {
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
    if selected.is_some() || names.is_empty() {
        return None;
    }
    hash(&names).ok()
}
fn verdict(
    r: &CargoReport,
    files: &[crate::api::owned_node::VirtualInput],
    expected: &str,
    count: u32,
) -> &'static str {
    if r.verdict != "passed" || r.failed != 0 || r.ignored != 0 {
        return "failed";
    }
    if r.passed == count && suite(&r.log, files).as_deref() == Some(expected) {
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
    fn identical_totals_do_not_identify_a_suite() {
        let log = "     Running unittests src/lib.rs (/work/out/demo)\nrunning 0 tests\ntest result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;\n     Running tests/a.rs (/work/out/a)\nrunning 1 test\ntest example ... ok\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;\n";
        let f = vec![input("src/lib.rs"), input("tests/a.rs")];
        let expected = hash(&vec!["tests/a.rs::example"]).expect("suite");
        let report = CargoReport::from_guest(0, 0, log.into()).expect("report");
        assert_eq!(verdict(&report, &f, &expected, 1), "matched");
        assert_eq!(verdict(&report, &f, &expected, 2), "mismatch");
        let renamed =
            CargoReport::from_guest(0, 0, log.replace("example", "other")).expect("renamed");
        assert_eq!(verdict(&renamed, &f, &expected, 1), "mismatch");
        let mut duplicates = f;
        duplicates.push(input("crates/nested/tests/a.rs"));
        assert_eq!(verdict(&report, &duplicates, &expected, 1), "mismatch");
        assert!(suite(&log.replace("tests/a.rs", "../tests/a.rs"), &duplicates).is_none());
        let failed = CargoReport::from_guest(101, -1, "compile error".into()).expect("compile");
        assert_eq!(verdict(&failed, &duplicates, &expected, 1), "failed");
    }
}
