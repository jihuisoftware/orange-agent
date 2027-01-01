//! Explicit project-scoped routing hints. A fingerprint cannot grant access
//! to a model. Live availability and identity are checked again on dispatch.
use super::*;

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch(
        "CREATE TABLE IF NOT EXISTS studio_route_choices_v1(
        project TEXT NOT NULL REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
        purpose TEXT NOT NULL,
        identity TEXT NOT NULL CHECK(length(identity)=64),
        PRIMARY KEY(project,purpose)) WITHOUT ROWID;",
    )
    .map_err(storage)
}

fn choice(
    c: &Connection,
    project: &str,
    purpose: &str,
    action: &str,
    expected: Option<&str>,
    next: Option<&str>,
) -> Result<Option<String>> {
    if !matches!(
        purpose,
        "simple"
            | "reasoning"
            | "coding"
            | "reading"
            | "project"
            | "tools"
            | "sales"
            | "collaboration"
    ) {
        return Err(invalid());
    }
    let current = c
        .query_row(
            "SELECT identity FROM studio_route_choices_v1 WHERE project=? AND purpose=?",
            params![project, purpose],
            |r| r.get::<_, String>(0),
        )
        .optional()
        .map_err(storage)?;
    if action == "read" && expected.is_none() && next.is_none() {
        return Ok(current);
    }
    if expected != current.as_deref() {
        return Err(changed());
    }
    match (action, next) {
        ("pin", Some(value)) if orange_protocol::valid_digest(value) => {
            ensure(
                c.execute(
                    "INSERT INTO studio_route_choices_v1(project,purpose,identity) VALUES(?,?,?)
                ON CONFLICT(project,purpose) DO UPDATE SET identity=excluded.identity",
                    params![project, purpose, value],
                )
                .map_err(storage)?,
            )?;
            Ok(Some(value.into()))
        }
        ("clear", None) if current.is_some() => {
            ensure(c.execute("DELETE FROM studio_route_choices_v1 WHERE project=? AND purpose=? AND identity=?",params![project,purpose,expected]).map_err(storage)?)?;
            Ok(None)
        }
        _ => Err(invalid()),
    }
}

pub(crate) async fn rule(
    handle: String,
    scope: StudioToolScope,
    purpose: String,
    action: String,
    expected: Option<String>,
    identity: Option<String>,
) -> Result<Option<String>> {
    local(handle, move |h, c| {
        let auth = tools::ToolAuthority::capture(h, c, Some(scope.clone()))?;
        let value = choice(
            c,
            &scope.project_id,
            &purpose,
            &action,
            expected.as_deref(),
            identity.as_deref(),
        )?;
        auth.check(h, c)?;
        Ok(value)
    })
    .await
}

#[test]
fn model_pins_are_advisory_scoped_revocable_and_cas_protected() {
    let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
    let c = db(dir.path()).unwrap();
    let pin = "a".repeat(64);
    assert!(choice(&c, "personal", "project", "pin", None, Some("https://host")).is_err());
    choice(&c, "personal", "project", "pin", None, Some(&pin)).unwrap();
    drop(c);
    let c = db(dir.path()).unwrap();
    assert_eq!(
        choice(&c, "personal", "project", "read", None, None)
            .unwrap()
            .as_ref(),
        Some(&pin)
    );
    assert!(
        choice(&c, "personal", "simple", "read", None, None)
            .unwrap()
            .is_none()
    );
    assert!(
        choice(&c, "other", "project", "read", None, None)
            .unwrap()
            .is_none()
    );
    assert!(choice(&c, "personal", "project", "clear", None, None).is_err());
    assert!(
        choice(&c, "personal", "project", "clear", Some(&pin), None)
            .unwrap()
            .is_none()
    );
    assert!(choice(&c, "personal", "project", "pin", Some(&pin), Some(&pin)).is_err());
}
