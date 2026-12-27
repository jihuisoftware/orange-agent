//! A local write intent is always committed before native publication.
//! Only digests are retained. Opening a receipt cannot authorize a write.
use super::*;
use sha2::{Digest, Sha256};

pub(in crate::host::studio) fn install(c: &Connection) -> Result<()> {
    c.execute_batch(
        "CREATE TABLE IF NOT EXISTS studio_sales_outputs_v1(
          project TEXT NOT NULL REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
          session TEXT REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
          report TEXT NOT NULL, workbook TEXT NOT NULL, document TEXT NOT NULL,
          created INTEGER NOT NULL, confirmed INTEGER NOT NULL CHECK(confirmed IN (0,1)));
         CREATE UNIQUE INDEX IF NOT EXISTS studio_sales_identity_v1
           ON studio_sales_outputs_v1(project,coalesce(session,''),report);",
    )
    .map_err(storage)
}

fn active(guard: &Option<WorkspaceGrant>) -> Result<()> {
    if guard.as_ref().is_some_and(WorkspaceGrant::is_revoked) {
        return Err(failure("STUDIO_LOCKED"));
    }
    Ok(())
}

pub(super) fn reserve(
    c: &Connection,
    scope: &StudioToolScope,
    report: &str,
    pair: &SalesOutput,
) -> Result<()> {
    if hex::encode(Sha256::digest(report.as_bytes())) != pair.report
        || !orange_protocol::valid_digest(&pair.xlsx)
        || !orange_protocol::valid_digest(&pair.docx)
        || pair.xlsx == pair.docx
    {
        return Err(failure("SALES_MISMATCH"));
    }
    let count=c.execute(
        "INSERT OR IGNORE INTO studio_sales_outputs_v1(project,session,report,workbook,document,created,confirmed)
         VALUES(?,?,?,?,?,?,0)",
        params![scope.project_id,scope.session_id,pair.report,pair.xlsx,pair.docx,runs::now()?],
    ).map_err(storage)?;
    if count != 1 {
        return Err(failure("SALES_EXISTS"));
    }
    Ok(())
}

pub(crate) async fn list(handle: String, scope: StudioToolScope) -> Result<Vec<SalesDelivery>> {
    local(handle, move |h, c| {
        let grant = verify_scope(h, c, &scope)?;
        let mut q = c
            .prepare(
                "SELECT report,workbook,document,created,confirmed FROM studio_sales_outputs_v1
            WHERE project=? AND session IS ? ORDER BY confirmed,created DESC,rowid DESC",
            )
            .map_err(storage)?;
        let rows = q
            .query_map(params![scope.project_id, scope.session_id], |r| {
                Ok(SalesDelivery {
                    output: SalesOutput {
                        report: r.get(0)?,
                        xlsx: r.get(1)?,
                        docx: r.get(2)?,
                    },
                    created_unix: r.get::<_, i64>(3)?.to_string(),
                    confirmed: r.get(4)?,
                })
            })
            .map_err(storage)?
            .collect::<rusqlite::Result<Vec<_>>>()
            .map_err(storage)?;
        active(&grant)?;
        Ok(rows)
    })
    .await
}

fn acknowledge(c: &Connection, scope: &StudioToolScope, pair: &SalesOutput) -> Result<()> {
    ensure(
        c.execute(
            "UPDATE studio_sales_outputs_v1 SET confirmed=1 WHERE project=? AND session IS ?
        AND report=? AND workbook=? AND document=?",
            params![
                scope.project_id,
                scope.session_id,
                pair.report,
                pair.xlsx,
                pair.docx
            ],
        )
        .map_err(storage)?,
    )
}

pub(crate) async fn confirm(
    handle: String,
    scope: StudioToolScope,
    pair: SalesOutput,
) -> Result<()> {
    local(handle, move |h, c| {
        let grant = verify_scope(h, c, &scope)?;
        acknowledge(c, &scope, &pair)?;
        active(&grant)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ambiguous_write_stays_pending_until_both_files_match_the_same_session() {
        let d = tempfile::tempdir().unwrap();
        let root = d.path().canonicalize().unwrap();
        let c = db(&root).unwrap();
        let id = insert(&c, "personal", "sales").unwrap();
        let scope = StudioToolScope {
            project_id: "personal".into(),
            project_revision: "r".into(),
            session_id: Some(id.clone()),
            session_revision: Some("s".into()),
        };
        let pair = SalesOutput {
            report: hex::encode(Sha256::digest("review")),
            xlsx: "a".repeat(64),
            docx: "b".repeat(64),
        };
        assert!(reserve(&c, &scope, "wrong", &pair).is_err());
        reserve(&c, &scope, "review", &pair).unwrap();
        drop(c);
        let c = db(&root).unwrap();
        assert_eq!(
            reserve(&c, &scope, "review", &pair).unwrap_err().code,
            "SALES_EXISTS"
        );
        assert!(
            acknowledge(
                &c,
                &StudioToolScope {
                    session_id: None,
                    ..scope.clone()
                },
                &pair
            )
            .is_err()
        );
        assert!(
            acknowledge(
                &c,
                &scope,
                &SalesOutput {
                    docx: "c".repeat(64),
                    ..pair.clone()
                }
            )
            .is_err()
        );
        assert!(
            !c.query_row("SELECT confirmed FROM studio_sales_outputs_v1", [], |r| {
                r.get::<_, bool>(0)
            })
            .unwrap()
        );
        acknowledge(&c, &scope, &pair).unwrap();
        acknowledge(&c, &scope, &pair).unwrap();
        c.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [id])
            .unwrap();
        assert!(acknowledge(&c, &scope, &pair).is_err());
    }
}
