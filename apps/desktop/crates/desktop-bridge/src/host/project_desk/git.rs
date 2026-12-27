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

type HeadVersions = (String, Vec<Option<String>>);
fn receive_index(
    wire: &mut Wire,
    read: &WorkspaceGrant,
    keys: &[String],
) -> Result<Result<HeadVersions>> {
    if read.is_revoked() {
        return Err(lost());
    }
    wire.send(&Envelope {
        request: Request::IndexedSourceHead,
        goal: None,
    })
    .map_err(|_| lost())?;
    let mut sent = false;
    loop {
        let reply = wire
            .receive::<Reply<Report>>(Duration::from_secs(25), 512 * 1024)
            .map_err(|_| lost())?;
        if read.is_revoked() {
            return Err(lost());
        }
        match reply {
            Reply::Guard => wire.send(&true).map_err(|_| lost())?,
            Reply::IndexKeys if !sent => {
                wire.send(&keys).map_err(|_| lost())?;
                sent = true;
            }
            Reply::IndexedHead { head, versions }
                if sent
                    && head.len() == 40
                    && head.bytes().all(|b| b.is_ascii_hexdigit())
                    && versions.len() == keys.len()
                    && versions
                        .iter()
                        .flatten()
                        .all(|h| orange_protocol::valid_digest(h)) =>
            {
                return Ok(Ok((head, versions)));
            }
            Reply::Error(code) => {
                return Ok(Err(failure(match code.as_str() {
                    "LIMIT" => "DESK_GIT_LIMIT",
                    "CHANGED" => "PROJECT_CHANGED",
                    _ => "DESK_GIT_UNAVAILABLE",
                })));
            }
            _ => return Err(invalid()),
        }
    }
}

pub(crate) async fn compare_index(
    handle: String,
    project: String,
    scope: HostWorkspaceRef,
    id: String,
) -> Result<crate::api::checks::ProjectIndexDiff> {
    use crate::api::checks::{ProjectGitFile, ProjectIndexDiff};
    let (ticket, files) =
        crate::host::studio::index::files_for_git(handle.clone(), project, scope.clone()).await?;
    let (h, q, key) = (handle.clone(), scope.clone(), id.clone());
    let (mut wire, read) = crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&h)?;
        let read = grant(host, &q)?;
        if host.source_index.lock().map_err(|_| lost())?.generation != ticket {
            return Err(failure("PROJECT_CHANGED"));
        }
        let session = session(host, &key, &q)?;
        Ok((
            session.wire.take().ok_or_else(|| failure("DESK_BUSY"))?,
            read,
        ))
    })
    .await?;
    let keys = files.keys().map(digest).collect::<Vec<_>>();
    let (wire, reply) = worker(move || {
        let reply = receive_index(&mut wire, &read, &keys);
        (wire, reply)
    })
    .await?;
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let g = grant(host, &scope)?;
        let s = session(host, &id, &scope)?;
        let Ok(reply) = reply else {
            host.project_desk = None;
            return Err(lost());
        };
        s.wire = Some(wire);
        let (head, versions) = reply?;
        let mut result = ProjectIndexDiff {
            head,
            checked: files.len() as u32,
            modified: vec![],
            added: vec![],
        };
        for ((path, sha256), before) in files.into_iter().zip(versions) {
            let file = ProjectGitFile { path, sha256 };
            match before {
                None => result.added.push(file),
                Some(old) if old != file.sha256 => result.modified.push(file),
                _ => (),
            }
        }
        if host.source_index.lock().map_err(|_| lost())?.generation != ticket || g.is_revoked() {
            return Err(failure("PROJECT_CHANGED"));
        }
        Ok(result)
    })
    .await
}
