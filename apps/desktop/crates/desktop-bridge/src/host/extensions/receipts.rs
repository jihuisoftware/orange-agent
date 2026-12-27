//! Local tool receipts share the studio journal. A scope is never inferred
//! from the currently selected tab, and deleting a session removes its rows.
use super::*;

pub(super) fn install(c: &Connection) -> Result<()> {
    for (column, definition) in [
        ("origin_pin", "TEXT"),
        (
            "project",
            "TEXT REFERENCES studio_projects_v1(id) ON DELETE CASCADE",
        ),
        (
            "session",
            "TEXT REFERENCES studio_sessions_v1(id) ON DELETE CASCADE",
        ),
    ] {
        if !c
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM pragma_table_info('extension_calls_v1') WHERE name=?)",
                [column],
                |r| r.get::<_, bool>(0),
            )
            .map_err(storage)?
        {
            c.execute_batch(&format!(
                "ALTER TABLE extension_calls_v1 ADD COLUMN {column} {definition}"
            ))
            .map_err(storage)?;
        }
    }
    c.execute_batch("CREATE INDEX IF NOT EXISTS extension_by_scope_v1 ON extension_calls_v1(project,session,pin,issued)").map_err(storage)
}

fn keys(scope: Option<&StudioToolScope>) -> (Option<&str>, Option<&str>) {
    (
        scope.map(|s| s.project_id.as_str()),
        scope.and_then(|s| s.session_id.as_deref()),
    )
}

// Called only inside the transaction which rechecks the session and grant.
// Never age out unknown outcomes as a side effect of a later successful call.
pub(super) fn reserve(
    tx: &rusqlite::Transaction<'_>,
    id: &str,
    pin: &str,
    rev: &str,
    scope: Option<&StudioToolScope>,
) -> Result<()> {
    let (project, session) = keys(scope);
    let n=tx.execute(
        "INSERT INTO extension_calls_v1(id,pin,revision,issued,state,project,session)
         SELECT ?1,?2,?3,?4,'unknown',?5,?6
         WHERE EXISTS (SELECT 1 FROM extension_inventory WHERE pin=?2 AND revision=?3 AND enabled=1)",
        params![id,pin,rev,runs::now()?,project,session],
    ).map_err(storage)?;
    if n != 1 {
        return Err(changed());
    }
    tx.execute(
        "DELETE FROM extension_calls_v1 WHERE rowid IN
          (SELECT rowid FROM extension_calls_v1 WHERE pin=?1 AND project IS ?2 AND session IS ?3
           AND state!='unknown' ORDER BY rowid DESC LIMIT -1 OFFSET 39)",
        params![pin, project, session],
    )
    .map_err(storage)?;
    Ok(())
}

pub(crate) async fn history(
    handle: String,
    pin: String,
    scope: Option<StudioToolScope>,
) -> Result<Vec<ExtensionEvent>> {
    local(&handle, move |h| {
        let mut c = db(h)?;
        let tx = c.transaction().map_err(storage)?;
        read(&tx, &pin)?;
        let authority = ToolAuthority::capture(h, &tx, scope)?;
        let (project, session) = keys(authority.scope());
        let mut q = tx
            .prepare(
                "SELECT id,state,issued,coalesce(origin_pin,pin)
            FROM extension_calls_v1 WHERE pin=?1 AND project IS ?2 AND session IS ?3
            ORDER BY rowid DESC LIMIT 40",
            )
            .map_err(storage)?;
        let rows = q
            .query_map(params![pin, project, session], |r| {
                Ok(ExtensionEvent {
                    id: r.get(0)?,
                    pin: r.get(3)?,
                    state: r.get(1)?,
                    issued_unix: r.get::<_, i64>(2)?.to_string(),
                })
            })
            .map_err(storage)?
            .collect::<rusqlite::Result<_>>()
            .map_err(storage)?;
        authority.check(h, &tx)?;
        Ok(rows)
    })
    .await
}

pub(crate) async fn tool_history(
    handle: String,
    scope: StudioToolScope,
) -> Result<Vec<StudioToolEvent>> {
    local(&handle,move|h|{
        let mut c=db(h)?;
        let tx=c.transaction().map_err(storage)?;
        let authority=ToolAuthority::capture(h,&tx,Some(scope))?;
        let (project,session)=keys(authority.scope());
        let mut q=tx.prepare(
           "SELECT id,kind,name,pin,state,issued FROM (
             SELECT a.id,'mcp' AS kind,i.name,coalesce(a.origin_pin,a.pin) AS pin,a.state,a.issued
              FROM extension_calls_v1 a JOIN extension_inventory i ON i.pin=a.pin
              WHERE a.project=?1 AND a.session IS ?2
             UNION ALL
             SELECT report,'sales','sales',NULL,CASE WHEN confirmed THEN 'completed' ELSE 'unknown' END,created
              FROM studio_sales_outputs_v1 WHERE project=?1 AND session IS ?2
             UNION ALL
             SELECT id,'flow','flow',NULL,state,created
              FROM studio_extension_flows_v1 WHERE project=?1 AND session IS ?2
           ) ORDER BY state='unknown' DESC, issued DESC, id LIMIT 80").map_err(storage)?;
        let rows=q.query_map(params![project,session],|r|Ok(StudioToolEvent{
            id:r.get(0)?,kind:r.get(1)?,name:r.get(2)?,pin:r.get(3)?,state:r.get(4)?,issued_unix:r.get::<_,i64>(5)?.to_string(),
        })).map_err(storage)?.collect::<rusqlite::Result<_>>().map_err(storage)?;
        authority.check(h,&tx)?;
        Ok(rows)
    }).await
}
