//! Workspace-scoped addresses for recovering the local schedule controls after a Host restart.
use super::*;

#[derive(Debug, Serialize)]
pub struct LocalScheduleSummary {
    pub schedule_id: String,
    pub grant_id: String,
    pub activation_id: Option<String>,
    pub rule: CalendarRule,
    pub expires_unix: String,
    pub model_version: String,
}

pub(crate) fn inventory(
    db: &Connection,
    owner: &str,
    workspace: &str,
    access: &WorkspaceGrant,
) -> Result<Vec<LocalScheduleSummary>, EngineError> {
    if access.is_revoked() || access.owner() != owner {
        return Err(EngineError::Forbidden);
    }
    let tx = db.unchecked_transaction()?;
    let allowed: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM local_workspaces WHERE owner=? AND workspace_id=? AND active=1
         AND resource_identity=? AND environment=? AND policy=?)",
        params![
            owner,
            workspace,
            access.resource_identity(),
            access.environment(),
            access.policy()
        ],
        |r| r.get(0),
    )?;
    if !allowed {
        return Err(EngineError::Forbidden);
    }
    let mut rows = Vec::new();
    {
        let mut query = tx.prepare(
            "SELECT h.schedule_id,h.grant_id,a.activation_id,c.rule,c.expires_at,c.model_version
             FROM local_active_schedule_grants h JOIN local_schedule_consents c USING(grant_id)
             LEFT JOIN local_schedule_activations a USING(grant_id)
             WHERE h.owner=? AND c.workspace_id=?
               AND h.expires_at>max(unixepoch(),(SELECT seen FROM local_schedule_clock WHERE singleton=1))
             ORDER BY h.schedule_id LIMIT 21",
        )?;
        let mut result = query.query(params![owner, workspace])?;
        while let Some(r) = result.next()? {
            rows.push(LocalScheduleSummary {
                schedule_id: r.get(0)?,
                grant_id: r.get(1)?,
                activation_id: r.get(2)?,
                rule: serde_json::from_str(&r.get::<_, String>(3)?)
                    .map_err(|_| EngineError::RecoveryRequired)?,
                expires_unix: r.get::<_, i64>(4)?.to_string(),
                model_version: r.get(5)?,
            });
        }
    }
    if rows.len() > 20 {
        return Err(EngineError::RecoveryRequired);
    }
    if access.is_revoked() {
        return Err(EngineError::Forbidden);
    }
    tx.commit()?;
    Ok(rows)
}

impl Journal {
    pub fn local_schedule_inventory(
        &self,
        owner: &str,
        workspace: &str,
        access: &WorkspaceGrant,
    ) -> Result<Vec<LocalScheduleSummary>, EngineError> {
        inventory(&self.connection, owner, workspace, access)
    }
}
