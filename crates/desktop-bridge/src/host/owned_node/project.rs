//! Grant-bound transfers. The desktop never interprets a supplied executable,
//! retries a commit, or writes remote bytes into a local project.
mod rust_test;
use super::super::project_report::cargo_inputs;
use super::super::{selected_workspace_grant, studio::allowed_file};
use super::workspace_wire::{
    Begin, Commit, FileSpec, MAX_FILE, MAX_INPUTS, MAX_OUTPUT, PROFILE, RUST_VM, Workspace,
    WorkspaceReceipt,
};
use super::workspace_wire::{CARGO_PIN, CARGO_PROFILE, CargoReport, cargo_snapshot};
use super::{
    Access, CLIENT_TTL, Host, Result, access, changed, db, digest, invalid, local, now, response,
    storage, transport, uuid4,
};
use crate::api::{
    host::HostWorkspaceRef,
    owned_node::{VirtualInput, VirtualProject},
};
#[cfg(target_os = "macos")]
use crate::host::project_desk::goals::remote;
use orange_agent_runtime::workspace::{WorkspaceGrant, WorkspaceRequest, WorkspaceResult};
use orange_protocol::tools::{ReadFileArgs, SearchFilesArgs};
use reqwest::Method;
use rusqlite::params;
use std::time::{Duration, Instant};

const _: () = assert!(
    super::workspace_wire::MEMORY == 4 * 1024 * 1024 && super::workspace_wire::FUEL == 10_000_000
);
const MODULE: &[u8] = include_bytes!("summary.wasm");
const PIN: &str = "4799be8ecea8ba69611d341ac6caeb2c5099a57f4ca568e3ed828c42ac09665a";
pub(crate) struct Pending {
    w: Workspace,
    scope: HostWorkspaceRef,
    issued: Instant,
    goal_revision: Option<String>,
}
pub(crate) enum Action {
    #[cfg(target_os = "macos")]
    Watch(crate::host::project_desk::goals::schedule::sync::Watch),
    Resume,
    Read,
    Execute(String),
    Delete(String),
}
struct Entry {
    id: String,
    peer: String,
    workspace: String,
    permission: String,
    proof: String,
    manifest: Option<String>,
    state: String,
    parts: u32,
    revision: i64,
}
impl Entry {
    fn from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            id: r.get(0)?,
            peer: r.get(1)?,
            workspace: r.get(2)?,
            permission: r.get(3)?,
            proof: r.get(4)?,
            manifest: r.get(5)?,
            state: r.get(6)?,
            parts: r.get(7)?,
            revision: r.get(8)?,
        })
    }
    fn public(&self) -> VirtualProject {
        // History has no workspace grant. Expose only the type, never project file hashes or logs.
        let native = self
            .manifest
            .as_deref()
            .and_then(|raw| serde_json::from_str::<Workspace>(raw).ok())
            .filter(|w| w.fingerprint() == self.proof && trusted_profile(w))
            .and_then(|w| w.vm_pin().map(str::to_owned));
        VirtualProject {
            id: self.id.clone(),
            peer: self.peer.clone(),
            workspace_id: self.workspace.clone(),
            permission_version: self.permission.clone(),
            fingerprint: self.proof.clone(),
            module_sha256: if native.is_some() {
                String::new()
            } else {
                PIN.into()
            },
            cargo: native.as_deref() == Some(CARGO_PIN),
            vm_sha256: native,
            test_summary: None,
            start_at: None,
            test_verdict: None,
            test_log: None,
            files: vec![],
            state: self.state.clone(),
            received: self.parts,
            expiry: None,
            approval: None,
            result: None,
            result_sha256: None,
        }
    }
    fn plan(&self, scope: &HostWorkspaceRef, a: &Access) -> Result<Workspace> {
        if self.workspace != scope.workspace_id || self.permission != scope.permission_version {
            return Err(changed());
        }
        let w: Workspace =
            serde_json::from_str(self.manifest.as_deref().ok_or_else(changed)?).map_err(storage)?;
        if !w.valid()
            || w.id != self.id
            || w.peer != self.peer
            || w.device != a.view.device
            || self.proof != w.fingerprint()
            || !trusted_profile(&w)
        {
            return Err(changed());
        }
        Ok(w)
    }
}
fn trusted_profile(w: &Workspace) -> bool {
    match w.vm_pin() {
        Some(pin) => pin == rust_test::PIN || (w.cargo() && pin == CARGO_PIN),
        None => {
            w.profile == PROFILE
                && w.module.sha256 == PIN
                && w.module.bytes == MODULE.len() as u32
                && digest(MODULE) == PIN
        }
    }
}
const SELECT: &str =
    "SELECT id,peer,workspace,permission,proof,manifest,state,parts,revision FROM virtual_projects";
fn grant(h: &Host, s: &HostWorkspaceRef) -> Result<WorkspaceGrant> {
    selected_workspace_grant(h, &s.workspace_id, &s.permission_version, &s.session_token)
}
fn ready(h: &Host, peer: &str) -> Result<Access> {
    let a = access(&db(h)?, peer)?;
    if a.view.state != "ready" {
        return Err(changed());
    }
    Ok(a)
}
fn eligible(path: &str) -> bool {
    allowed_file(path)
        && path.len() <= 160
        && path.split('/').count() <= 8
        && path
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-./".contains(&b))
}
pub(crate) async fn find(
    handle: String,
    s: HostWorkspaceRef,
    pattern: String,
) -> Result<Vec<String>> {
    let g = local(&handle, move |h| grant(h, &s)).await?;
    let request = WorkspaceRequest::SearchFiles(SearchFilesArgs {
        path: ".".into(),
        glob: pattern,
        limit: Some(160),
    });
    let r = g
        .execute(g.owner(), g.environment(), g.policy(), request)
        .await
        .map_err(|_| changed())?;
    let WorkspaceResult::SearchFiles(files) = r.result() else {
        return Err(changed());
    };
    if g.is_revoked() {
        return Err(changed());
    }
    Ok(files
        .paths
        .iter()
        .filter(|p| eligible(p))
        .cloned()
        .collect())
}
async fn read(g: &WorkspaceGrant, path: &str, expected: Option<&str>) -> Result<Vec<u8>> {
    if !eligible(path) || g.is_revoked() {
        return Err(changed());
    }
    let req = WorkspaceRequest::ReadFile(ReadFileArgs {
        path: path.into(),
        start_byte: None,
        max_bytes: Some(MAX_FILE),
        start_line: None,
        end_line: None,
        expected_sha256: expected.map(str::to_owned),
    });
    let reply = g
        .execute(g.owner(), g.environment(), g.policy(), req)
        .await
        .map_err(|_| changed())?;
    let WorkspaceResult::ReadFile(f) = reply.result() else {
        return Err(changed());
    };
    if g.is_revoked()
        || f.truncated
        || f.path != path
        || f.sha256 != digest(&f.content)
        || expected.is_some_and(|hash| hash != f.sha256)
    {
        return Err(changed());
    }
    Ok(f.content.as_bytes().to_vec())
}
async fn check(
    g: &WorkspaceGrant,
    w: &Workspace,
) -> Result<std::collections::BTreeMap<String, String>> {
    if w.cargo() {
        let files = cargo_inputs(g).await.map_err(|_| changed())?;
        if cargo_snapshot(&files).is_none()
            || files.len() != w.files.len() + 1
            || w.items().any(|f| {
                files
                    .get(&f.name)
                    .is_none_or(|data| data.len() != f.bytes as usize || digest(data) != f.sha256)
            })
        {
            return Err(changed());
        }
        // Only local, hash-checked manifests can identify the library targets
        // of an otherwise ambiguous guest transcript.
        return Ok(files
            .into_iter()
            .filter(|(p, _)| p == "Cargo.toml" || p.ends_with("/Cargo.toml"))
            .collect());
    }
    for f in w.items().skip(usize::from(w.vm_pin().is_none())) {
        read(g, &f.name, Some(&f.sha256)).await?;
    }
    Ok(Default::default())
}
fn descriptions(w: &Workspace) -> Vec<VirtualInput> {
    w.items()
        .skip(usize::from(w.vm_pin().is_none()))
        .map(|f| VirtualInput {
            path: f.name.clone(),
            bytes: f.bytes,
            sha256: f.sha256.clone(),
        })
        .collect()
}
pub(crate) async fn review(
    handle: String,
    peer: String,
    scope: HostWorkspaceRef,
    paths: Vec<String>,
    rust_delay: Option<u32>,
    cargo: bool,
    goal_revision: Option<String>,
) -> Result<VirtualProject> {
    if goal_revision.is_some() && (!cargo || !cfg!(target_os = "macos")) {
        return Err(invalid());
    }
    if cargo {
        if !paths.is_empty() || rust_delay.is_none_or(|delay| delay > 82800) {
            return Err(invalid());
        }
    } else if let Some(delay) = rust_delay {
        rust_test::selection(&paths, delay)?;
    } else if paths.is_empty() || paths.len() > MAX_INPUTS || digest(MODULE) != PIN {
        return Err(invalid());
    }
    let (p, s) = (peer.clone(), scope.clone());
    let (device, g) = local(&handle, move |h| {
        h.virtual_review = None;
        Ok((ready(h, &p)?.view.device, grant(h, &s)?))
    })
    .await?;
    let mut files = vec![];
    if cargo {
        let mut data = cargo_inputs(&g)
            .await
            .map_err(|_| super::failure("CARGO_LAYOUT"))?;
        cargo_snapshot(&data).ok_or_else(|| super::failure("CARGO_UNSUPPORTED"))?;
        let root = data.remove("Cargo.toml").ok_or_else(invalid)?;
        for (name, body) in std::iter::once(("Cargo.toml".to_string(), root)).chain(data) {
            files.push(FileSpec {
                name,
                bytes: body.len() as u32,
                sha256: digest(body),
            });
        }
    }
    for path in paths {
        let bytes = read(&g, &path, None).await?;
        if rust_delay.is_some() && bytes.contains(&0) {
            return Err(invalid());
        }
        files.push(FileSpec {
            name: path,
            bytes: bytes.len() as u32,
            sha256: digest(bytes),
        });
    }
    local(&handle, move |h| {
        grant(h, &scope)?;
        if g.is_revoked() || ready(h, &peer)?.view.device != device {
            return Err(changed());
        }
        let at = now()?;
        let start_at = at + i64::from(rust_delay.unwrap_or(0));
        let (profile, module, required) = if cargo {
            (CARGO_PROFILE.to_owned(), files.remove(0), String::new())
        } else if rust_delay.is_some() {
            (
                format!("{RUST_VM}{}", rust_test::PIN),
                files.remove(0),
                String::new(),
            )
        } else {
            (
                PROFILE.to_owned(),
                FileSpec {
                    name: "program.wasm".into(),
                    bytes: MODULE.len() as u32,
                    sha256: PIN.into(),
                },
                "total files=".into(),
            )
        };
        let w = Workspace {
            id: uuid::Uuid::new_v4().to_string(),
            peer,
            device,
            profile,
            module,
            files,
            required,
            approve_by: super::approval_deadline(at),
            start_at,
            deadline: start_at + 3600,
        };
        if !w.valid() {
            return Err(invalid());
        }
        #[cfg(target_os = "macos")]
        if let Some(rev) = &goal_revision {
            remote::preview(&db(h)?, &scope, &g, &w, rev)?
        }
        let view = VirtualProject {
            id: w.id.clone(),
            peer: w.peer.clone(),
            workspace_id: scope.workspace_id.clone(),
            permission_version: scope.permission_version.clone(),
            fingerprint: w.fingerprint(),
            module_sha256: w.module.sha256.clone(),
            vm_sha256: w.vm_pin().map(str::to_owned),
            cargo,
            test_summary: None,
            start_at: Some(w.start_at.to_string()),
            test_verdict: None,
            test_log: None,
            files: descriptions(&w),
            state: "review".into(),
            received: 0,
            expiry: Some(w.approve_by.to_string()),
            approval: Some(w.approval("upload")),
            result: None,
            result_sha256: None,
        };
        h.virtual_review = Some(Pending {
            w,
            scope,
            issued: Instant::now(),
            goal_revision,
        });
        Ok(view)
    })
    .await
}
pub(crate) async fn discard(handle: String, id: String) -> Result<()> {
    local(&handle, move |h| {
        if h.virtual_review.as_ref().is_some_and(|v| v.w.id == id) {
            h.virtual_review = None;
        }
        Ok(())
    })
    .await
}
fn request(a: &Access, method: Method, suffix: &str) -> Result<reqwest::RequestBuilder> {
    Ok(transport(&a.view.endpoint, &a.cert, &a.view.device)?
        .request(method, format!("{}/v3/workspaces{suffix}", a.view.endpoint))
        .bearer_auth(&a.key))
}
pub(crate) async fn begin(handle: String, id: String, approval: String) -> Result<VirtualProject> {
    let (pending, g) = local(&handle, move |h| {
        if h.virtual_review.as_ref().is_none_or(|p| p.w.id != id) {
            return Err(changed());
        }
        let p = h.virtual_review.take().ok_or_else(changed)?;
        if p.issued.elapsed() >= Duration::from_secs(CLIENT_TTL as u64)
            || p.w.approve_by <= now()?
            || approval != p.w.approval("upload")
        {
            return Err(changed());
        }
        let g = grant(h, &p.scope)?;
        Ok((p, g))
    })
    .await?;
    check(&g, &pending.w).await?;
    let (w, s) = (pending.w.clone(), pending.scope.clone());
    let revision = pending.goal_revision;
    let a = local(&handle, move |h| {
        grant(h, &s)?;
        let a = ready(h, &w.peer)?;
        if a.view.device != w.device || w.approve_by <= now()? || g.is_revoked() {
            return Err(changed());
        }
        let mut conn = db(h)?;
        let tx = conn.transaction().map_err(storage)?;
        if let Some(_rev) = revision {
            #[cfg(target_os = "macos")]
            remote::bind(&tx, &s, &g, &w, &_rev)?;
            #[cfg(not(target_os = "macos"))]
            return Err(invalid());
        }
        tx.execute(
            "INSERT INTO virtual_projects(id,peer,workspace,permission,proof,manifest,state)
           VALUES(?,?,?,?,?,?,'uploading')",
            params![
                w.id,
                w.peer,
                s.workspace_id,
                s.permission_version,
                w.fingerprint(),
                serde_json::to_string(&w).map_err(storage)?
            ],
        )
        .map_err(storage)?;
        tx.commit().map_err(storage)?;
        Ok(a)
    })
    .await?;
    let id = pending.w.id.clone();
    let req = Begin {
        approval: pending.w.approval("upload"),
        workspace: pending.w,
    };
    let r: WorkspaceReceipt = match response(request(&a, Method::POST, "")?.json(&req)).await {
        Ok(value) => value,
        Err(error) if matches!(error.code.as_str(), "OWNED_DENIED" | "OWNED_NOT_FOUND") => {
            // A definitive refusal precedes any file transfer. Keep ambiguous requests recoverable.
            local(&handle,move|h|{
                let mut conn=db(h)?;
                let tx=conn.transaction().map_err(storage)?;
                if tx.execute("DELETE FROM virtual_projects WHERE id=? AND revision=0 AND parts=0 AND state='uploading'",[&id]).map_err(storage)?==1{
                    tx.execute("DELETE FROM virtual_goal_links WHERE id=?",[id]).map_err(storage)?;
                }
                tx.commit().map_err(storage)?;
                Ok(())
            }).await?;
            return Err(error);
        }
        Err(error) => return Err(error),
    };
    verify(&r, &req.workspace)?;
    act(handle, id, Some(pending.scope), Action::Resume).await
}
pub(crate) async fn list(handle: String, peer: String) -> Result<Vec<VirtualProject>> {
    local(&handle, move |h| {
        ready(h, &peer)?;
        let db = db(h)?;
        let mut stmt = db
            .prepare(&format!(
                "{SELECT} WHERE peer=? AND state!='deleted' ORDER BY rowid DESC LIMIT 100"
            ))
            .map_err(storage)?;
        stmt.query_map([peer], |row| Ok(Entry::from_row(row)?.public()))
            .map_err(storage)?
            .collect::<rusqlite::Result<_>>()
            .map_err(storage)
    })
    .await
}
fn verify(r: &WorkspaceReceipt, w: &Workspace) -> Result<()> {
    if r.id != w.id
        || r.peer != w.peer
        || r.device != w.device
        || r.fingerprint != w.fingerprint()
        || !matches!(
            r.state.as_str(),
            "uploading"
                | "queued"
                | "running"
                | "completed"
                | "failed"
                | "unknown"
                | "expired"
                | "deleted"
        )
        || r.received.iter().any(|&i| i as usize > w.files.len())
        || r.received.windows(2).any(|s| s[0] >= s[1])
        || (r.state == "completed") != r.result.is_some()
        || r.result.as_ref().map(digest) != r.sha256
        || r.result
            .as_ref()
            .is_some_and(|v| v.len() > MAX_OUTPUT || !v.contains(&w.required) || v.contains('\0'))
        || (r.result.is_some()
            && (r.expires <= now()? || r.expires > w.deadline.saturating_add(86400)))
    {
        return Err(changed());
    }
    Ok(())
}
pub(crate) async fn act(
    handle: String,
    id: String,
    scope: Option<HostWorkspaceRef>,
    action: Action,
) -> Result<VirtualProject> {
    if !uuid4(&id) {
        return Err(invalid());
    }
    let (key, s, deleting, commit) = (
        id.clone(),
        scope.clone(),
        if let Action::Delete(p) = &action {
            Some(p.clone())
        } else {
            None
        },
        matches!(action, Action::Execute(_)),
    );
    #[cfg(target_os = "macos")]
    let observer = match &action {
        Action::Watch(w) => Some(w.clone()),
        _ => None,
    };
    let (mut entry, a, source) = local(&handle, move |h| {
        #[cfg(target_os = "macos")]
        if let Some(w) = observer
            && w.check(h, s.as_ref().ok_or_else(changed)?)? != key
        {
            return Err(changed());
        }
        let db = db(h)?;
        let mut entry = db
            .query_row(&format!("{SELECT} WHERE id=?"), [&key], Entry::from_row)
            .map_err(storage)?;
        let a = ready(h, &entry.peer)?;
        let source = if let Some(p) = deleting {
            if entry.peer != p {
                return Err(changed());
            }
            None
        } else {
            if matches!(entry.state.as_str(), "deleting" | "deleted") {
                return Err(changed());
            }
            let s = s.ok_or_else(changed)?;
            let w = entry.plan(&s, &a)?;
            let g = grant(h, &s)?;
            #[cfg(target_os = "macos")]
            remote::guard(&db, &s, &g, &w)?;
            Some((w, g))
        };
        if commit && entry.state != "ready" {
            return Err(changed());
        }
        if source.is_none() {
            db.execute(
                "UPDATE virtual_projects SET state='deleting',revision=revision+1 WHERE id=?",
                [&key],
            )
            .map_err(storage)?;
            entry.revision += 1;
        }
        Ok((entry, a, source))
    })
    .await?;
    let path = format!("/{id}");
    let mut view = entry.public();
    let mut _manifests = std::collections::BTreeMap::new();
    if let Some((w, g)) = source {
        check(&g, &w).await?;
        let mut r = if let Action::Execute(proof) = &action {
            if proof != &w.approval("execute") {
                return Err(changed());
            }
            let (key, s, revision) = (
                id.clone(),
                scope.clone().ok_or_else(changed)?,
                entry.revision,
            );
            let _current = w.clone();
            local(&handle,move|h|{
                let _live=grant(h,&s)?;
                let conn=db(h)?;
                #[cfg(target_os="macos")]
                remote::guard(&conn,&s,&_live,&_current)?;
                if conn.execute("UPDATE virtual_projects SET state='unconfirmed',revision=revision+1 WHERE id=? AND revision=? AND state='ready'
                  AND EXISTS(SELECT 1 FROM owned_peers WHERE peer=virtual_projects.peer AND state='ready')",params![key,revision]).map_err(storage)?!=1{return Err(changed());}
                Ok(())
            }).await?;
            entry.revision += 1;
            if g.is_revoked() {
                return Err(changed());
            }
            response(
                request(&a, Method::POST, &format!("{path}/commit"))?.json(&Commit {
                    approval: proof.clone(),
                }),
            )
            .await?
        } else {
            response(request(&a, Method::GET, &path)?).await?
        };
        verify(&r, &w)?;
        if matches!(action, Action::Resume) && r.state == "uploading" && entry.state == "uploading"
        {
            for (index, f) in w.items().enumerate() {
                if r.received.contains(&(index as u32)) {
                    continue;
                }
                let data = if w.cargo() && f.name == "Cargo.lock" {
                    super::super::project_report::locked_file(&g, &f.sha256)
                        .await
                        .map_err(|_| changed())?
                } else if index == 0 && w.vm_pin().is_none() {
                    MODULE.to_vec()
                } else {
                    read(&g, &f.name, Some(&f.sha256)).await?
                };
                if g.is_revoked() {
                    return Err(changed());
                }
                let (key, s, revision) = (
                    id.clone(),
                    scope.clone().ok_or_else(changed)?,
                    entry.revision,
                );
                let _current = w.clone();
                local(&handle,move|h|{
                    let _live=grant(h,&s)?;
                    let conn=db(h)?;
                    #[cfg(target_os="macos")]
                    remote::guard(&conn,&s,&_live,&_current)?;
                    if !conn.query_row("SELECT EXISTS(SELECT 1 FROM virtual_projects v JOIN owned_peers p ON v.peer=p.peer
                      WHERE v.id=? AND v.revision=? AND v.state='uploading' AND p.state='ready')",
                      params![key,revision],|row|row.get::<_,bool>(0)).map_err(storage)?{return Err(changed());}
                    Ok(())
                }).await?;
                r = response(
                    request(&a, Method::PUT, &format!("{path}/parts/{index}"))?.body(data),
                )
                .await?;
                verify(&r, &w)?;
                if !r.received.contains(&(index as u32)) {
                    return Err(changed());
                }
            }
        }
        _manifests = check(&g, &w).await?;
        let mut state = r.state;
        if !permitted(&entry.state, &state, commit) {
            return Err(changed());
        }
        if state == "uploading" && entry.state == "unconfirmed" {
            state = "unconfirmed".into();
        }
        if state == "uploading" && r.received.len() == w.files.len() + 1 {
            state = "ready".into();
            view.approval = Some(w.approval("execute"));
        }
        view.files = descriptions(&w);
        view.module_sha256 = w.module.sha256.clone();
        view.vm_sha256 = w.vm_pin().map(str::to_owned);
        view.start_at = Some(w.start_at.to_string());
        if w.vm_pin().is_some()
            && let Some(body) = r.result.as_deref()
        {
            if w.cargo() {
                let r: CargoReport = serde_json::from_str(body).map_err(|_| changed())?;
                let verified = CargoReport::from_guest(r.compile_exit, r.test_exit, r.log.clone())
                    .ok_or_else(changed)?;
                if r != verified {
                    return Err(changed());
                }
                if r.test_exit != -1 {
                    view.test_summary = Some(format!(
                        "通过 {} · 失败 {} · 跳过 {}",
                        r.passed, r.failed, r.ignored
                    ));
                }
                view.test_verdict = Some(r.verdict);
                view.test_log = Some(r.log);
            } else {
                let report = rust_test::report(body)?;
                view.test_verdict = Some(report.verdict);
                view.test_log = Some(report.log);
            }
        }
        view.received = r.received.len() as u32;
        view.state = state;
        view.result = r.result;
        view.result_sha256 = r.sha256;
        view.expiry = Some(r.expires.to_string());
    } else {
        let r: WorkspaceReceipt = response(request(&a, Method::DELETE, &path)?).await?;
        if r.id != id
            || r.peer != entry.peer
            || r.fingerprint != entry.proof
            || r.device != a.view.device
            || r.state != "deleted"
            || r.result.is_some()
        {
            return Err(changed());
        }
        view.state = "deleted".into();
    }
    local(&handle,move|h|{
        let mut conn=db(h)?;
        let tx=conn.transaction().map_err(storage)?;
        #[cfg(target_os="macos")]
        if let Action::Watch(w)=&action && w.check_in(h,scope.as_ref().ok_or_else(changed)?,&tx)?!=id {
            return Err(changed());
        }
        if let Some(s)=scope {
            let _live=grant(h,&s)?;
            #[cfg(target_os="macos")]
            remote::record(&tx,&s,&_live,&view,&_manifests)?;
        }
        let removed=view.state=="deleted";
        if tx.execute("UPDATE virtual_projects SET state=?1,parts=?2,revision=revision+1,manifest=CASE WHEN ?3 THEN NULL ELSE manifest END
          WHERE id=?4 AND revision=?5 AND EXISTS(SELECT 1 FROM owned_peers WHERE peer=?6 AND state='ready')",
          params![view.state,view.received,removed,view.id,entry.revision,view.peer]).map_err(storage)?!=1{return Err(changed());}
        if removed{tx.execute("UPDATE virtual_goal_links SET verdict=NULL,sha=NULL,expires=NULL WHERE id=?",[&view.id]).map_err(storage)?;}
        tx.commit().map_err(storage)?;
        Ok(view)
    }).await
}

fn permitted(old: &str, next: &str, commit: bool) -> bool {
    if matches!(next, "expired" | "deleted") {
        return true;
    }
    match old {
        "uploading" => next == "uploading",
        "ready" if !commit => next == "uploading",
        "ready" | "queued" => matches!(
            next,
            "queued" | "running" | "completed" | "failed" | "unknown"
        ),
        "running" => matches!(next, "running" | "completed" | "failed" | "unknown"),
        "unconfirmed" => true,
        "completed" | "failed" | "unknown" => old == next,
        _ => false,
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn state_does_not_grant_execution_or_resurrect_content() {
        for state in [
            "uploading",
            "ready",
            "unknown",
            "expired",
            "failed",
            "deleted",
            "deleting",
        ] {
            assert!(!permitted(state, "completed", false));
        }
        assert!(permitted("ready", "completed", true));
        assert!(permitted("unconfirmed", "completed", false));
        assert!(!permitted("completed", "uploading", false));
        assert!(!permitted("running", "queued", false));
        assert!(!eligible("../src/main.rs"));
        assert!(!eligible(".env"));
    }
}
