//! A durable foreground plan. A wake-up is never permission to write, send
//! files off-device, run review models, or accept a result.
use super::*;
use crate::api::checks::{GoalRemoteView, ProjectScheduleCommand, ProjectScheduleView};
pub(crate) mod sync;

const WINDOW: i64 = 86400;

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Plan {
    due: i64,
    expires: i64,
    include_review: bool,
    #[serde(default)]
    require_linux: bool,
    // A one-way binding to a disposable pairing, never an access credential.
    owner: Option<String>,
    // Claim each automatic operation before touching the transport. Unknown
    // outcomes remain claimed even if the helper disconnects or the UI exits.
    generated: bool,
    tested: bool,
    prepared: bool,
}

fn draft(g: &Goal, now: i64, delay: u32, include_review: bool) -> Result<Plan> {
    if g.schedule.is_some()
        || g.stage != "ready"
        || g.pending.is_some()
        || g.paused
        || g.model_issue.is_some()
        || g.assessment.is_some()
        || delay > 86400
        || now < 0
    {
        return Err(changed());
    }
    let reserve = if include_review { assessment::SLOTS } else { 0 };
    if g.used + reserve >= g.budget {
        return Err(failure("PROJECT_GOAL_BUDGET"));
    }
    let due = now.checked_add(i64::from(delay)).ok_or_else(changed)?;
    Ok(Plan {
        due,
        expires: due.checked_add(WINDOW).ok_or_else(changed)?,
        include_review,
        require_linux: g.linux_required,
        owner: None,
        generated: false,
        tested: false,
        prepared: false,
    })
}

pub(super) fn coding_limit(g: &Goal) -> u32 {
    if g.schedule.as_ref().is_some_and(|p| p.include_review) {
        g.budget.saturating_sub(assessment::SLOTS)
    } else {
        g.budget
    }
}

pub(super) fn validate(g: &Goal) -> Result<()> {
    if g.linux_required && g.language != "rust" {
        return Err(changed());
    }
    let Some(p) = &g.schedule else { return Ok(()) };
    if (p.require_linux && g.language != "rust")
        || (g.linux_required && !p.require_linux)
        || (p.owner.is_some() && p.require_linux != g.linux_required)
        || p.due < 0
        || p.due.checked_add(WINDOW) != Some(p.expires)
        || p.owner.as_deref().is_some_and(|s| !valid_digest(s))
        || coding_limit(g) == 0
        || (p.tested && !p.generated)
        || (p.prepared && (!p.include_review || !p.tested))
        || (!p.generated && g.stage != "ready")
        || (g.paused && p.owner.is_some())
    {
        return Err(changed());
    }
    Ok(())
}

pub(super) fn detach(g: &mut Goal) {
    if let Some(p) = &mut g.schedule {
        p.owner = None
    }
}

pub(super) fn accept(g: &Goal) -> Result<()> {
    if g.schedule.as_ref().is_some_and(|p| p.include_review) && g.assessment.is_none() {
        return Err(failure("PROJECT_REVIEW_REQUIRED"));
    }
    Ok(())
}

fn owner(g: &Goal, id: &str) -> Result<String> {
    hash(&("schedule-session-v1", &g.id, &g.version, id))
}

fn proof(g: &Goal, id: &str) -> Result<String> {
    hash(&(
        "project-schedule-v1",
        owner(g, id)?,
        &g.revision,
        &g.workspace,
        &g.resource,
        &g.original,
        &g.objective,
        &g.declarations,
        &g.proposal,
        &g.published,
        &g.suite,
        g.used,
        g.budget,
        &g.schedule,
    ))
}

fn state(
    g: &Goal,
    p: &Plan,
    session: Option<&str>,
    now: i64,
    remote: Option<&GoalRemoteView>,
) -> Result<(&'static str, Option<&'static str>)> {
    if g.pending.is_some() {
        return Ok(("pending", None));
    }
    if g.paused {
        return Ok(("paused", None));
    }
    let waiting = if g.stage == "verified" && (p.require_linux || g.remote_id.is_some()) {
        match remote {
            None if g.remote_id.is_none() => return Ok(("select_device", None)),
            Some(v) if matches!(v.state.as_str(), "unavailable" | "expired" | "deleted") => {
                return Ok(("remote_invalid", None));
            }
            Some(v) if Some(&v.id) == g.remote_id.as_ref() => match v.state.as_str() {
                "ready" | "uploading" => return Ok(("remote_approval", None)),
                "queued" | "running" | "unconfirmed" if p.require_linux => true,
                "completed"
                    if v.verdict.as_deref() == Some("matched")
                        && v.result_sha256.as_deref().is_some_and(valid_digest) =>
                {
                    false
                }
                _ => return Ok(("remote_blocked", None)),
            },
            _ => return Err(changed()),
        }
    } else {
        false
    };
    let next = match g.stage.as_str() {
        "ready" if !p.generated && g.used < coding_limit(g) => "generate",
        "review" => return Ok(("approval", None)),
        "verify" if !p.tested => "verify",
        "verified" if waiting => "sync",
        "verified" if !p.include_review => return Ok(("acceptance", None)),
        "verified" if g.assessment.is_some() => return Ok(("roles", None)),
        "verified" if !p.prepared => "review",
        "accepted" | "reverted" => return Ok(("finished", None)),
        _ => return Ok(("blocked", None)),
    };
    if now >= p.expires {
        return Ok(("expired", None));
    }
    if p.owner.is_none() {
        return Ok(("draft", None));
    }
    if p.owner != session.map(|s| owner(g, s)).transpose()? {
        return Ok(("detached", None));
    }
    if now < p.due {
        return Ok(("waiting", None));
    }
    Ok((if next == "sync" { "syncing" } else { "due" }, Some(next)))
}

pub(super) fn activity(
    g: &Goal,
    session: Option<&str>,
    now: i64,
    remote: Option<&GoalRemoteView>,
) -> Result<Option<(&'static str, i64)>> {
    g.schedule
        .as_ref()
        .map(|p| state(g, p, session, now, remote).map(|(status, _)| (status, p.due)))
        .transpose()
}

#[cfg(test)]
pub(super) fn view(g: &Goal, session: &str, now: i64) -> Result<Option<ProjectScheduleView>> {
    linked_view(g, session, now, None)
}
pub(super) fn linked_view(
    g: &Goal,
    session: &str,
    now: i64,
    remote: Option<&GoalRemoteView>,
) -> Result<Option<ProjectScheduleView>> {
    let Some(p) = &g.schedule else {
        return Ok(None);
    };
    let (state, next) = state(g, p, Some(session), now, remote)?;
    let base = proof(g, session)?;
    let confirmation = match remote {
        None => base,
        Some(v) => hash(&(
            "project-refresh-v1",
            base,
            &v.id,
            &v.peer,
            &v.device,
            &v.fingerprint,
            &v.state,
            &v.verdict,
            &v.result_sha256,
        ))?,
    };
    Ok(Some(ProjectScheduleView {
        state: state.into(),
        next: next.map(str::to_owned),
        due_unix: p.due.to_string(),
        expires_unix: p.expires.to_string(),
        include_review: p.include_review,
        require_linux: p.require_linux,
        coding_limit: coding_limit(g),
        confirmation,
    }))
}

#[cfg(test)]
pub(super) fn claim(g: &mut Goal, q: &mut ProjectDeskRequest, now: i64) -> Result<()> {
    claim_linked(g, q, now, None)
}
pub(super) fn claim_linked(
    g: &mut Goal,
    q: &mut ProjectDeskRequest,
    now: i64,
    remote: Option<&GoalRemoteView>,
) -> Result<()> {
    let plan = linked_view(g, &q.session, now, remote)?.ok_or_else(changed)?;
    if q.reviewed != plan.confirmation
        || q.editing_token.is_some()
        || q.creation_token.is_some()
        || q.goal_revision.as_ref() != Some(&g.revision)
        || q.operation != "scheduled"
    {
        return Err(changed());
    }
    let op = plan
        .next
        .ok_or_else(|| failure("PROJECT_SCHEDULE_NOT_DUE"))?;
    let p = g.schedule.as_mut().ok_or_else(changed)?;
    match op.as_str() {
        "generate" => p.generated = true,
        "verify" => p.tested = true,
        "review" => p.prepared = true,
        _ => return Err(changed()),
    }
    q.operation = op;
    q.reviewed.clear();
    Ok(())
}

pub(crate) async fn configure(handle: String, q: ProjectScheduleCommand) -> Result<View> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        let access = grant(h, &q.scope)?;
        let conn = db(&h.root)?;
        let desk = session(h, &q.session, &q.scope)?;
        if desk.wire.is_none() {
            return Err(failure("DESK_BUSY"));
        }
        let mut g = read(&conn, &q.scope, &access)?
            .filter(|v| v.revision == q.revision)
            .ok_or_else(changed)?;
        let now = runs::now()?;
        if q.action == "draft" && q.confirmation.is_empty() {
            if (q.require_linux && g.language != "rust") || (g.linux_required && !q.require_linux) {
                return Err(changed());
            }
            let mut p = draft(&g, now, q.delay_seconds, q.include_review)?;
            p.require_linux = q.require_linux;
            g.schedule = Some(p);
        } else {
            let task = remote::status(&conn, &g)?;
            let plan = linked_view(&g, &desk.id, now, task.as_ref())?.ok_or_else(changed)?;
            if q.confirmation != plan.confirmation
                || q.delay_seconds != 0
                || q.include_review != plan.include_review
                || q.require_linux != plan.require_linux
            {
                return Err(changed());
            }
            match q.action.as_str() {
                "enable" if matches!(plan.state.as_str(), "draft" | "detached") => {
                    if g.stage == "ready" && !desk.coder {
                        return Err(failure("DESK_MODEL"));
                    }
                    let tag = owner(&g, &desk.id)?;
                    // Cancelling a timer cannot remove an approved acceptance condition.
                    g.linux_required |= plan.require_linux;
                    g.schedule.as_mut().ok_or_else(changed)?.owner = Some(tag);
                }
                "cancel" => {
                    g.schedule = None;
                    // A coding run may have been stopped at the review reserve.
                    // Release only unspent capacity. The next action is manual.
                    if g.stage == "exhausted" && g.used < g.budget && g.pending.is_none() {
                        g.stage = "ready".into();
                    }
                }
                _ => return Err(changed()),
            }
        }
        if access.is_revoked() {
            return Err(changed());
        }
        g.save(&conn, false)?;
        g.view(&conn, desk.review.as_ref(), &desk.id)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::super::tests::create;
    use super::*;
    fn root() -> Result<tempfile::TempDir> {
        tempfile::tempdir_in(std::env::temp_dir().canonicalize().map_err(storage)?).map_err(storage)
    }
    fn command(g: &Goal, session: &str) -> Result<ProjectDeskRequest> {
        Ok(ProjectDeskRequest {
            session: session.into(),
            goal_revision: Some(g.revision.clone()),
            scope: HostWorkspaceRef {
                workspace_id: g.workspace.clone(),
                permission_version: g.version.clone(),
                session_token: key(),
            },
            operation: "scheduled".into(),
            reviewed: proof(g, session)?,
            editing_token: None,
            creation_token: None,
            goal: String::new(),
            declarations: String::new(),
        })
    }
    fn arm(g: &mut Goal, review: bool) -> Result<()> {
        let mut p = draft(g, 100, 60, review)?;
        p.owner = Some(owner(g, "current")?);
        g.schedule = Some(p);
        g.validate()
    }

    #[test]
    fn remote_dependency_requires_owned_matching_completed_result_before_review() -> Result<()> {
        let dir = root()?;
        let t = create(dir.path())?;
        let mut g = t.goal;
        g.language = "rust".into();
        g.linux_required = true;
        g.budget = 6;
        arm(&mut g, true)?;
        g.stage = "verified".into();
        g.proposal = Some(digest("patch"));
        g.published = Some(digest("published"));
        g.verified = 2;
        let p = g.schedule.as_mut().expect("plan");
        p.generated = true;
        p.tested = true;
        assert_eq!(
            view(&g, "current", 200)?
                .expect("load available goal view")
                .state,
            "select_device"
        );
        assert!(remote::accept(&t.conn, &g).is_err());
        let id = key();
        let mut task = GoalRemoteView {
            id: id.clone(),
            peer: key(),
            device: digest("device"),
            fingerprint: digest("workspace"),
            state: "ready".into(),
            verdict: None,
            result_sha256: None,
        };
        g.remote_id = Some(id);
        let inspect = |task: &GoalRemoteView| {
            linked_view(&g, "current", 201, Some(task)).map(|v| v.expect("remote"))
        };
        for stage in [
            "uploading",
            "ready",
            "failed",
            "unknown",
            "expired",
            "deleted",
            "unavailable",
            "deleting",
        ] {
            task.state = stage.to_owned();
            assert!(inspect(&task)?.next.is_none());
        }
        for stage in ["unconfirmed", "running", "queued"] {
            task.state = stage.to_owned();
            let v = inspect(&task)?;
            assert_eq!(v.next.as_deref(), Some("sync"));
            assert!(
                linked_view(&g, "other", 201, Some(&task))?
                    .expect("load available goal view")
                    .next
                    .is_none()
            );
            assert!(
                linked_view(&g, "current", 160 + WINDOW, Some(&task))?
                    .expect("load available goal view")
                    .next
                    .is_none()
            );
        }
        let stale = inspect(&task)?.confirmation;
        task.state = "completed".into();
        task.verdict = Some("matched".into());
        assert!(inspect(&task)?.next.is_none());
        task.result_sha256 = Some(digest("result"));
        assert_eq!(inspect(&task)?.next.as_deref(), Some("review"));
        task.verdict = Some("mismatch".into());
        assert!(inspect(&task)?.next.is_none());
        task.verdict = Some("matched".into());
        let mut reissue = command(&g, "current")?;
        reissue.reviewed = stale;
        assert!(claim_linked(&mut g, &mut reissue, 201, Some(&task)).is_err());
        g.schedule = None;
        g.remote_id = None;
        assert!(remote::accept(&t.conn, &g).is_err());
        Ok(())
    }
    #[test]
    fn schedule_is_pinned_to_time_session_revision_and_read_only_requests() -> Result<()> {
        let dir = root()?;
        let mut g = create(dir.path())?.goal;
        assert!(draft(&g, 100, 86401, false).is_err());
        assert!(draft(&g, i64::MAX, 1, false).is_err());
        assert!(draft(&g, 100, 1, true).is_err());
        arm(&mut g, false)?;
        let mut req = command(&g, "current")?;
        assert!(claim(&mut g, &mut req, 159).is_err());
        assert!(claim(&mut g, &mut req, 160 + WINDOW).is_err());
        let mut other = command(&g, "other")?;
        assert!(claim(&mut g, &mut other, 160).is_err());
        req.editing_token = Some(key());
        assert!(claim(&mut g, &mut req, 160).is_err());
        req.editing_token = None;
        req.creation_token = Some(key());
        assert!(claim(&mut g, &mut req, 160).is_err());
        req.creation_token = None;
        let mut old = command(&g, "current")?;
        old.reviewed = key();
        assert!(claim(&mut g, &mut old, 160).is_err());
        claim(&mut g, &mut req, 160)?;
        assert_eq!(req.operation, "generate");
        let mut again = command(&g, "current")?;
        assert!(claim(&mut g, &mut again, 161).is_err());
        Ok(())
    }

    #[test]
    fn only_one_scheduled_claim_wins_and_review_capacity_survives_disconnect() -> Result<()> {
        let dir = root()?;
        let mut ticket = create(dir.path())?;
        ticket.goal.budget = 5;
        arm(&mut ticket.goal, true)?;
        ticket.goal.save(&ticket.conn, false)?;
        let mut rival = ticket.goal.clone();
        for g in [&mut ticket.goal, &mut rival] {
            let mut req = command(g, "current")?;
            claim(g, &mut req, 160)?;
        }
        ticket.scheduled = true;
        ticket.begin()?;
        assert!(rival.save(&db(dir.path())?, false).is_err());
        assert!(ticket.reserve()?);
        assert!(ticket.reserve()?);
        assert!(!ticket.reserve()?);
        assert_eq!(coding_limit(&ticket.goal), 2);
        let p = view(&ticket.goal, "current", 170)?.ok_or_else(changed)?;
        assert_eq!(p.state, "pending");
        assert_eq!(p.next, None);
        let count: u32 = ticket
            .conn
            .query_row("SELECT used FROM project_goals", [], |row| row.get(0))
            .map_err(storage)?;
        assert_eq!(count, 2);
        forget(dir.path(), &ticket.goal.workspace)?;
        assert!(!ticket.alive());
        assert!(!ticket.reserve()?);
        Ok(())
    }

    #[test]
    fn scheduling_stops_at_write_failure_pause_and_review_gates() -> Result<()> {
        let dir = root()?;
        let mut g = create(dir.path())?.goal;
        g.budget = 6;
        arm(&mut g, true)?;
        let mut req = command(&g, "current")?;
        claim(&mut g, &mut req, 160)?;
        g.stage = "review".into();
        g.proposal = Some(digest("patch"));
        let mut write = command(&g, "current")?;
        assert!(claim(&mut g, &mut write, 161).is_err());
        g.stage = "verify".into();
        g.published = Some(digest("published"));
        let mut test = command(&g, "current")?;
        claim(&mut g, &mut test, 162)?;
        assert_eq!(test.operation, "verify");
        g.stage = "failed".into();
        let mut again = command(&g, "current")?;
        assert!(claim(&mut g, &mut again, 163).is_err());
        g.stage = "verified".into();
        g.verified = 1;
        let mut prep = command(&g, "current")?;
        assert!(accept(&g).is_err());
        claim(&mut g, &mut prep, 164)?;
        assert_eq!(prep.operation, "review");
        assert!(
            view(&g, "current", 165)?
                .ok_or_else(changed)?
                .next
                .is_none()
        );
        detach(&mut g);
        g.paused = true;
        assert_eq!(
            view(&g, "current", 166)?.ok_or_else(changed)?.state,
            "paused"
        );
        g.validate()
    }
}
