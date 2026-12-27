//! An update replaces one reviewed registration. Neither transport authority
//! nor the previous enabled state can be carried into the new definition.
use super::*;

fn candidate(h: &Host, old: &str, revision: &str, pin: &str) -> Result<ExtensionTool> {
    let (current, _) = read(&db(h)?, old)?;
    if current.revision != revision
        || pin == old
        || h.extensions
            .discovered
            .is_none_or(|t| t.elapsed() >= Duration::from_secs(300))
    {
        return Err(changed());
    }
    let next = &h
        .extensions
        .catalog
        .iter()
        .find(|e| e.tool.pin == pin)
        .ok_or_else(changed)?
        .tool;
    if next.server != current.tool.server
        || next.name != current.tool.name
        || next.port != current.tool.port
    {
        return Err(failure("MCP_INSTALL_CONFLICT"));
    }
    h.extensions.binding(next)?;
    Ok(next.clone())
}

pub(crate) async fn replace(
    handle: String,
    old: String,
    revision: String,
    pin: String,
) -> Result<ExtensionPlugin> {
    let (prior, rev, proposed) = (old.clone(), revision.clone(), pin.clone());
    let (tool, binding) = local(&handle, move |h| {
        let next = candidate(h, &prior, &rev, &proposed)?;
        let binding = h.extensions.binding(&next)?;
        Ok((next, binding))
    })
    .await?;
    // Re-discover before committing. No tools/call or stored arguments.
    let (session, catalog) = transport::Session::open(tool.port, binding.as_ref()).await?;
    session.close().await;
    let next = catalog
        .into_iter()
        .find(|v| v.tool == tool)
        .ok_or_else(changed)?;
    local(&handle, move |h| {
        if candidate(h, &old, &revision, &pin)? != tool
            || h.extensions.binding(&tool)?.as_ref().map(|s| &s.id)
                != binding.as_ref().map(|s| &s.id)
        {
            return Err(changed());
        }
        if h.extensions
            .flight
            .as_ref()
            .is_some_and(|f| f.pin == old && f.stop.receiver_count() != 0)
        {
            return Err(failure("MCP_BUSY"));
        }
        let mut conn = db(h)?;
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        let table = registration_table(&tool);
        let updated = tx
            .execute(
                &format!(
                    "UPDATE {table} SET pin=?1, version=?2, descriptor=?3, revision=?4, enabled=0
            WHERE pin=?5 AND revision=?6 AND port=?7 AND server=?8 AND name=?9
            AND NOT EXISTS(SELECT 1 FROM extension_inventory WHERE pin=?1)"
                ),
                params![
                    pin,
                    tool.version,
                    next.raw.to_string(),
                    key(),
                    old,
                    revision,
                    tool.port,
                    tool.server,
                    tool.name
                ],
            )
            .map_err(storage)?;
        if updated != 1 {
            return Err(changed());
        }
        // Keep unknown operations visible through updates. Retain the original
        // descriptor pin for attribution, without copying requests or results.
        tx.execute(
            "UPDATE extension_calls_v1 SET origin_pin=coalesce(origin_pin,pin),pin=? WHERE pin=?",
            params![pin, old],
        )
        .map_err(storage)?;
        let installed = read(&tx, &pin)?.0;
        if installed.enabled || installed.tool != tool {
            return Err(changed());
        }
        tx.commit().map_err(storage)?;
        h.extensions.revoke(&old);
        Ok(installed)
    })
    .await
}

fn source(
    h: &Host,
    id: &str,
    pin: &str,
    revision: &str,
    scope: Option<&StudioToolScope>,
) -> Result<(ExtensionTool, String)> {
    let out = h
        .extensions
        .output
        .as_ref()
        .filter(|o| {
            o.authority.scope() == scope
                && o.id == id
                && o.pin == pin
                && o.revision == revision
                && o.exportable
                && o.issued.elapsed() < Duration::from_secs(TTL)
                && !o.text.trim().is_empty()
        })
        .ok_or_else(changed)?;
    out.authority.check(h, &db(h)?)?;
    let (plugin, _) = active(h, pin, revision)?;
    Ok((plugin.tool, out.text.clone()))
}

/// No invocation, dispatch, or data upload. Recheck that the host still
/// advertises this exact descriptor, including permissions and both schemas.
pub(crate) async fn reference(
    handle: String,
    id: String,
    pin: String,
    revision: String,
    scope: Option<StudioToolScope>,
) -> Result<String> {
    let initial = scope.clone();
    let (i, p, r) = (id.clone(), pin.clone(), revision.clone());
    let (tool, grant) = local(&handle, move |h| {
        let (tool, _) = source(h, &i, &p, &r, initial.as_ref())?;
        let access = h.extensions.binding(&tool)?;
        Ok((tool, access))
    })
    .await?;
    let (session, entries) = transport::Session::open(tool.port, grant.as_ref()).await?;
    session.close().await;
    if !entries.iter().any(|entry| entry.tool == tool) {
        return Err(changed());
    }
    local(&handle, move |h| {
        let (current, text) = source(h, &id, &pin, &revision, scope.as_ref())?;
        if current != tool
            || h.extensions.binding(&tool)?.as_ref().map(|s| &s.id) != grant.as_ref().map(|s| &s.id)
        {
            return Err(changed());
        }
        Ok(text)
    })
    .await
}
