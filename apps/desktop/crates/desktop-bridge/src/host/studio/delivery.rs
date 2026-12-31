//! The session owns receipts, not copies of exported files or workspace diffs.
use super::*;
use sha2::{Digest, Sha256};

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch(
        "CREATE TABLE IF NOT EXISTS studio_deliveries_v1(
      id TEXT PRIMARY KEY,
      project TEXT NOT NULL REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
      session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      kind TEXT NOT NULL CHECK(kind IN ('markdown','repair')),
      digest TEXT NOT NULL, state TEXT NOT NULL, created INTEGER NOT NULL,
      UNIQUE(project,session,kind,digest));
      CREATE UNIQUE INDEX IF NOT EXISTS studio_last_repair ON studio_deliveries_v1(project,session)
        WHERE kind='repair';",
    )
    .map_err(storage)
}

fn session(scope: &StudioToolScope) -> Result<&str> {
    scope.session_id.as_deref().ok_or_else(changed)
}

fn markdown_digest(text: &str) -> Result<String> {
    if text.len() > 65536 || !text.starts_with("# 资料研究报告\n") || text.contains('\0') {
        return Err(invalid());
    }
    Ok(hex::encode(Sha256::digest(text.as_bytes())))
}

pub(crate) async fn reserve(
    handle: String,
    scope: StudioToolScope,
    content: String,
    attempt: Option<String>,
) -> Result<String> {
    let digest = markdown_digest(&content)?;
    local(handle, move |h,c| {
        let auth = tools::ToolAuthority::capture(h,c,Some(scope.clone()))?;
        let id = key();
        let count = c.execute(
            "INSERT INTO studio_deliveries_v1(id,project,session,kind,digest,state,created)
             VALUES(?,?,?,'markdown',?,'unknown',?) ON CONFLICT(project,session,kind,digest) DO NOTHING",
            params![id,scope.project_id,session(&scope)?,digest,runs::now()?],
        ).map_err(storage)?;
        if count != 1 { return Err(failure("REPORT_RECORDED")); }
        if let Some(attempt)=attempt{tasks::bind_research(c,&scope,&attempt,&id)?;}
        auth.check(h,c)?;
        Ok(id)
    }).await
}

pub(crate) async fn confirm(
    handle: String,
    scope: StudioToolScope,
    id: String,
    content: String,
) -> Result<()> {
    let digest = markdown_digest(&content)?;
    local(handle, move |h, c| {
        let auth = tools::ToolAuthority::capture(h, c, Some(scope.clone()))?;
        let n = c
            .execute(
                "UPDATE studio_deliveries_v1 SET state='completed'
             WHERE id=? AND project=? AND session=? AND kind='markdown' AND digest=?",
                params![id, scope.project_id, session(&scope)?, digest],
            )
            .map_err(storage)?;
        if n != 1 {
            return Err(failure("REPORT_MISMATCH"));
        }
        auth.check(h, c)
    })
    .await
}

pub(crate) async fn list(handle: String, scope: StudioToolScope) -> Result<Vec<StudioDelivery>> {
    local(handle,move |h,c| {
        let auth = tools::ToolAuthority::capture(h,c,Some(scope.clone()))?;
        let mut stmt=c.prepare(
            "SELECT * FROM (
               SELECT id,kind,digest,state,created FROM studio_deliveries_v1 WHERE project=?1 AND session=?2
               UNION ALL
               SELECT report,'sales',report,CASE WHEN confirmed THEN 'completed' ELSE 'unknown' END,created
               FROM studio_sales_outputs_v1 WHERE project=?1 AND session=?2)
             ORDER BY state='unknown' DESC,created DESC,id"
        ).map_err(storage)?;
        let rows=stmt.query_map(params![scope.project_id,session(&scope)?],|r| Ok(StudioDelivery {
            id:r.get(0)?,kind:r.get(1)?,digest:r.get(2)?,state:r.get(3)?,
            created_unix:r.get::<_,i64>(4)?.to_string(),
        })).map_err(storage)?.collect::<rusqlite::Result<Vec<_>>>().map_err(storage)?;
        auth.check(h,c)?;
        Ok(rows)
    }).await
}

#[cfg(target_os = "macos")]
pub(in crate::host) fn repair_scope(
    h: &Host,
    c: &Connection,
    scope: &StudioToolScope,
    workspace: &str,
) -> Result<()> {
    session(scope)?;
    let grant = verify_scope(h, c, scope)?.ok_or_else(changed)?;
    let matched: bool = c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM studio_projects_v1 WHERE id=? AND workspace=?)",
            params![scope.project_id, workspace],
            |r| r.get(0),
        )
        .map_err(storage)?;
    if !matched || grant.is_revoked() {
        return Err(changed());
    }
    Ok(())
}

#[cfg(target_os = "macos")]
pub(in crate::host) fn repair_state(
    c: &Connection,
    scope: &StudioToolScope,
) -> Result<Option<(String, String)>> {
    c.query_row(
        "SELECT digest,state FROM studio_deliveries_v1 WHERE project=? AND session=? AND kind='repair'",
        params![scope.project_id,session(scope)?],|r|Ok((r.get(0)?,r.get(1)?))
    ).optional().map_err(storage)
}

#[cfg(target_os = "macos")]
pub(in crate::host) fn record_repair(
    c: &Connection,
    scope: &StudioToolScope,
    digest: &str,
    state: &str,
) -> Result<()> {
    c.execute(
        "INSERT INTO studio_deliveries_v1(id,project,session,kind,digest,state,created)
         VALUES(?,?,?,'repair',?,?,?)
         ON CONFLICT(project,session) WHERE kind='repair'
         DO UPDATE SET digest=excluded.digest,state=excluded.state,created=excluded.created",
        params![
            key(),
            scope.project_id,
            session(scope)?,
            digest,
            state,
            runs::now()?
        ],
    )
    .map_err(storage)?;
    tasks::record_code(c, scope, digest)
}
