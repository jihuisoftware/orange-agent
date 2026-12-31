//! Bind a chat to one paired desk. Only the original helper can return a diff.
use super::*;
use crate::api::studio::StudioToolScope;
use crate::host::studio::delivery::{record_repair, repair_scope, repair_state};

pub(crate) async fn bind(
    handle: String,
    scope: StudioToolScope,
    workspace: HostWorkspaceRef,
    desk: String,
    expected: Option<String>,
    attempt: Option<String>,
) -> Result<()> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        grant(host, &workspace)?;
        let mut db = studio::db(&host.root)?;
        let c = db.transaction().map_err(|_| invalid())?;
        repair_scope(host, &c, &scope, &workspace.workspace_id)?;
        if let Some(digest) = expected.as_deref() {
            let (saved, state) = repair_state(&c, &scope)?.ok_or_else(invalid)?;
            if saved != digest || !matches!(state.as_str(), "proposed" | "applied" | "unknown") {
                return Err(invalid());
            }
        }
        let s = session(host, &desk, &workspace)?;
        if s.origin.is_some() || s.review.is_some() || s.wire.is_none() {
            return Err(invalid());
        }
        studio::tasks::attach_code(&c, &scope, attempt.as_deref(), expected.as_deref())?;
        c.commit().map_err(|_| invalid())?;
        s.origin = Some(scope);
        Ok(())
    })
    .await
}

pub(super) fn before(host: &Host, origin: &StudioToolScope, q: &ProjectDeskRequest) -> Result<()> {
    let mut c = studio::db(&host.root)?;
    let tx = c.transaction().map_err(|_| invalid())?;
    repair_scope(host, &tx, origin, &q.scope.workspace_id)?;
    let saved = repair_state(&tx, origin)?;
    if saved.as_ref().is_some_and(|(_, state)| state == "unknown") && q.operation != "review" {
        return Err(failure("DESK_RECOVERY"));
    }
    if matches!(q.operation.as_str(), "apply" | "rollback") {
        // A disconnect during a write leaves only the last reviewed identity.
        // Never turn a missing reply into an invitation to run it again.
        let previous = saved
            .map(|(digest, _)| digest)
            .unwrap_or_else(|| q.reviewed.clone());
        record_repair(&tx, origin, &previous, "unknown")?;
    }
    tx.commit().map_err(|_| invalid())
}

pub(super) fn after(
    host: &Host,
    origin: &StudioToolScope,
    workspace: &str,
    request: &Request,
    report: &Report,
    hash: &str,
    step: Option<diagnosis::Run>,
) -> Result<()> {
    let mut c = studio::db(&host.root)?;
    let tx = c.transaction().map_err(|_| invalid())?;
    repair_scope(host, &tx, origin, workspace)?;
    // Applied reports return fresh post-write runner output, while the
    // private helper journal retains the original successful suite output.
    // Keep the receipt, file hashes, diff, suite identity and pass/fail counts.
    // The full fresh fingerprint is still required by the write/rollback API.
    let identity = if report.phase == "applied" {
        let mut review = report.clone();
        let suite = review.verified.as_mut().ok_or_else(invalid)?;
        if !suite.success() || review.receipt.is_none() {
            return Err(invalid());
        }
        suite.diagnostics.clear();
        fingerprint(&review)?
    } else {
        hash.to_owned()
    };
    if matches!(request, Request::Review) {
        let (previous, _) = repair_state(&tx, origin)?.ok_or_else(invalid)?;
        if previous != identity {
            return Err(failure("PROJECT_CHANGED"));
        }
    }
    let state = match report.phase.as_str() {
        "checked" if report.compilation_blocked() => "compile_failed",
        "checked" if report.baseline.failed > 0 => "tests_failed",
        "checked" if report.baseline.success() => "passed",
        "proposed" | "applied" | "reverted" | "unresolved" => &report.phase,
        _ => "inspect",
    };
    record_repair(&tx, origin, &identity, state)?;
    if let Some(step) = step {
        diagnosis::finish(&tx, origin, step, report, hash)?;
    }
    tx.commit().map_err(|_| invalid())
}
