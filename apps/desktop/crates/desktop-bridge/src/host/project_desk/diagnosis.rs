//! A foreground diagnosis uses the existing pairing, origin and report journal.
//! Never persist the task text, paths, code, wire credentials or edit authority.
use super::*;
use crate::api::{checks::ProjectDiagnosisView, studio::StudioToolScope};
use orange_agent_runtime::engine::diagnosis::{Diagnosis, Stage, Step};
use rusqlite::{Connection, OptionalExtension, params};

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Run {
    id: String,
    revision: String,
    binding: String,
    report: String,
    progress: Diagnosis,
}
fn stale() -> BridgeError {
    failure("DIAGNOSIS_CHANGED")
}
fn storage<T>(_: T) -> BridgeError {
    failure("DIAGNOSIS_STORAGE")
}
fn binding(origin: &StudioToolScope, desk: &str) -> Result<String> {
    Ok(digest(
        serde_json::to_vec(&("diagnosis-v1", origin, desk)).map_err(storage)?,
    ))
}
fn load(c: &Connection, scope: &StudioToolScope) -> Result<Option<Run>> {
    let row: Option<String> = c
        .query_row(
            "SELECT record FROM studio_diagnosis_v1 WHERE project=? AND session=?",
            params![scope.project_id, scope.session_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(storage)?;
    row.map(|s| serde_json::from_str(&s).map_err(storage))
        .transpose()
}
fn save(c: &Connection, scope: &StudioToolScope, row: &Run) -> Result<()> {
    c.execute("INSERT INTO studio_diagnosis_v1(session,project,record) VALUES (?,?,?)
               ON CONFLICT(session) DO UPDATE SET record=excluded.record WHERE project=excluded.project",
              params![scope.session_id,scope.project_id,serde_json::to_string(row).map_err(storage)?])
        .map_err(storage).and_then(|n| if n==1 {Ok(())} else {Err(stale())})
}
fn key() -> String {
    Uuid::new_v4().to_string()
}

pub(super) fn claim(
    h: &Host,
    origin: &StudioToolScope,
    q: &ProjectDeskRequest,
    expected: &str,
) -> Result<Run> {
    let mut conn = studio::db(&h.root)?;
    let tx = conn
        .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
        .map_err(storage)?;
    studio::delivery::repair_scope(h, &tx, origin, &q.scope.workspace_id)?;
    let old = load(&tx, origin)?;
    if old.as_ref().map_or("", |v| &v.revision) != expected {
        return Err(stale());
    }
    let bound = binding(origin, &q.session)?;
    let mut run = if q.operation == "check" {
        if old.is_some_and(|v| matches!(v.progress.stage(), Stage::Pending(_) | Stage::Ready(_)))
            || studio::delivery::repair_state(&tx, origin)?
                .is_some_and(|(_, s)| matches!(s.as_str(), "proposed" | "applied" | "unknown"))
        {
            return Err(failure("DESK_RECOVERY"));
        }
        Run {
            id: key(),
            revision: key(),
            binding: bound,
            report: String::new(),
            progress: Diagnosis::default(),
        }
    } else {
        let saved = old.ok_or_else(stale)?;
        if saved.binding != bound
            || saved.report != q.reviewed
            || !studio::delivery::repair_state(&tx, origin)?
                .is_some_and(|(hash, _)| hash == saved.report)
        {
            return Err(stale());
        }
        saved
    };
    let step = run.progress.claim().ok_or_else(stale)?;
    if !matches!(
        (step, q.operation.as_str()),
        (Step::Check, "check") | (Step::Search, "repair") | (Step::CompilerPatch, "patch_sources")
    ) {
        return Err(stale());
    }
    run.revision = key();
    // Make a crash visible from the source conversation even if the very
    // first check never produces a report. Never label this as a finished run.
    let evidence = if run.report.is_empty() {
        &run.binding
    } else {
        &run.report
    };
    studio::delivery::record_repair(&tx, origin, evidence, "diagnosis_pending")?;
    attach_id(&tx, origin, &run.id, evidence)?;
    save(&tx, origin, &run)?;
    tx.commit().map_err(storage)?;
    Ok(run)
}

fn attach_id(c: &Connection, origin: &StudioToolScope, id: &str, evidence: &str) -> Result<()> {
    let n = c.execute("UPDATE studio_deliveries_v1 SET id=? WHERE project=? AND session=? AND kind='repair' AND digest=?",
        params![id,origin.project_id,origin.session_id,evidence]).map_err(storage)?;
    if n != 1 {
        return Err(stale());
    }
    Ok(())
}

pub(super) fn finish(
    tx: &Connection,
    origin: &StudioToolScope,
    mut run: Run,
    result: &Report,
    hash: &str,
) -> Result<()> {
    let current = load(tx, origin)?.ok_or_else(stale)?;
    if current.revision != run.revision || current.id != run.id {
        return Err(stale());
    }
    let ok = match result.phase.as_str() {
        "checked" => run.progress.checked(
            result.baseline.passed,
            result.baseline.failed,
            result.compilation_blocked(),
        ),
        "proposed" | "unresolved" => {
            let (passed, failed) = result
                .verified
                .as_ref()
                .map_or((0, 0), |v| (v.passed, v.failed));
            run.progress
                .evaluated(result.attempts, result.phase == "proposed", passed, failed)
        }
        _ => false,
    };
    if !ok {
        return Err(stale());
    }
    run.report = hash.to_owned();
    run.revision = key();
    attach_id(tx, origin, &run.id, hash)?;
    save(tx, origin, &run)
}

pub(crate) async fn command(
    handle: String,
    scope: HostWorkspaceRef,
    session_id: String,
    action: String,
    expected: String,
    reviewed: String,
    patch: String,
) -> Result<ProjectDiagnosisView> {
    let cancel = action == "cancel";
    let read = action == "inspect" || cancel;
    if !matches!(
        action.as_str(),
        "check" | "repair" | "patch_sources" | "inspect" | "cancel"
    ) || (action == "patch_sources") == patch.is_empty()
        || matches!(action.as_str(), "check" | "inspect" | "cancel") != reviewed.is_empty()
        || expected.len() > 64
    {
        return Err(invalid());
    }
    let report = if read {
        None
    } else {
        Some(
            run_step(
                handle.clone(),
                ProjectDeskRequest {
                    scope: scope.clone(),
                    session: session_id.clone(),
                    operation: action,
                    goal_revision: None,
                    goal: String::new(),
                    declarations: patch,
                    reviewed,
                    editing_token: None,
                    creation_token: None,
                },
                Some(expected.clone()),
            )
            .await?,
        )
    };
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        grant(host, &scope)?;
        let origin = session(host, &session_id, &scope)?
            .origin
            .clone()
            .ok_or_else(stale)?;
        let mut c = studio::db(&host.root)?;
        let tx = c.transaction().map_err(storage)?;
        studio::delivery::repair_scope(host, &tx, &origin, &scope.workspace_id)?;
        let Some(mut run) = load(&tx, &origin)? else {
            if report.is_some() || cancel {
                return Err(stale());
            }
            return Ok(ProjectDiagnosisView {
                id: String::new(),
                revision: String::new(),
                stage: "idle".into(),
                steps: 0,
                trials: 0,
                report: None,
            });
        };
        if cancel {
            if expected != run.revision || !run.progress.cancel() {
                return Err(stale());
            }
            run.revision = key();
            save(&tx, &origin, &run)?;
        }
        let attached = run.binding == binding(&origin, &session_id)?;
        if report
            .as_ref()
            .is_some_and(|v| !attached || v.fingerprint != run.report)
        {
            return Err(stale());
        }
        let state = match run.progress.stage() {
            Stage::Pending(_) => "unknown",
            Stage::Ready(_) if !attached => "detached",
            Stage::Ready(Step::CompilerPatch) => "compiler",
            Stage::Ready(Step::Search) => "search",
            Stage::Ready(Step::Check) => return Err(stale()),
            Stage::Cancelled => "cancelled",
            Stage::Passed => "passed",
            Stage::Review => "review",
            Stage::Manual => "manual",
        };
        tx.commit().map_err(storage)?;
        Ok(ProjectDiagnosisView {
            id: run.id,
            revision: run.revision,
            stage: state.into(),
            steps: run.progress.steps,
            trials: run.progress.trials,
            report,
        })
    })
    .await
}
