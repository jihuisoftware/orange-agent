//! One active project goal per selected workspace. Store hashes, objective and
//! counters only. Approval authority always comes from a fresh native review.
use super::*;
pub(crate) mod assessment;
pub(crate) mod remote;
pub(crate) mod schedule;
use crate::api::checks::ProjectModelIssue;
use crate::api::checks::{ProjectGoalCommand as Command, ProjectGoalView as View};
use project_wire::{Binding, ModelFault};

#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
struct Incident {
    id: String,
    fault: ModelFault,
    calls: u32,
    role: bool,
}
impl Incident {
    fn new(fault: ModelFault, calls: u32, role: bool) -> Self {
        Self {
            id: key(),
            fault,
            calls,
            role,
        }
    }
    fn view(&self) -> ProjectModelIssue {
        ProjectModelIssue {
            id: self.id.clone(),
            code: self.fault.code().into(),
            cause: format!("{:?}", self.fault.cause),
            status: self.fault.status,
            checks: self.fault.checks,
            calls: self.calls,
            role: self.role,
        }
    }
}

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

fn changed() -> BridgeError {
    failure("PROJECT_GOAL_CHANGED")
}
fn storage<T>(_: T) -> BridgeError {
    failure("PROJECT_GOAL_STORAGE")
}
fn db(root: &Path) -> Result<Connection> {
    let conn = personal_jobs::open(root).map_err(storage)?;
    conn.execute_batch(
        "PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS project_goals(
          workspace TEXT PRIMARY KEY,revision TEXT NOT NULL,
          used INTEGER NOT NULL CHECK(used BETWEEN 0 AND 12),
          body TEXT NOT NULL CHECK(length(CAST(body AS BLOB))<=32768)
        ) WITHOUT ROWID;",
    )
    .map_err(storage)?;
    Ok(conn)
}
pub(crate) fn forget(root: &Path, id: &str) -> Result<()> {
    db(root)?
        .execute("DELETE FROM project_goals WHERE workspace=?1", [id])
        .map_err(storage)?;
    Ok(())
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
struct Goal {
    #[serde(default)]
    linux_required: bool,
    #[serde(default)]
    schedule: Option<schedule::Plan>,
    id: String,
    revision: String,
    workspace: String,
    version: String,
    resource: String,
    language: String,
    objective: String,
    declarations: String,
    budget: u32,
    #[serde(skip)]
    used: u32,
    stage: String,
    pending: Option<String>,
    paused: bool,
    passed: u32,
    failed: u32,
    verified: u32,
    original: String,
    suite: Option<String>,
    proposal: Option<String>,
    published: Option<String>,
    #[serde(default)]
    remote_id: Option<String>,
    #[serde(default)]
    assessment: Option<assessment::Panel>,
    #[serde(default)]
    model_issue: Option<Incident>,
}
fn key() -> String {
    Uuid::new_v4().to_string()
}
fn hash<T: Serialize>(v: &T) -> Result<String> {
    serde_json::to_vec(v).map(digest).map_err(storage)
}
fn valid_id(s: &str) -> bool {
    Uuid::parse_str(s).is_ok()
}
fn valid_digest(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|c| c.is_ascii_hexdigit())
}
impl Goal {
    fn view(self, conn: &Connection, reviewed: Option<&Report>, session_id: &str) -> Result<View> {
        let remote = remote::status(conn, &self)?;
        Ok(View {
            linux_required: self.linux_required,
            schedule: schedule::linked_view(&self, session_id, runs::now()?, remote.as_ref())?,
            model_issue: self.model_issue.as_ref().map(Incident::view),
            assessment: assessment::view(conn, &self, reviewed)?,
            remote,
            task_id: self.id,
            revision: self.revision,
            objective: self.objective,
            declarations: self.declarations,
            stage: self.stage,
            pending: self.pending,
            paused: self.paused,
            budget: self.budget,
            used: self.used,
            original_passed: self.passed,
            original_failed: self.failed,
            verified_passed: self.verified,
            snapshot: self.original,
            suite: self.suite,
        })
    }
    fn validate(&self) -> Result<()> {
        schedule::validate(self)?;
        if let Some(panel) = &self.assessment {
            panel.validate(self)?;
        }
        if (self.stage == "model_failed") != self.model_issue.as_ref().is_some_and(|i| !i.role)
            || self.model_issue.as_ref().is_some_and(|i| {
                !valid_id(&i.id)
                    || !i.fault.valid()
                    || i.calls > self.used
                    || (i.role && (i.calls > 1 || self.assessment.is_none()))
            })
        {
            return Err(changed());
        }
        if !valid_id(&self.id)
            || !valid_id(&self.revision)
            || self.workspace.is_empty()
            || self.version.is_empty()
            || self.remote_id.as_deref().is_some_and(|id| {
                !valid_id(id) || self.language != "rust" || self.published.is_none()
            })
            || self.objective.trim().is_empty()
            || !safe_text(&self.objective)
            || self.objective.len() > 800
            || self.declarations.len() > 7300
            || self.declarations.lines().count() > 8
            || !self
                .declarations
                .lines()
                .all(|s| safe_text(s) && s.contains('|'))
            || !(1..=12).contains(&self.budget)
            || self.used > self.budget
            || !valid_digest(&self.original)
            || [&self.suite, &self.proposal, &self.published]
                .into_iter()
                .flatten()
                .any(|h| !valid_digest(h))
            || !matches!(
                self.stage.as_str(),
                "ready"
                    | "review"
                    | "verify"
                    | "verified"
                    | "accepted"
                    | "failed"
                    | "model_failed"
                    | "unresolved"
                    | "exhausted"
                    | "reverted"
            )
            || self
                .pending
                .as_deref()
                .is_some_and(|v| !matches!(v, "generate" | "apply" | "verify" | "rollback"))
            || (matches!(
                self.stage.as_str(),
                "verify" | "verified" | "failed" | "accepted"
            ) && self.published.is_none())
            || (matches!(self.stage.as_str(), "verified" | "accepted") && self.verified == 0)
            || (self.published.is_some() && self.proposal.is_none())
            || (self.stage == "review" && self.proposal.is_none())
        {
            return Err(changed());
        }
        Ok(())
    }
    fn save(&mut self, conn: &Connection, new: bool) -> Result<()> {
        let previous = std::mem::replace(&mut self.revision, key());
        self.validate()?;
        let body = serde_json::to_string(self).map_err(storage)?;
        let count=if new{
            conn.execute("INSERT OR IGNORE INTO project_goals(workspace,revision,used,body) VALUES(?1,?2,0,?3)",
                params![self.workspace,self.revision,body])
        }else{
            conn.execute("UPDATE project_goals SET revision=?2,body=?3 WHERE workspace=?1 AND revision=?4",
                params![self.workspace,self.revision,body,previous])
        }.map_err(storage)?;
        if count != 1 {
            return Err(changed());
        }
        Ok(())
    }
}
fn read(
    conn: &Connection,
    scope: &HostWorkspaceRef,
    access: &WorkspaceGrant,
) -> Result<Option<Goal>> {
    let row: Option<(String, String, u32)> = conn
        .query_row(
            "SELECT body,revision,used FROM project_goals WHERE workspace=?1",
            [&scope.workspace_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .map_err(storage)?;
    let Some((body, revision, used)) = row else {
        return Ok(None);
    };
    let mut g: Goal = serde_json::from_str(&body).map_err(storage)?;
    g.used = used;
    g.validate()?;
    if g.workspace != scope.workspace_id
        || g.version != scope.permission_version
        || g.resource != access.resource_identity()
        || g.revision != revision
    {
        return Err(changed());
    }
    Ok(Some(g))
}
// Inspect the last saved state, never a live tool report. Query the project
// link and the versioned workspace goal in a single read-only snapshot.
pub(crate) async fn activity(
    handle: String,
    project: String,
    revision: String,
    scope: HostWorkspaceRef,
) -> Result<Option<crate::api::checks::ProjectActivityView>> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let access = grant(host, &scope)?;
        let mut conn = personal_jobs::read_only(&host.root).map_err(storage)?;
        let tx = conn.transaction().map_err(storage)?;
        let linked: bool = tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM studio_projects_v1
             WHERE id=? AND revision=? AND workspace=? AND version=?)",
                params![
                    project,
                    revision,
                    scope.workspace_id,
                    scope.permission_version
                ],
                |r| r.get(0),
            )
            .map_err(storage)?;
        if !linked || access.is_revoked() {
            return Err(changed());
        }
        let exists: bool = tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_schema
             WHERE type='table' AND name='project_goals')",
                [],
                |r| r.get(0),
            )
            .map_err(storage)?;
        if !exists {
            return Ok(None);
        }
        let Some(g) = read(&tx, &scope, &access)? else {
            return Ok(None);
        };
        let remote = remote::status(&tx, &g)?;
        let session = host
            .project_desk
            .as_ref()
            .filter(|s| s.workspace == scope.workspace_id && s.token == scope.session_token)
            .map(|s| s.id.as_str());
        let schedule = schedule::activity(&g, session, runs::now()?, remote.as_ref())?;
        if access.is_revoked() {
            return Err(changed());
        }
        Ok(Some(crate::api::checks::ProjectActivityView {
            task_id: g.id,
            revision: g.revision,
            stage: g.stage,
            pending: g.pending,
            paused: g.paused,
            used: g.used,
            budget: g.budget,
            verified_passed: g.verified,
            schedule_state: schedule.map(|(s, _)| s.to_string()),
            due_unix: schedule.map(|(_, d)| d.to_string()),
            linux_required: g.linux_required,
            assessment: g.assessment.is_some(),
            model_issue: g.model_issue.is_some(),
            remote_state: remote.map(|r| r.state),
        }))
    })
    .await
}

// Opening a linked checkpoint is distinct from browsing the workspace.
// A goal can be deleted and recreated between preview and manual pairing.
fn check_target(current: Option<&Goal>, expected: Option<&str>, revision: &str) -> Result<()> {
    if let Some(id) = expected
        && !current.is_some_and(|goal| goal.id == id && goal.revision == revision)
    {
        return Err(changed());
    }
    Ok(())
}

pub(crate) async fn manage(
    handle: String,
    q: Command,
    expected_task_id: Option<String>,
) -> Result<Option<View>> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        let host = registry.current(&handle)?;
        let g = grant(host, &q.scope)?;
        let conn = db(&host.root)?;
        let s = session(host, &q.session, &q.scope)?;
        let current = read(&conn, &q.scope, &g)?;
        check_target(current.as_ref(), expected_task_id.as_deref(), &q.revision)?;
        if q.action == "load" {
            if current.as_ref().is_some_and(|v| v.assessment.is_some())
                && let Some(r) = &s.review
            {
                rt.block_on(project_report::validate_tree(&g, r))?;
            }
            let view = current
                .map(|v| v.view(&conn, s.review.as_ref(), &s.id))
                .transpose()?;
            if g.is_revoked() {
                return Err(changed());
            }
            return Ok(view);
        }
        if s.wire.is_none() {
            return Err(failure("DESK_BUSY"));
        }
        if q.action == "create" {
            if current.is_some() || !q.revision.is_empty() {
                return Err(changed());
            }
            let r = s
                .review
                .as_ref()
                .filter(|r| r.phase == "checked")
                .ok_or_else(changed)?;
            if r.version == project_schema::scope::VERSION {
                return Err(failure("DESK_SCOPE_GOAL"));
            }
            if fingerprint(r)? != q.checked {
                return Err(changed());
            }
            if r.baseline.success() {
                return Err(failure("DESK_GREEN"));
            }
            rt.block_on(project_report::validate_tree(&g, r))?;
            let mut goal = Goal {
                linux_required: false,
                schedule: None,
                id: key(),
                revision: String::new(),
                workspace: q.scope.workspace_id,
                version: q.scope.permission_version,
                resource: g.resource_identity().into(),
                language: r.language.clone(),
                objective: q.objective.trim().to_owned(),
                declarations: q.declarations.trim().to_owned(),
                budget: q.budget,
                used: 0,
                stage: "ready".into(),
                pending: None,
                paused: false,
                passed: r.baseline.passed,
                failed: r.baseline.failed,
                verified: 0,
                original: hash(&r.files)?,
                suite: s.suite.clone(),
                proposal: None,
                published: None,
                remote_id: None,
                assessment: None,
                model_issue: None,
            };
            if goal.suite.is_some() == r.compilation_blocked() {
                return Err(changed());
            }
            resources::before_dispatch(&conn)?;
            goal.save(&conn, true)?;
            s.review = None;
            return Ok(Some(goal.view(&conn, s.review.as_ref(), &s.id)?));
        }
        let mut goal = current
            .filter(|v| v.revision == q.revision)
            .ok_or_else(changed)?;
        if goal.assessment.is_some()
            && q.action != "delete"
            && let Some(r) = &s.review
        {
            rt.block_on(project_report::validate_tree(&g, r))?;
        }
        match q.action.as_str() {
            "role_draft" | "role_approve" | "role_ack" | "role_retry" | "role_reset"
            | "role_discard" => {
                let r = s.review.as_ref().ok_or_else(changed)?;
                rt.block_on(project_report::validate_tree(&g, r))?;
                assessment::control(&conn, &mut goal, r, &q.action, &q.checked)?;
            }
            "delete" => {
                if conn
                    .execute(
                        "DELETE FROM project_goals WHERE workspace=?1 AND revision=?2",
                        params![goal.workspace, goal.revision],
                    )
                    .map_err(storage)?
                    != 1
                {
                    return Err(changed());
                }
                s.review = None;
                return Ok(None);
            }
            "pause" if !goal.paused && goal.pending.is_none() => {
                goal.paused = true;
                schedule::detach(&mut goal);
            }
            "resume" if goal.paused => goal.paused = false,
            "accept" if goal.stage == "verified" && !goal.paused && goal.pending.is_none() => {
                let r = s.review.as_ref().ok_or_else(changed)?;
                if goal.published.as_ref() != Some(&hash(&r.files)?)
                    || !matches!(r.phase.as_str(), "checked" | "applied")
                {
                    return Err(changed());
                }
                rt.block_on(project_report::validate_tree(&g, r))?;
                remote::accept(&conn, &goal)?;
                schedule::accept(&goal)?;
                assessment::accept(&conn, &goal, r)?;
                goal.stage = "accepted".into()
            }
            _ => return Err(changed()),
        }
        goal.save(&conn, false)?;
        Ok(Some(goal.view(&conn, s.review.as_ref(), &s.id)?))
    })
    .await
}

pub(crate) async fn acknowledge(
    handle: String,
    scope: HostWorkspaceRef,
    id: String,
    revision: String,
    issue: String,
) -> Result<View> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        let h = registry.current(&handle)?;
        let access = grant(h, &scope)?;
        let conn = db(&h.root)?;
        let s = session(h, &id, &scope)?;
        if s.wire.is_none() {
            return Err(failure("DESK_BUSY"));
        }
        let mut goal = read(&conn, &scope, &access)?
            .filter(|g| g.revision == revision && g.pending.is_none())
            .ok_or_else(changed)?;
        let incident = goal
            .model_issue
            .take()
            .filter(|v| v.id == issue)
            .ok_or_else(changed)?;
        if let Some(r) = &s.review {
            rt.block_on(project_report::validate_tree(&access, r))?;
        }
        if !incident.role {
            if goal.stage != "model_failed" {
                return Err(changed());
            }
            goal.stage = if goal.used >= goal.budget {
                "exhausted"
            } else {
                "ready"
            }
            .into();
        }
        goal.save(&conn, false)?;
        goal.view(&conn, s.review.as_ref(), &s.id)
    })
    .await
}

pub(super) struct Ticket {
    conn: Connection,
    goal: Goal,
    op: String,
    scheduled: bool,
}
impl Ticket {
    pub(super) fn prepare(
        root: &Path,
        q: &mut ProjectDeskRequest,
        g: &WorkspaceGrant,
        language: &str,
    ) -> Result<Option<Self>> {
        let conn = db(root)?;
        let Some(mut goal) = read(&conn, &q.scope, g)? else {
            if q.goal_revision.is_some() {
                return Err(changed());
            }
            return Ok(None);
        };
        if q.goal_revision.as_ref() != Some(&goal.revision)
            || goal.language != language
            || goal.paused
            || !q.goal.is_empty()
            || !q.declarations.is_empty()
        {
            return Err(changed());
        }
        let scheduled = q.operation == "scheduled";
        if scheduled {
            let task = remote::status(&conn, &goal)?;
            schedule::claim_linked(&mut goal, q, runs::now()?, task.as_ref())?;
        } else if goal.schedule.is_some() && matches!(q.operation.as_str(), "generate" | "verify") {
            return Err(failure("PROJECT_SCHEDULE_REQUIRED"));
        }
        let op = q.operation.clone();
        if goal.pending.is_some()
            && op != "review"
            && !(goal.pending.as_deref() == Some("verify") && op == "verify")
        {
            return Err(failure("PROJECT_GOAL_PENDING"));
        }
        match op.as_str() {
            "generate" if goal.stage == "ready" => {
                if goal.used >= goal.budget {
                    return Err(failure("PROJECT_GOAL_BUDGET"));
                }
                q.goal = goal.objective.clone();
                q.declarations = goal.declarations.clone();
                q.operation = if q.declarations.is_empty() {
                    "code"
                } else {
                    "create"
                }
                .into();
            }
            "verify" if matches!(goal.stage.as_str(), "verify" | "failed" | "verified") => {
                q.operation = "check".into()
            }
            "review" if goal.proposal.is_some() || goal.pending.as_deref() == Some("generate") => {}
            "apply" if goal.stage == "review" => (),
            "rollback"
                if matches!(
                    goal.stage.as_str(),
                    "verify" | "verified" | "accepted" | "failed"
                ) => {}
            _ => return Err(changed()),
        }
        if op != "review" {
            resources::before_dispatch(&conn)?
        }
        Ok(Some(Self {
            conn,
            goal,
            op,
            scheduled,
        }))
    }
    pub(super) fn begin(&mut self) -> Result<Binding> {
        let g = &mut self.goal;
        if self.op != "review" {
            g.pending = Some(self.op.clone());
        }
        if self.op != "review" || self.scheduled {
            g.save(&self.conn, false)?;
        }
        Ok(Binding {
            id: g.id.clone(),
            snapshot: match self.op.as_str() {
                "generate" => Some(g.original.clone()),
                "verify" => g.published.clone(),
                _ => None,
            },
            suite: g.suite.clone(),
        })
    }
    pub(super) fn alive(&self) -> bool {
        self.conn
            .query_row(
                "SELECT 1 FROM project_goals WHERE workspace=?1 AND revision=?2",
                params![self.goal.workspace, self.goal.revision],
                |_| Ok(()),
            )
            .is_ok()
    }
    pub(super) fn reserve(&self) -> Result<bool> {
        if self.op != "generate" || self.goal.pending.as_deref() != Some("generate") {
            return Err(changed());
        }
        self.conn.execute("UPDATE project_goals SET used=used+1 WHERE workspace=?1 AND revision=?2 AND used<?3",
            params![self.goal.workspace,self.goal.revision,schedule::coding_limit(&self.goal)]).map(|n|n==1).map_err(storage)
    }
    pub(super) fn model_failure(&mut self, fault: ModelFault) -> Result<()> {
        if self.op != "generate"
            || self.goal.pending.as_deref() != Some("generate")
            || !fault.valid()
        {
            return Err(changed());
        }
        let g = &mut self.goal;
        let used: u32 = self
            .conn
            .query_row(
                "SELECT used FROM project_goals WHERE workspace=?1 AND revision=?2",
                params![g.workspace, g.revision],
                |r| r.get(0),
            )
            .map_err(storage)?;
        let calls = used.checked_sub(g.used).ok_or_else(changed)?;
        if calls == 0 && !fault.before_submission() && fault.phase != project_wire::Phase::Cleanup {
            return Err(changed());
        }
        g.used = used;
        g.pending = None;
        g.stage = "model_failed".into();
        g.model_issue = Some(Incident::new(fault, calls, false));
        g.save(&self.conn, false)
    }
    pub(super) fn fail(&mut self, code: &str) -> Result<()> {
        // A disconnected publication is never made ready for a second write.
        if self.op == "review" || self.op == "apply" || self.op == "rollback" {
            return Ok(());
        }
        let g = &mut self.goal;
        if code == "PROJECT_GOAL_BUDGET" {
            g.stage = "exhausted".into()
        } else if self.op == "generate"
            && !matches!(code, "PROJECT_CHANGED" | "DESK_BUSY" | "DESK_MODEL")
        {
            g.stage = "unresolved".into()
        }
        g.pending = None;
        g.save(&self.conn, false)
    }
    pub(super) fn finish(&mut self, r: &Report, suite: Option<&String>) -> Result<()> {
        let g = &mut self.goal;
        let current = hash(&r.files)?;
        if self.op == "verify" {
            if r.phase != "checked" || Some(&current) != g.published.as_ref() {
                return Err(changed());
            }
            let ok = r.baseline.success() && suite.is_some() && suite == g.suite.as_ref();
            g.stage = if ok { "verified" } else { "failed" }.into();
            g.verified = if ok { r.baseline.passed } else { 0 };
        } else if self.op == "generate" && r.phase == "unresolved" && current == g.original {
            g.stage = "unresolved".into()
        } else {
            let c = r.coding.as_ref().ok_or_else(changed)?;
            let patch = hash(&(&r.diff, &c))?;
            if c.goal != g.objective
                || g.proposal.as_ref().is_some_and(|v| v != &patch)
                || !valid_digest(&c.suite_sha256)
                || g.suite.as_ref().is_some_and(|v| v != &c.suite_sha256)
            {
                return Err(changed());
            }
            match (self.op.as_str(), r.phase.as_str()) {
                ("generate" | "review", "proposed")
                    if current == g.original && g.published.is_none() =>
                {
                    g.proposal = Some(patch);
                    g.suite = Some(c.suite_sha256.clone());
                    g.stage = "review".into()
                }
                ("apply" | "review", "applied")
                    if g.proposal.is_some()
                        && g.published.as_ref().is_none_or(|d| d == &current) =>
                {
                    if g.published.is_none() {
                        g.published = Some(current);
                        g.stage = "verify".into()
                    }
                }
                ("rollback", "reverted") if current == g.original => {
                    g.stage = "reverted".into();
                    g.assessment = None;
                    g.model_issue = None;
                }
                _ => return Err(changed()),
            }
        }
        g.pending = None;
        if self.scheduled && self.op == "review" {
            assessment::control(&self.conn, g, r, "role_draft", &fingerprint(r)?)?;
        }
        g.save(&self.conn, false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    pub(super) fn create(path: &Path) -> Result<Ticket> {
        let conn = db(path)?;
        let mut goal = Goal {
            linux_required: false,
            schedule: None,
            id: key(),
            revision: String::new(),
            workspace: key(),
            version: "1".into(),
            resource: key(),
            language: "dart".into(),
            objective: "fix".into(),
            declarations: String::new(),
            budget: 2,
            used: 0,
            stage: "ready".into(),
            pending: None,
            paused: false,
            passed: 0,
            failed: 1,
            verified: 0,
            original: digest("source"),
            suite: Some(digest("tests")),
            proposal: None,
            published: None,
            remote_id: None,
            assessment: None,
            model_issue: None,
        };
        goal.save(&conn, true)?;
        Ok(Ticket {
            scheduled: false,
            conn,
            goal,
            op: "generate".into(),
        })
    }
    #[test]
    fn linked_task_survives_revisions_but_not_stale_or_replaced_previews() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().map_err(storage)?)
            .map_err(storage)?;
        let mut ticket = create(dir.path())?;
        let id = ticket.goal.id.clone();
        let initial = ticket.goal.revision.clone();
        check_target(Some(&ticket.goal), Some(&id), &initial)?;
        ticket.begin()?;
        assert_eq!(ticket.goal.id, id);
        assert_ne!(ticket.goal.revision, initial);
        assert!(check_target(Some(&ticket.goal), Some(&id), &initial).is_err());
        let revision = ticket.goal.revision.clone();
        check_target(Some(&ticket.goal), Some(&id), &revision)?;
        assert!(check_target(Some(&ticket.goal), Some(&key()), &revision).is_err());
        assert!(check_target(None, Some(&id), &revision).is_err());
        check_target(None, None, "")?;
        assert_eq!(ticket.goal.used, 0);
        Ok(())
    }

    #[test]
    fn durable_budget_and_stale_dispatch() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().map_err(storage)?)
            .map_err(storage)?;
        let mut t = create(dir.path())?;
        let mut stale = t.goal.clone();
        t.begin()?;
        let conn = db(dir.path())?;
        assert!(stale.save(&conn, false).is_err());
        assert!(t.reserve()?);
        let second = Ticket {
            scheduled: false,
            conn,
            goal: t.goal.clone(),
            op: "generate".into(),
        };
        assert!(second.reserve()?);
        assert!(!t.reserve()?);
        t.fail("PROJECT_GOAL_BUDGET")?;
        assert!(!second.alive() && !second.reserve()?);
        drop(t);
        let (used, body): (u32, String) = db(dir.path())?
            .query_row("SELECT used,body FROM project_goals", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .map_err(storage)?;
        let restored: Goal = serde_json::from_str(&body).map_err(storage)?;
        assert_eq!(used, 2);
        assert_eq!(restored.stage, "exhausted");
        assert!(restored.pending.is_none());
        Ok(())
    }
    #[test]
    fn fault_after_admission_keeps_budget_and_rejects_duplicate_completion() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().map_err(storage)?)
            .map_err(storage)?;
        let mut t = create(dir.path())?;
        t.begin()?;
        let problem = ModelFault {
            phase: project_wire::Phase::Stream,
            cause: project_wire::Cause::Unavailable,
            status: Some(200),
            checks: 1,
        };
        assert!(t.model_failure(problem).is_err());
        assert!(t.reserve()?);
        t.model_failure(problem)?;
        assert!(t.reserve().is_err());
        assert!(t.model_failure(problem).is_err());
        let (used, body): (u32, String) = db(dir.path())?
            .query_row("SELECT used,body FROM project_goals", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .map_err(storage)?;
        let mut g: Goal = serde_json::from_str(&body).map_err(storage)?;
        g.used = used;
        g.validate()?;
        assert_eq!(used, 1);
        assert_eq!(g.stage, "model_failed");
        assert_eq!(g.model_issue.as_ref().ok_or_else(changed)?.calls, 1);
        assert!(!body.contains("http://") && !body.contains("prompt"));
        g.model_issue = None;
        assert!(g.validate().is_err());
        Ok(())
    }
    #[test]
    fn deletion_fences_late_worker_and_never_reinserts() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().map_err(storage)?)
            .map_err(storage)?;
        let mut t = create(dir.path())?;
        t.begin()?;
        forget(dir.path(), &t.goal.workspace)?;
        assert!(!t.alive() && !t.reserve()?);
        assert!(t.fail("DESK_TASK_FAILED").is_err());
        let n: i64 = t
            .conn
            .query_row("SELECT COUNT(*) FROM project_goals", [], |r| r.get(0))
            .map_err(storage)?;
        assert_eq!(n, 0);
        Ok(())
    }
}
