//! Only opaque test IDs and outcomes survive the connection. The recipe,
//! MCP text, edits, case labels and runner diagnostics stay out of the ledger.
use super::*;
use crate::api::{checks::ProjectCaseResult, studio::StudioToolScope};
use project_wire::CaseDelta;

pub(in crate::host::project_desk) const TRIALS: u32 = project_wire::RETEST_LIMIT;
const _: () = assert!(TRIALS * BUDGET <= orange_agent_runtime::engine::diagnosis::MAX_TRIALS);

fn exact(rows: &[CaseDelta], report: &Report) -> bool {
    if rows.len() > project_wire::MAX_CASE_HINTS
        || rows.len()
            != report
                .baseline
                .passed
                .saturating_add(report.baseline.failed) as usize
        || rows.iter().filter(|v| !v.before).count() != report.baseline.failed as usize
    {
        return false;
    }
    let mut ids = BTreeSet::new();
    rows.iter()
        .all(|row| orange_protocol::valid_digest(&row.id) && ids.insert(&row.id))
}

pub(in crate::host::project_desk) fn validate(
    req: &Request,
    report: &Report,
    rows: &[CaseDelta],
) -> Result<()> {
    if rows.is_empty() {
        return Ok(());
    }
    if !matches!(
        req,
        Request::Repair {
            guided: true,
            edits: Some(_),
            ..
        }
    ) || !exact(rows, report)
        || report.version != project_schema::SOURCE_REPORT
        || !matches!(report.phase.as_str(), "proposed" | "unresolved")
        || (report.phase == "proposed") != rows.iter().all(|row| row.after)
        || (report.phase == "unresolved" && !matches_baseline(report, rows))
    {
        return Err(stale());
    }
    Ok(())
}

pub(super) fn matches_baseline(report: &Report, rows: &[CaseDelta]) -> bool {
    if rows.is_empty() {
        return true;
    }
    exact(rows, report)
        && report.baseline.cases.len() == rows.len()
        && rows.iter().all(|row| {
            report
                .baseline
                .cases
                .iter()
                .any(|(id, ok)| id == &row.id && *ok == row.before)
        })
}

pub(in crate::host::project_desk) fn display(
    rt: &Runtime,
    grant: &WorkspaceGrant,
    report: &Report,
    rows: Vec<CaseDelta>,
) -> Result<Option<Vec<ProjectCaseResult>>> {
    if rows.is_empty() {
        return Ok(None);
    }
    let files = inputs(rt, grant, report)?;
    let labels = source::labels(&files, &report.language);
    if grant.is_revoked() {
        return Err(stale());
    }
    Ok(Some(
        rows.into_iter()
            .map(|row| {
                let label = labels
                    .get(&row.id)
                    .cloned()
                    .unwrap_or_else(|| format!("用例 {}", &row.id[..12]));
                ProjectCaseResult {
                    id: row.id,
                    label,
                    before: row.before,
                    after: row.after,
                }
            })
            .collect(),
    ))
}

pub(super) fn origin(h: &Host, c: &Connection, q: &Query) -> Result<StudioToolScope> {
    let desk = h.project_desk.as_ref().ok_or_else(stale)?;
    if let Some(origin) = &desk.origin {
        if origin.project_id != q.project {
            return Err(stale());
        }
        studio::delivery::repair_scope(h, c, origin, &q.scope.workspace_id)?;
        return Ok(origin.clone());
    }
    let project_revision = c
        .query_row(
            "SELECT revision FROM studio_projects_v1 WHERE id=? AND workspace=? AND version=?",
            params![q.project, q.scope.workspace_id, q.scope.permission_version],
            |r| r.get(0),
        )
        .map_err(storage)?;
    Ok(StudioToolScope {
        project_id: q.project.clone(),
        project_revision,
        session_id: None,
        session_revision: None,
    })
}

pub(super) fn tag(origin: &StudioToolScope) -> Result<String> {
    Ok(digest(serde_json::to_vec(origin).map_err(storage)?))
}

pub(super) fn prior(
    c: &Connection,
    run: &str,
    peer: &str,
    report: &Report,
    origin: &str,
) -> Result<Vec<CaseDelta>> {
    let data:Option<String>=c.query_row(
        "SELECT r.lines FROM project_repairs_v1 r JOIN owned_peers p ON r.peer=p.peer
         JOIN owned_tasks t ON t.peer=r.peer AND t.id=r.task AND t.approval=r.approval
         WHERE r.run=? AND r.peer=? AND p.state='ready' AND r.phase='claimed' AND t.phase='completed'",
        params![run,peer],|row|row.get(0)
    ).optional().map_err(storage)?;
    let Some(data) = data else { return Ok(vec![]) };
    if let ApprovedLines::Retested { changes, scope } =
        serde_json::from_str(&data).map_err(storage)?
        && scope == origin
        && matches_baseline(report, &changes)
        && changes.iter().any(|v| !v.after)
    {
        return Ok(changes);
    }
    Ok(vec![])
}

pub(super) struct Round {
    reservation: studio::work::Retest,
    run: String,
    task: String,
    scope: String,
}

impl Round {
    pub(super) fn start(
        h: &Host,
        c: &Connection,
        q: &Query,
        run: &str,
        task: &str,
        edits: &str,
        expected: &str,
    ) -> Result<Self> {
        let origin = origin(h, c, q)?;
        let scope = tag(&origin)?;
        if scope != expected {
            return Err(stale());
        }
        let input = digest(
            serde_json::to_vec(&(run, task, &q.reviewed, digest(edits), TRIALS))
                .map_err(storage)?,
        );
        let reservation = studio::work::Retest::start(h, c, origin, input)?;
        ensure_one(c.execute(
            "UPDATE project_repairs_v1 SET lines='{\"pending_trial\":true}' WHERE run=? AND task=? AND phase='claimed'",
            params![run,task]).map_err(storage)?)?;
        Ok(Self {
            reservation,
            run: run.into(),
            task: task.into(),
            scope,
        })
    }

    pub(super) async fn finish(
        self,
        handle: String,
        view: ProjectReportView,
    ) -> Result<ProjectReportView> {
        crate::actor::call(handle.clone(), move |registry, _| {
            let h = registry.current(&handle)?;
            let mut c = personal_jobs::open(&h.root)?;
            let tx = c.transaction().map_err(storage)?;
            let changes = view
                .case_results
                .iter()
                .flatten()
                .map(|v| CaseDelta {
                    id: v.id.clone(),
                    before: v.before,
                    after: v.after,
                })
                .collect();
            let record = serde_json::to_string(&ApprovedLines::Retested {
                scope: self.scope,
                changes,
            })
            .map_err(storage)?;
            let proof = digest(
                serde_json::to_vec(&(&view.fingerprint, view.attempts, &record))
                    .map_err(storage)?,
            );
            self.reservation.finish(h, &tx, &proof)?;
            let count = tx.execute(
                "UPDATE project_repairs_v1 SET lines=? WHERE run=? AND task=? AND phase='claimed'
                 AND json_extract(lines,'$.pending_trial')=1",
                params![record, self.run, self.task],
            ).map_err(storage)?;
            ensure_one(count)?;
            tx.commit().map_err(storage)?;
            Ok(view)
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retest_survives_reopen_and_cannot_authorize_a_second_device_request() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let c = studio::db(&root).unwrap();
        init(&c).unwrap();
        c.execute("INSERT INTO project_repairs_v1(run,project,workspace,task,peer,approval,lines,used,phase)
            VALUES('run','personal','workspace','task','peer','approval',?,1,'claimed')",
            [r#"{"pending_trial":true}"#]).unwrap();
        drop(c);
        let c = studio::db(&root).unwrap();
        assert_eq!(available(&c, "run").unwrap_err().code, "REPAIR_UNCONFIRMED");
        assert_eq!(state(&c, "run").unwrap().unwrap().used, 1);
        let data = serde_json::to_string(&ApprovedLines::Retested {
            scope: digest("scope"),
            changes: vec![],
        })
        .unwrap();
        c.execute(
            "UPDATE project_repairs_v1 SET lines=? WHERE run='run'",
            [data],
        )
        .unwrap();
        assert_eq!(available(&c, "run").unwrap().as_deref(), Some("task"));
        c.execute(
            "UPDATE project_repairs_v1 SET used=? WHERE run='run'",
            [BUDGET],
        )
        .unwrap();
        assert_eq!(
            available(&c, "run").unwrap_err().code,
            "PROJECT_GOAL_BUDGET"
        );
    }
}
