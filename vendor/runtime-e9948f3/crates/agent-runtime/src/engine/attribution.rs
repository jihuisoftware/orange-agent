//! Per-invocation evidence from the durable execution record. Native counts never authorize charges.
use super::*;
use orange_protocol::agent_host::{HostCode, InvocationAttribution, NativeUsageFact};
use rusqlite::Connection;

pub(crate) fn preflight(db: &Connection) -> rusqlite::Result<()> {
    let valid:bool=db.query_row("SELECT (SELECT count(*) FROM sqlite_schema WHERE
        (type='table' AND name IN('agent_invocation_baseline','agent_invocation_attributions','agent_derived_runs'))
        OR (type='trigger' AND name IN('keep_attribution_baseline','retain_attribution_baseline','guard_derived_source','keep_derived_source','retain_derived_source',
           'capture_invocation_attribution','keep_invocation_attribution','retain_invocation_attribution')))=11
        AND (SELECT count(*) FROM agent_invocation_baseline WHERE singleton=1)=1
        AND NOT EXISTS(SELECT 1 FROM runtime_invocations i CROSS JOIN agent_invocation_baseline b LEFT JOIN agent_invocation_attributions a USING(invocation)
           WHERE (i.rowid>b.through_row)!=(a.invocation IS NOT NULL))
        AND NOT EXISTS(SELECT 1 FROM agent_invocation_attributions a JOIN runtime_invocations i USING(invocation)
         JOIN runs r ON r.run_id=i.run_id LEFT JOIN runtime_fork_positions f ON f.child_run=i.run_id
         WHERE a.run_id!=i.run_id OR a.owner!=r.owner OR a.attempt!=i.attempt OR a.root_run!=coalesce(f.root_run,i.run_id))",[],|r|r.get(0))?;
    if !valid {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}

pub(super) fn read(
    db: &Connection,
    owner: &str,
    run: &str,
    inv: &str,
) -> Result<InvocationAttribution, HostCode> {
    let storage = |_| HostCode::StorageUnavailable;
    let version: i64 = db
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .map_err(storage)?;
    if version < 48 {
        return Err(HostCode::UnsupportedVersion);
    }
    let live:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM runtime_invocations i JOIN runs r USING(run_id) WHERE r.active AND r.owner=? AND i.run_id=? AND i.invocation=?)",params![owner,run,inv],|r|r.get(0)).map_err(storage)?;
    if !live {
        return Err(HostCode::Forbidden);
    }
    type Row = (
        String,
        u32,
        u32,
        String,
        bool,
        String,
        Option<String>,
        Option<String>,
    );
    let result:Option<Row>=db.query_row("SELECT a.root_run,a.attempt,a.segment,a.purpose,a.private_local,i.state,p.body,p.digest
      FROM agent_invocation_attributions a JOIN runtime_invocations i USING(invocation) LEFT JOIN responses p USING(invocation)
      WHERE a.owner=? AND a.run_id=? AND a.invocation=?",params![owner,run,inv],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?,r.get(6)?,r.get(7)?))).optional().map_err(storage)?;
    let Some((root, attempt, segment, purpose, local, state, raw, hash)) = result else {
        return Err(HostCode::UnsupportedVersion);
    };
    let purpose = serde_json::from_value(serde_json::Value::String(purpose))
        .map_err(|_| HostCode::RecoveryRequired)?;
    let usage = match (raw, hash) {
        (Some(raw), Some(hash)) if state == "committed" => {
            let candidate: ResponseCandidate =
                serde_json::from_str(&raw).map_err(|_| HostCode::RecoveryRequired)?;
            if digest("model-response-v1", &candidate).map_err(|_| HostCode::RecoveryRequired)?
                != hash
            {
                return Err(HostCode::RecoveryRequired);
            }
            let id = digest(
                "local.model-native-usage.v1",
                &(owner, &root, run, inv, attempt, segment, 0),
            )
            .map_err(|_| HostCode::RecoveryRequired)?;
            candidate.native_usage.map(|u| NativeUsageFact {
                fact_id: id,
                sequence: "0".into(),
                aggregation: "final_cumulative",
                input_tokens: u.input_tokens.to_string(),
                output_tokens: u.output_tokens.to_string(),
            })
        }
        (None, None) if state != "committed" => None,
        _ => return Err(HostCode::RecoveryRequired),
    };
    Ok(InvocationAttribution {
        root_run: root,
        run_id: run.into(),
        invocation_id: inv.into(),
        owner: owner.into(),
        attempt: attempt.to_string(),
        segment: segment.to_string(),
        purpose,
        state,
        price_version: None,
        billing_basis: if local {
            "private_local"
        } else {
            "unpriced_by_runtime"
        },
        usage,
    })
}
