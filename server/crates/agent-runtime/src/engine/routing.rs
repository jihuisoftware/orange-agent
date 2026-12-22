//! Bind each model dispatch to the contract stored when the owner started the Run.
use super::*;
use orange_protocol::provider_route::ModelEndpoint;

pub(super) fn validate(route: &ProviderRoute, model: &str) -> Result<(), EngineError> {
    let ModelEndpoint::LocalModelHost { connection_id, .. } = &route.endpoint else {
        return Err(EngineError::Forbidden);
    };
    if route.schema_version != 1
        || route.model_version != model
        || !orange_protocol::valid_digest(&route.capability_sha256)
        || !route.allows_local(connection_id, route.protocol)
    {
        return Err(EngineError::Forbidden);
    }
    Ok(())
}

impl Journal {
    pub fn model_route(
        &self,
        owner: &str,
        run: &str,
    ) -> Result<Option<ProviderRoute>, EngineError> {
        load(&self.connection, owner, run)
    }
}

pub(super) fn load(
    db: &rusqlite::Connection,
    owner: &str,
    run: &str,
) -> Result<Option<ProviderRoute>, EngineError> {
    let (raw,model):(Option<String>,String)=db.query_row(
            "SELECT model_route,json_extract(config,'$.model_version') FROM runtime_runs rr JOIN runs r USING(run_id)
             WHERE rr.run_id=? AND r.owner=?",params![run,owner],|r|Ok((r.get(0)?,r.get(1)?)))
            .optional()?.ok_or(EngineError::Forbidden)?;
    let Some(raw) = raw else { return Ok(None) };
    let route: ProviderRoute =
        serde_json::from_str(&raw).map_err(|_| EngineError::RecoveryRequired)?;
    validate(&route, &model).map_err(|_| EngineError::RecoveryRequired)?;
    Ok(Some(route))
}

pub(crate) fn preflight(db: &rusqlite::Connection) -> rusqlite::Result<()> {
    let valid:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='trigger' AND name='keep_run_model_route') AND NOT EXISTS(
    SELECT 1 FROM runtime_runs rr JOIN agent_thread_runs t USING(run_id) WHERE model_route IS NOT NULL AND (
      t.thread_id NOT LIKE 'thread:%' OR json_extract(model_route,'$.model_version') IS NOT json_extract(config,'$.model_version')
      OR json_extract(model_route,'$.endpoint.kind') IS NOT 'local_model_host'))",[],|r|r.get(0))?;
    if !valid {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}
