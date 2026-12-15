use super::super::{
    store::Work,
    workspace_wire::{Begin, Commit, MAX_FILE, MAX_OUTPUT, WorkspaceReceipt},
};
use super::*;
use axum::{body::Bytes, routing::put};
use std::process::Stdio;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub(super) fn routes() -> Router<Shared> {
    Router::new()
        .route("/v3/workspaces", post(begin))
        .route("/v3/workspaces/{id}", get(read).delete(delete))
        .route("/v3/workspaces/{id}/parts/{index}", put(part))
        .route("/v3/workspaces/{id}/commit", post(commit))
        .layer(DefaultBodyLimit::max(MAX_FILE as usize))
}
fn available(node: &Node) -> Result<()> {
    if node.closing || node.quarantined {
        return Err(Error::Busy);
    }
    Ok(())
}
async fn begin(
    State(shared): State<Shared>,
    h: HeaderMap,
    Json(req): Json<Begin>,
) -> Result<Json<WorkspaceReceipt>> {
    let n = shared.lock()?;
    available(&n)?;
    Ok(Json(n.store.begin_workspace(&n.peer(&h)?, &req, now()?)?))
}
async fn part(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route((id, index)): Route<(String, u32)>,
    body: Bytes,
) -> Result<Json<WorkspaceReceipt>> {
    let n = shared.lock()?;
    available(&n)?;
    Ok(Json(n.store.part(
        &n.peer(&h)?,
        &id,
        index,
        &body,
        now()?,
    )?))
}
async fn commit(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
    Json(req): Json<Commit>,
) -> Result<Json<WorkspaceReceipt>> {
    let n = shared.lock()?;
    available(&n)?;
    Ok(Json(n.store.commit_workspace(
        &n.peer(&h)?,
        &id,
        &req,
        now()?,
    )?))
}
async fn read(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<WorkspaceReceipt>> {
    let n = shared.lock()?;
    Ok(Json(n.store.workspace(&n.peer(&h)?, &id, now()?)?))
}
async fn delete(
    State(shared): State<Shared>,
    h: HeaderMap,
    Route(id): Route<String>,
) -> Result<Json<WorkspaceReceipt>> {
    let n = shared.lock()?;
    let peer = n.peer(&h)?;
    let r = n.store.delete_workspace(&peer, &id, now()?)?;
    if let Some(active) = &n.workspace
        && active.peer == peer
        && active.id == id
    {
        active.cancel.send_replace(true);
    }
    Ok(Json(r))
}

async fn execute(work: &Work, mut cancelled: watch::Receiver<bool>) -> (Option<String>, bool) {
    if *cancelled.borrow() || now().map_or(true, |t| t >= work.deadline) {
        return (None, true);
    }
    let Ok(exe) = std::env::current_exe() else {
        return (None, true);
    };
    let Ok(mut child) = tokio::process::Command::new(exe)
        .arg("--workspace-guest")
        .current_dir("/")
        .env_clear()
        .kill_on_drop(true)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return (None, true);
    };
    let io = async {
        let mut input = child.stdin.take()?;
        let mut pipe = child.stdout.take()?.take((MAX_OUTPUT + 1) as u64);
        input
            .write_all(&(work.module.len() as u32).to_le_bytes())
            .await
            .ok()?;
        input.write_all(&work.module).await.ok()?;
        input.write_all(&work.input).await.ok()?;
        drop(input);
        let mut data = Vec::new();
        pipe.read_to_end(&mut data).await.ok()?;
        if data.len() > MAX_OUTPUT {
            return None;
        }
        String::from_utf8(data).ok()
    };
    let allowance = work
        .deadline
        .saturating_sub(now().unwrap_or(work.deadline))
        .clamp(0, 5);
    let answer = tokio::select! {
        biased;
        _=cancelled.changed()=>None,
        v=timeout(Duration::from_secs(allowance as u64),io)=>v.ok().flatten(),
    };
    if answer.is_none() {
        let _ = child.start_kill();
    }
    match timeout(Duration::from_secs(1), child.wait()).await {
        Ok(Ok(status)) if status.success() && !*cancelled.borrow() => (answer, true),
        Ok(Ok(_)) => (None, true),
        _ => {
            let _ = child.start_kill();
            (
                None,
                matches!(
                    timeout(Duration::from_secs(1), child.wait()).await,
                    Ok(Ok(_))
                ),
            )
        }
    }
}
impl Shared {
    pub(super) fn dispatch_workspace(&self) -> Result<()> {
        let mut node = self.lock()?;
        if node.closing || node.quarantined || node.workspace.is_some() {
            return Ok(());
        }
        let Some(work) = node.store.claim_workspace(now()?)? else {
            return Ok(());
        };
        let (cancel, rx) = watch::channel(false);
        node.workspace = Some(Active {
            peer: work.peer.clone(),
            id: work.id.clone(),
            scheduled: false,
            cancel,
        });
        let state = self.clone();
        tokio::spawn(async move {
            let (answer, clean) = execute(&work, rx).await;
            if let Ok(mut n) = state.lock() {
                let recorded = now().and_then(|at| {
                    n.store
                        .finish_workspace(&work, answer.as_deref(), clean, at)
                });
                n.quarantined |= !clean || recorded.is_err();
                n.workspace = None;
            }
        });
        Ok(())
    }
}
