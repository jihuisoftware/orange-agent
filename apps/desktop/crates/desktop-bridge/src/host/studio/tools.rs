//! A tool may retain a live workspace grant across an await, never a database
//! transaction. Recheck the grant and both revisions at every effect boundary.
use super::*;

pub(in crate::host) fn verify_scope(
    h: &Host,
    c: &Connection,
    scope: &StudioToolScope,
) -> Result<Option<WorkspaceGrant>> {
    let StudioToolScope {
        project_id: project,
        project_revision: revision,
        session_id: sid,
        session_revision: session_rev,
    } = scope;
    let guard = access(h, c, project)?;
    if !c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM studio_projects_v1 WHERE id=? AND revision=?)",
            params![project, revision],
            |r| r.get::<_, bool>(0),
        )
        .map_err(storage)?
    {
        return Err(changed());
    }
    match (sid,session_rev){
            (None,None)=>{},
            (Some(s),Some(r)) if c.query_row("SELECT EXISTS(SELECT 1 FROM studio_sessions_v1 WHERE id=? AND project=? AND revision=? AND archived=0 AND pending IS NULL)",
                params![s,project,r],|r|r.get::<_,bool>(0)).map_err(storage)?=>{},
            _=>return Err(changed()),
        }
    Ok(guard)
}

pub(crate) async fn validate(handle: String, scope: StudioToolScope) -> Result<()> {
    local(handle, move |h, c| verify_scope(h, c, &scope).map(|_| ())).await
}

#[derive(Clone, Default)]
pub(in crate::host) struct ToolAuthority {
    scope: Option<StudioToolScope>,
    grant: Option<WorkspaceGrant>,
}

impl ToolAuthority {
    pub(in crate::host) fn capture(
        h: &Host,
        c: &Connection,
        scope: Option<StudioToolScope>,
    ) -> Result<Self> {
        let grant = match &scope {
            Some(value) => verify_scope(h, c, value)?,
            None => None,
        };
        Ok(Self { scope, grant })
    }

    pub(in crate::host) fn scope(&self) -> Option<&StudioToolScope> {
        self.scope.as_ref()
    }

    pub(in crate::host) fn check(&self, h: &Host, c: &Connection) -> Result<()> {
        if let Some(scope) = self.scope() {
            let fresh = verify_scope(h, c, scope)?;
            if fresh.is_some() != self.grant.is_some()
                || self.grant.as_ref().is_some_and(WorkspaceGrant::is_revoked)
            {
                return Err(failure("STUDIO_LOCKED"));
            }
        }
        Ok(())
    }
}
