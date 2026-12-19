//! Independent read-only exchange. No access to plan, approval or model operations.
use super::*;
use crate::api::checks::ProjectGitView;

fn receive(wire: &mut Wire, read: &WorkspaceGrant) -> Result<Result<project_wire::Comparison>> {
    if read.is_revoked() {
        return Err(lost());
    }
    wire.send(&Envelope {
        request: Request::CompareHead,
        goal: None,
    })
    .map_err(|_| lost())?;
    loop {
        let reply = wire
            .receive::<Reply<Report>>(Duration::from_secs(25), 512 * 1024)
            .map_err(|_| lost())?;
        if read.is_revoked() {
            return Err(lost());
        }
        match reply {
            Reply::Guard => wire.send(&true).map_err(|_| lost())?,
            Reply::Comparison(view) if view.valid() => return Ok(Ok(view)),
            Reply::Error(code) => {
                return Ok(Err(failure(match code.as_str() {
                    "CHANGED" => "PROJECT_CHANGED",
                    "LIMIT" => "DESK_GIT_LIMIT",
                    _ => "DESK_GIT_UNAVAILABLE",
                })));
            }
            _ => return Err(invalid()),
        }
    }
}

pub(crate) async fn compare(
    handle: String,
    scope: HostWorkspaceRef,
    id: String,
) -> Result<ProjectGitView> {
    let (h, q, key) = (handle.clone(), scope.clone(), id.clone());
    let (mut wire, read) = crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&h)?;
        let read = grant(host, &q)?;
        let s = session(host, &key, &q)?;
        Ok((s.wire.take().ok_or_else(|| failure("DESK_BUSY"))?, read))
    })
    .await?;
    let (wire, reply) = worker(move || {
        let reply = receive(&mut wire, &read);
        (wire, reply)
    })
    .await?;
    crate::actor::call(handle.clone(), move |registry, rt| {
        let host = registry.current(&handle)?;
        let g = grant(host, &scope)?;
        let s = session(host, &id, &scope)?;
        let Ok(reply) = reply else {
            host.project_desk = None;
            return Err(lost());
        };
        s.wire = Some(wire);
        let view = reply?;
        rt.block_on(project_report::validate_files(&g, &s.language, &view.files))?;
        if g.is_revoked() {
            return Err(lost());
        }
        Ok(ProjectGitView {
            head: view.head,
            files: view
                .files
                .into_iter()
                .map(|(path, sha256)| crate::api::checks::ProjectGitFile { path, sha256 })
                .collect(),
            patch: view.patch,
        })
    })
    .await
}
