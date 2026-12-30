//! Project desk authority stays inside the native host. Commands wait off the
//! journal actor so a revoke or disconnect can fence a running operation.
use super::{
    project_schema::{Report, digest, safe_text},
    project_wire::{self, Envelope, Reply, Request, Wire},
    *,
};
use crate::api::{
    checks::{ProjectDeskRequest, ProjectDeskView, ProjectReportView},
    host::HostWorkspaceRef,
};
use std::{
    net::{Ipv4Addr, Shutdown, SocketAddr, TcpStream},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use workspace::WorkspaceGrant;
pub(crate) mod diagnosis;
mod git;
mod studio_link;
pub(crate) use studio_link::bind as bind_studio;
pub(crate) mod goals;
pub(crate) mod repair;
pub(crate) use git::{compare, compare_index};

type Result<T> = std::result::Result<T, BridgeError>;
pub(super) struct Session {
    id: String,
    token: String,
    workspace: String,
    language: String,
    coder: bool,
    stop: TcpStream,
    wire: Option<Wire>,
    review: Option<Report>,
    cases: Option<Vec<crate::api::checks::ProjectCaseResult>>,
    origin: Option<crate::api::studio::StudioToolScope>,
    suite: Option<String>,
    syncing: Arc<AtomicBool>,
}
impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.stop.shutdown(Shutdown::Both);
    }
}
pub(super) fn release(host: &mut Host, workspace: &str) {
    if host
        .project_desk
        .as_ref()
        .is_some_and(|s| s.workspace == workspace)
    {
        host.project_desk = None;
    }
}
fn lost() -> BridgeError {
    failure("DESK_DISCONNECTED")
}
fn invalid() -> BridgeError {
    failure("DESK_INVALID")
}
fn grant(h: &Host, s: &HostWorkspaceRef) -> Result<WorkspaceGrant> {
    selected_workspace_grant(h, &s.workspace_id, &s.permission_version, &s.session_token)
}
fn session<'a>(h: &'a mut Host, id: &str, scope: &HostWorkspaceRef) -> Result<&'a mut Session> {
    h.project_desk
        .as_mut()
        .filter(|d| {
            d.id == id && d.token == scope.session_token && d.workspace == scope.workspace_id
        })
        .ok_or_else(lost)
}
async fn worker<T: Send + 'static>(task: impl FnOnce() -> T + Send + 'static) -> Result<T> {
    let (tx, rx) = tokio::sync::oneshot::channel();
    std::thread::Builder::new()
        .name("orange-project-desk".into())
        .spawn(move || {
            let _ = tx.send(task());
        })
        .map_err(|_| lost())?;
    rx.await.map_err(|_| lost())
}
fn parse(code: &str) -> Result<(u16, [u8; 24])> {
    let (port, key) = code
        .strip_prefix("OA1-")
        .and_then(|v| v.split_once('-'))
        .ok_or_else(invalid)?;
    let port = port
        .parse::<u16>()
        .ok()
        .filter(|p| *p >= 1024)
        .ok_or_else(invalid)?;
    let mut secret = [0; 24];
    hex::decode_to_slice(key, &mut secret).map_err(|_| invalid())?;
    Ok((port, secret))
}
pub(crate) async fn pair(
    handle: String,
    scope: HostWorkspaceRef,
    code: String,
) -> Result<ProjectDeskView> {
    let (port, key) = parse(&code)?;
    let h = handle.clone();
    let s = scope.clone();
    let root = crate::actor::call(handle.clone(), move |registry, rt| {
        let host = registry.current(&h)?;
        let access = grant(host, &s)?;
        rt.block_on(project_report::listing(&access, "."))?;
        let view = host
            .journal
            .workspace(LOCAL_OWNER, &s.workspace_id)
            .map_err(workspace_error)?;
        let root = Path::new(&view.canonical_path);
        let stamp = project_wire::identity(root).map_err(|_| invalid())?;
        // The grant may still point to the original descriptor after a
        // rename. Pair only if the live path still names that exact object.
        let reopened = host
            .journal
            .open_workspace(LOCAL_OWNER, &s.workspace_id)
            .map_err(workspace_error)?;
        if reopened.resource_identity() != access.resource_identity()
            || stamp != project_wire::identity(root).map_err(|_| invalid())?
        {
            return Err(failure("WORKSPACE_IDENTITY_CHANGED"));
        }
        Ok(stamp)
    })
    .await?;
    let (wire, language, coder) = worker(move || -> std::io::Result<_> {
        let stream = TcpStream::connect_timeout(
            &SocketAddr::from((Ipv4Addr::LOCALHOST, port)),
            Duration::from_secs(3),
        )?;
        let mut wire = Wire::new(stream, &key, &root, false)?;
        wire.send(&"pair")?;
        match wire.receive::<Reply<Report>>(Duration::from_secs(5), 1024)? {
            Reply::Ready { language, coder }
                if matches!(language.as_str(), "rust" | "dart" | "python" | "typescript") =>
            {
                Ok((wire, language, coder))
            }
            _ => Err(std::io::ErrorKind::InvalidData.into()),
        }
    })
    .await?
    .map_err(|_| failure("DESK_PAIR_FAILED"))?;
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        grant(host, &scope)?;
        let id = Uuid::new_v4().to_string();
        host.project_desk = Some(Session {
            id: id.clone(),
            workspace: scope.workspace_id,
            token: scope.session_token,
            language: language.clone(),
            coder,
            stop: wire.stream.try_clone().map_err(|_| lost())?,
            wire: Some(wire),
            review: None,
            cases: None,
            origin: None,
            suite: None,
            syncing: Arc::new(AtomicBool::new(false)),
        });
        Ok(ProjectDeskView {
            id,
            language,
            coder,
        })
    })
    .await
}
pub(crate) async fn close(handle: String, id: String) -> Result<()> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        if host.project_desk.as_ref().is_some_and(|s| s.id == id) {
            host.project_desk = None;
        }
        Ok(())
    })
    .await
}

struct Access {
    read: WorkspaceGrant,
    flags: Vec<Arc<AtomicBool>>,
    ticket: Option<goals::Ticket>,
}
impl Access {
    fn valid(&self) -> bool {
        !self.read.is_revoked()
            && self.flags.iter().all(|v| v.load(Ordering::Acquire))
            && self.ticket.as_ref().is_none_or(goals::Ticket::alive)
    }
}
fn write_flags(
    h: &Host,
    q: &ProjectDeskRequest,
    g: &WorkspaceGrant,
    creating: bool,
) -> Result<Vec<Arc<AtomicBool>>> {
    let matches = |ws: &str, token: &String, expected: &Option<String>, identity: &str| {
        ws == q.scope.workspace_id
            && expected.as_ref() == Some(token)
            && identity == g.resource_identity()
    };
    let edit = h
        .editings
        .values()
        .find(|e| {
            matches(
                &e.workspace,
                &e.token,
                &q.editing_token,
                e.grant.resource_identity(),
            )
        })
        .ok_or_else(|| failure("DESK_NEED_EDIT"))?;
    let mut flags = vec![edit.available.clone()];
    if creating {
        let add = h
            .creations
            .values()
            .find(|e| {
                matches(
                    &e.workspace,
                    &e.token,
                    &q.creation_token,
                    e.grant.resource_identity(),
                )
            })
            .ok_or_else(|| failure("DESK_NEED_CREATE"))?;
        flags.push(add.available.clone());
    }
    Ok(flags)
}
fn fingerprint(report: &Report) -> Result<String> {
    serde_json::to_vec(report)
        .map(digest)
        .map_err(|_| invalid())
}
fn scope_request(
    rt: &tokio::runtime::Runtime,
    read: &WorkspaceGrant,
    q: &ProjectDeskRequest,
    review: Option<&Report>,
) -> Result<Request> {
    use project_schema::scope;
    if q.goal_revision.is_some() || q.editing_token.is_some() || q.creation_token.is_some() {
        return Err(invalid());
    }
    let patching = q.operation == "patch_set";
    let checked = if patching {
        let verified = review
            .filter(|r| {
                r.version == scope::VERSION && matches!(r.phase.as_str(), "checked" | "unresolved")
            })
            .ok_or_else(invalid)?;
        if !q.goal.is_empty()
            || fingerprint(verified)? != q.reviewed
            || verified.baseline.failed == 0
            || q.declarations.len() > 16000
        {
            return Err(invalid());
        }
        Some(verified)
    } else {
        None
    };
    let tests = if let Some(r) = checked {
        r.files
            .keys()
            .filter(|s| scope::test(s))
            .cloned()
            .collect::<Vec<_>>()
    } else {
        if !q.reviewed.is_empty() || !q.declarations.is_empty() || q.goal.len() > 2048 {
            return Err(invalid());
        }
        q.goal.lines().map(str::to_string).collect::<Vec<_>>()
    };
    let inputs = project_report::selected_inputs(rt, read, &tests)?;
    let hashes = inputs
        .iter()
        .map(|(path, text)| (path.clone(), digest(text)))
        .collect();
    let snapshot = scope::snapshot(&hashes);
    let patch = if let Some(r) = checked {
        if r.files != hashes {
            return Err(failure("PROJECT_CHANGED"));
        }
        let mut edits: Vec<scope::Replacement> =
            serde_json::from_str(&q.declarations).map_err(|_| invalid())?;
        for edit in &mut edits {
            if !scope::editable(&edit.key) || !inputs.contains_key(&edit.key) {
                return Err(invalid());
            }
            edit.key = digest(&edit.key);
        }
        let patch = scope::Patch {
            snapshot: snapshot.clone(),
            edits,
        };
        scope::replace(&inputs, &patch).ok_or_else(invalid)?;
        Some(patch)
    } else {
        None
    };
    let req = Request::FlutterSet {
        test_keys: tests.iter().map(digest).collect(),
        snapshot,
        patch,
    };
    if serde_json::to_vec(&req).map_err(|_| invalid())?.len() > 20 * 1024 {
        return Err(invalid());
    }
    Ok(req)
}

fn request(q: &ProjectDeskRequest, coder: bool) -> Result<Request> {
    let code = matches!(q.operation.as_str(), "code" | "create");
    let write = matches!(q.operation.as_str(), "apply" | "rollback");
    if (!code && !q.goal.is_empty())
        || (q.operation != "create" && !q.declarations.is_empty())
        || (!write
            && (!q.reviewed.is_empty() || q.creation_token.is_some() || q.editing_token.is_some()))
        || (code
            && (!coder || q.goal.trim().is_empty() || q.goal.len() > 800 || !safe_text(&q.goal)))
    {
        return Err(invalid());
    }
    Ok(match q.operation.as_str() {
        "check" => Request::Check,
        "review" => Request::Review,
        "code" => Request::Code {
            input: q.goal.clone(),
        },
        "create"
            if !q.declarations.trim().is_empty()
                && q.declarations.len() <= 7300
                && q.declarations.lines().count() <= 8
                && q.declarations.lines().all(safe_text) =>
        {
            Request::Create {
                input: format!("{}\n{}", q.goal, q.declarations),
            }
        }
        "apply" => Request::Apply {
            fingerprint: q.reviewed.clone(),
        },
        "rollback" => Request::Rollback {
            fingerprint: q.reviewed.clone(),
        },
        _ => return Err(invalid()),
    })
}
type Completion = Result<(Report, Option<String>, Vec<project_wire::CaseDelta>)>;
fn exchange(w: &mut Wire, req: &Envelope, permit: &mut Access) -> Result<Completion> {
    if !permit.valid() {
        return Err(lost());
    }
    w.send(req).map_err(|_| lost())?;
    loop {
        let reply = w
            .receive::<Reply<Report>>(Duration::from_secs(180), 512 * 1024)
            .map_err(|_| lost())?;
        if !permit.valid() {
            return Err(lost());
        }
        match reply {
            Reply::Guard => w.send(&true).map_err(|_| lost())?,
            Reply::Model => {
                if !matches!(req.request, Request::Code { .. } | Request::Create { .. }) {
                    return Err(invalid());
                }
                let accepted = permit
                    .ticket
                    .as_ref()
                    .map(goals::Ticket::reserve)
                    .transpose()?
                    .unwrap_or(true);
                w.send(&accepted).map_err(|_| lost())?;
            }
            Reply::ModelFailure(fault) => {
                if !fault.valid()
                    || !matches!(req.request, Request::Code { .. } | Request::Create { .. })
                {
                    return Err(invalid());
                }
                if let Some(t) = &mut permit.ticket {
                    t.model_failure(fault)?;
                }
                return Ok(Err(failure(fault.code())));
            }
            Reply::Done(mut r, suite, hints, changes) => {
                if !hints.is_empty() {
                    if suite.is_none()
                        || hints.len() > project_wire::MAX_CASE_HINTS
                        || hints.len()
                            != r.baseline.passed.saturating_add(r.baseline.failed) as usize
                        || hints.iter().filter(|(_, passed)| !*passed).count()
                            != r.baseline.failed as usize
                        || hints
                            .iter()
                            .any(|(id, _)| !orange_protocol::valid_digest(id))
                    {
                        return Err(invalid());
                    }
                    // Non-serialized field. The durable suite identity remains
                    // the digest of all exact runner IDs, not these hints.
                    r.baseline.cases = hints;
                }
                repair::feedback::validate(&req.request, &r, &changes)?;
                return Ok(Ok((r, suite, changes)));
            }
            Reply::Error(code) => {
                return Ok(Err(failure(match code.as_str() {
                    "BUDGET" => "PROJECT_GOAL_BUDGET",
                    "OTHER_GOAL" => "PROJECT_GOAL_CHANGED",
                    "PATCH" => "DESK_PATCH_INVALID",
                    "TYPESCRIPT" => "DESK_TYPESCRIPT",
                    "GREEN" => "DESK_GREEN",
                    "FLUTTER_SDK" => "DESK_FLUTTER_SDK",
                    "MODEL" => "DESK_MODEL",
                    "BUSY" => "DESK_BUSY",
                    "EMPTY" => "DESK_EMPTY",
                    "CHANGED" => "PROJECT_CHANGED",
                    "RECOVERY" => "DESK_RECOVERY",
                    _ => "DESK_TASK_FAILED",
                })));
            }
            Reply::Ready { .. }
            | Reply::Assessment { .. }
            | Reply::Comparison(_)
            | Reply::IndexKeys
            | Reply::IndexedHead { .. } => {
                return Err(invalid());
            }
        }
    }
}

pub(crate) async fn run(handle: String, q: ProjectDeskRequest) -> Result<ProjectReportView> {
    run_step(handle, q, None).await
}

async fn run_step(
    handle: String,
    q: ProjectDeskRequest,
    expected: Option<String>,
) -> Result<ProjectReportView> {
    run_with_policy(handle, q, expected, false).await
}

async fn run_with_policy(
    handle: String,
    mut q: ProjectDeskRequest,
    expected: Option<String>,
    refine: bool,
) -> Result<ProjectReportView> {
    if q.operation == "validate" {
        return crate::actor::call(handle.clone(), move |registry, rt| {
            let host = registry.current(&handle)?;
            let g = grant(host, &q.scope)?;
            if let Some(origin) = session(host, &q.session, &q.scope)?.origin.clone() {
                studio::delivery::repair_scope(
                    host,
                    &studio::db(&host.root)?,
                    &origin,
                    &q.scope.workspace_id,
                )?;
            }
            let s = session(host, &q.session, &q.scope)?;
            let r = s.review.as_ref().ok_or_else(invalid)?;
            if s.wire.is_none() || fingerprint(r)? != q.reviewed {
                return Err(invalid());
            }
            rt.block_on(project_report::validate_tree(&g, r))?;
            let mut view = project_report::view(r.clone(), q.reviewed);
            view.case_results = s.cases.clone();
            Ok(view)
        })
        .await;
    }
    let scope = q.scope.clone();
    let id = q.session.clone();
    let h = handle.clone();
    let (mut wire, req, mut permit, step) =
        crate::actor::call(handle.clone(), move |registry, rt| {
            let host = registry.current(&h)?;
            let read = grant(host, &q.scope)?;
            let s = session(host, &q.session, &q.scope)?;
            if s.wire.is_none() {
                return Err(failure("DESK_BUSY"));
            }
            let coder = s.coder;
            let language = s.language.clone();
            let mut ticket = goals::Ticket::prepare(&host.root, &mut q, &read, &language)?;
            if expected.is_some() && ticket.is_some() {
                return Err(invalid());
            }
            if ticket.is_some() && !coder && matches!(q.operation.as_str(), "code" | "create") {
                return Err(failure("DESK_MODEL"));
            }
            let s = session(host, &q.session, &q.scope)?;
            let req = if matches!(q.operation.as_str(), "repair" | "patch_sources") {
                let manual = q.operation == "patch_sources";
                if ticket.is_some()
                    || q.goal_revision.is_some()
                    || !q.goal.is_empty()
                    || manual == q.declarations.is_empty()
                    || q.declarations.len() > 16_000
                    || q.editing_token.is_some()
                    || q.creation_token.is_some()
                {
                    return Err(invalid());
                }
                let report = s
                    .review
                    .as_ref()
                    .filter(|r| {
                        let from_build = manual
                            && r.compilation_blocked()
                            && r.coding.is_none()
                            && matches!(r.version, 3 | 5 | project_schema::BUILD_REPORT)
                            && matches!(r.phase.as_str(), "checked" | "unresolved");
                        (from_build
                            || r.baseline.failed > 0
                                && (r.phase == "checked"
                                    && matches!(r.version, 1 | project_schema::SCRIPT_REPORT)
                                    || manual
                                        && r.phase == "unresolved"
                                        && r.version == project_schema::SOURCE_REPORT))
                            && r.language == language
                            && matches!(
                                language.as_str(),
                                "python" | "typescript" | "rust" | "dart"
                            )
                    })
                    .ok_or_else(invalid)?;
                if fingerprint(report)? != q.reviewed {
                    return Err(invalid());
                }
                let files = rt.block_on(project_report::checked_sources(
                    &read,
                    &language,
                    &report.files,
                ))?;
                let edits = if manual {
                    let mut items: Vec<project_schema::scope::Replacement> =
                        serde_json::from_str(&q.declarations).map_err(|_| invalid())?;
                    for item in &mut items {
                        if !files.contains_key(&item.key) {
                            return Err(invalid());
                        }
                        item.key = digest(&item.key);
                    }
                    project_schema::patch::replace(&files, &language, &items)
                        .ok_or_else(|| failure("DESK_PATCH_INVALID"))?;
                    Some(items)
                } else {
                    None
                };
                let snapshot = project_schema::scope::snapshot(&report.files);
                if report.compilation_blocked() {
                    Request::CompilePatch {
                        snapshot,
                        diagnostic: digest(&report.baseline.diagnostics),
                        edits: edits.ok_or_else(invalid)?,
                    }
                } else {
                    Request::Repair {
                        guided: expected.is_some() || refine,
                        snapshot,
                        suite: s.suite.clone().ok_or_else(invalid)?,
                        passed: report.baseline.passed,
                        failed: report.baseline.failed,
                        edits,
                    }
                }
            } else if matches!(q.operation.as_str(), "check_set" | "patch_set") {
                if ticket.is_some() {
                    return Err(invalid());
                }
                scope_request(rt, &read, &q, s.review.as_ref())?
            } else {
                request(&q, coder)?
            };
            let mut flags = vec![];
            if matches!(&req, Request::Apply { .. } | Request::Rollback { .. }) {
                let phase = if matches!(&req, Request::Apply { .. }) {
                    "proposed"
                } else {
                    "applied"
                };
                let r = s
                    .review
                    .as_ref()
                    .filter(|r| r.phase == phase)
                    .ok_or_else(invalid)?;
                if fingerprint(r)? != q.reviewed {
                    return Err(invalid());
                }
                rt.block_on(project_report::validate_tree(&read, r))?;
                let creating = r.coding.as_ref().is_some_and(|c| !c.created.is_empty());
                flags = write_flags(host, &q, &read, creating)?;
            }
            let origin = session(host, &q.session, &q.scope)?.origin.clone();
            if let Some(origin) = &origin {
                studio_link::before(host, origin, &q)?;
            }
            let step = if let Some(expected) = expected {
                Some(diagnosis::claim(
                    host,
                    origin.as_ref().ok_or_else(invalid)?,
                    &q,
                    &expected,
                )?)
            } else {
                None
            };
            let s = session(host, &q.session, &q.scope)?;
            let goal = ticket.as_mut().map(goals::Ticket::begin).transpose()?;
            s.review = None;
            s.cases = None;
            s.suite = None;
            Ok((
                s.wire.take().ok_or_else(lost)?,
                Envelope { request: req, goal },
                Access {
                    read,
                    flags,
                    ticket,
                },
                step,
            ))
        })
        .await?;
    let (wire, result, mut permit, req) = worker(move || {
        let result = exchange(&mut wire, &req, &mut permit);
        (wire, result, permit, req)
    })
    .await?;
    crate::actor::call(handle.clone(), move |registry, rt| {
        let host = registry.current(&handle)?;
        let access = grant(host, &scope)?;
        let s = session(host, &id, &scope)?;
        if !permit.valid() || result.is_err() {
            host.project_desk = None;
            return Err(lost());
        }
        s.wire = Some(wire);
        let (report, suite, changes) = match result? {
            Ok(value) => value,
            Err(e) => {
                if let Some(t) = &mut permit.ticket
                    && !e.code.starts_with("DESK_MODEL_")
                {
                    t.fail(&e.code)?
                }
                return Err(e);
            }
        };
        if let Request::CompilePatch {
            snapshot,
            diagnostic,
            ..
        } = &req.request
            && (project_schema::scope::snapshot(&report.files) != *snapshot
                || report.version != project_schema::BUILD_REPORT
                || digest(&report.baseline.diagnostics) != *diagnostic
                || !matches!(report.phase.as_str(), "unresolved" | "proposed")
                || report.attempts != 1)
        {
            return Err(invalid());
        }
        if let Request::Repair {
            snapshot,
            suite,
            passed,
            failed,
            edits,
            ..
        } = &req.request
        {
            if project_schema::scope::snapshot(&report.files) != *snapshot
                || !matches!(report.phase.as_str(), "proposed" | "unresolved")
                || report.version != project_schema::SOURCE_REPORT
                || report.scoped_suite.as_ref() != Some(suite)
                || (report.baseline.passed, report.baseline.failed) != (*passed, *failed)
                || (edits.is_some()
                    && if refine {
                        !(1..=repair::feedback::TRIALS).contains(&report.attempts)
                    } else {
                        report.attempts != 1
                    })
            {
                return Err(invalid());
            }
        }
        if let Request::FlutterSet {
            snapshot, patch, ..
        } = &req.request
        {
            if report.version != project_schema::scope::VERSION
                || project_schema::scope::snapshot(&report.files) != *snapshot
                || if patch.is_none() {
                    report.phase != "checked"
                } else {
                    !matches!(report.phase.as_str(), "proposed" | "unresolved")
                }
            {
                return Err(invalid());
            }
        } else if report.version == project_schema::scope::VERSION
            && (!matches!(
                req.request,
                Request::Review | Request::Apply { .. } | Request::Rollback { .. }
            ) || permit.ticket.is_some())
        {
            return Err(invalid());
        }
        if (report.version != project_schema::scope::VERSION && report.language != s.language)
            || !report.valid()
        {
            return Err(invalid());
        }
        rt.block_on(project_report::validate_tree(&access, &report))?;
        if !permit.valid() {
            return Err(lost());
        }
        if let Some(t) = &mut permit.ticket {
            t.finish(&report, suite.as_ref())?
        }
        let hash = fingerprint(&report)?;
        if let Some(origin) = s.origin.clone() {
            studio_link::after(
                host,
                &origin,
                &scope.workspace_id,
                &req.request,
                &report,
                &hash,
                step,
            )?;
        }
        let cases = repair::feedback::display(rt, &access, &report, changes)?;
        let s = session(host, &id, &scope)?;
        s.cases = cases.clone();
        s.suite = suite;
        s.review = Some(report.clone());
        let mut view = project_report::view(report, hash);
        view.case_results = cases;
        Ok(view)
    })
    .await
}
