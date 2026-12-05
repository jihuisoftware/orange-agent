//! Explicit, ordered quotations from complete reads approved in this Run.
use super::*;
use crate::catalog::ToolCatalog;
use crate::workspace::WorkspaceResult;
use orange_protocol::agent_host::{HostCode, Outcome, RunRef};
use rusqlite::Connection;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;

pub(super) const ANSWER_INSTRUCTION: &str = "Return the complete authorized file texts in the requested path order, separated by one newline. Copy the characters exactly, without labels, markup or commentary.";
const MAX_ANSWER_BYTES: usize = 8192;

pub(super) fn valid(paths: &[String]) -> bool {
    (1..=4).contains(&paths.len())
        && paths.iter().collect::<BTreeSet<_>>().len() == paths.len()
        && paths
            .iter()
            .all(|p| workspace::components(p, false).is_ok())
}

pub(super) fn start_messages(
    instruction: &str,
    paths: Option<&[String]>,
) -> Result<Vec<Message>, EngineError> {
    let mut messages = vec![Message::plain(Role::User, instruction.into())];
    if let Some(paths) = paths {
        if !valid(paths) {
            return Err(EngineError::Invalid);
        }
        messages.push(Message::plain(Role::User,format!("Read these files with read_file, requesting each file once: {}. {ANSWER_INSTRUCTION}",serde_json::to_string(paths).map_err(|_|EngineError::Invalid)?)));
    }
    Ok(messages)
}

pub(super) fn paths(db: &Connection, run: &str) -> Result<Option<Vec<String>>, EngineError> {
    let raw: Option<String> = db.query_row(
        "SELECT quoted_paths FROM runtime_runs WHERE run_id=?",
        [run],
        |r| r.get(0),
    )?;
    let Some(raw) = raw else { return Ok(None) };
    let paths: Vec<String> =
        serde_json::from_str(&raw).map_err(|_| EngineError::RecoveryRequired)?;
    if !valid(&paths) {
        return Err(EngineError::RecoveryRequired);
    }
    Ok(Some(paths))
}

/// A quotation requires entire files. Expose only those paths and no partial-read selectors.
pub(super) fn read_catalog(
    catalog: &ToolCatalog,
    paths: &[String],
) -> Result<ToolCatalog, EngineError> {
    let mut spec = catalog
        .describe("read_file")
        .ok_or(EngineError::RecoveryRequired)?
        .clone();
    spec.description="Read one complete file selected by the user. Pass its exact relative path as the only argument.".into();
    spec.input_schema = serde_json::json!({"type":"object","properties":{"path":{"type":"string","enum":paths}},"required":["path"],"additionalProperties":false});
    ToolCatalog::new(vec![spec]).map_err(|_| EngineError::RecoveryRequired)
}

pub(super) fn check_proposal(
    db: &Connection,
    run: &str,
    paths: &[String],
    request: &AgentRequest,
    seen: &mut BTreeSet<String>,
) -> Result<(), EngineError> {
    let AgentRequest::Workspace(WorkspaceRequest::ReadFile(args)) = request else {
        return Err(EngineError::Forbidden);
    };
    if !paths.contains(&args.path)
        || !seen.insert(args.path.clone())
        || args.start_byte.unwrap_or(0) != 0
        || args.start_line.unwrap_or(1) != 1
        || args.end_line.is_some()
    {
        return Err(EngineError::Forbidden);
    }
    let already:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM operations WHERE run_id=? AND tool_version='read_file.v1' AND json_extract(request_json,'$.arguments.path')=?)",params![run,args.path],|r|r.get(0))?;
    if already {
        return Err(EngineError::Forbidden);
    }
    Ok(())
}

pub(super) struct Source {
    path: String,
    operation: String,
    call: String,
    content_hash: String,
    text: String,
}

pub(super) fn evidence(
    db: &Connection,
    run: &str,
    paths: Option<&[String]>,
) -> Result<Option<Vec<Source>>, EngineError> {
    let Some(paths) = paths else { return Ok(None) };
    let mut sources = Vec::with_capacity(paths.len());
    let mut bytes = paths.len() - 1;
    for path in paths {
        let row:Option<(String,String,String)>=db.query_row(
            "SELECT o.operation_id,o.call_id,o.result_json FROM operations o JOIN approvals a USING(operation_id)
             JOIN runs r ON r.run_id=o.run_id AND r.owner=o.owner
             WHERE o.run_id=? AND o.state='succeeded' AND o.context_applied=1 AND o.tool_version='read_file.v1'
             AND o.requires_approval=1 AND a.actor=r.owner AND a.argument_digest=o.argument_digest
             AND a.environment=o.environment AND a.policy=o.policy AND json_extract(o.result_json,'$.data.path')=?",
            params![run,path],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
        let Some((operation, call, raw)) = row else {
            return Ok(None);
        };
        let WorkspaceResult::ReadFile(read) =
            serde_json::from_str(&raw).map_err(|_| EngineError::RecoveryRequired)?
        else {
            return Err(EngineError::RecoveryRequired);
        };
        if read.path != *path
            || read.truncated
            || read.next_byte.is_some()
            || read.start_byte != "0"
            || read.end_byte != read.total_bytes
            || read.total_bytes != read.content.len().to_string()
        {
            return Ok(None);
        }
        if hex::encode(Sha256::digest(read.content.as_bytes())) != read.sha256 {
            return Err(EngineError::RecoveryRequired);
        }
        let text = read
            .content
            .strip_suffix("\r\n")
            .or_else(|| read.content.strip_suffix('\n'))
            .unwrap_or(&read.content);
        bytes += text.len();
        if bytes > MAX_ANSWER_BYTES || text.is_empty() {
            return Ok(None);
        }
        sources.push(Source {
            path: path.clone(),
            operation,
            call,
            content_hash: read.sha256,
            text: text.to_owned(),
        });
    }
    Ok(Some(sources))
}

pub(super) fn answer(sources: &[Source]) -> String {
    sources
        .iter()
        .map(|s| s.text.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

pub(super) fn prepare(
    request: &mut GenerateRequest,
    sources: &[Source],
) -> Result<(), EngineError> {
    for source in sources {
        let message = request
            .messages
            .iter_mut()
            .find(|m| m.role == Role::Tool && m.tool_call_id.as_deref() == Some(&source.call))
            .ok_or(EngineError::RecoveryRequired)?;
        let WorkspaceResult::ReadFile(read) =
            serde_json::from_str(&message.content).map_err(|_| EngineError::RecoveryRequired)?
        else {
            return Err(EngineError::RecoveryRequired);
        };
        if read.path != source.path
            || read.sha256 != source.content_hash
            || hex::encode(Sha256::digest(read.content.as_bytes())) != source.content_hash
        {
            return Err(EngineError::RecoveryRequired);
        }
        message.content = source.text.clone();
    }
    if request
        .messages
        .last()
        .is_some_and(|m| m.role == Role::Tool)
    {
        request
            .messages
            .push(Message::plain(Role::User, ANSWER_INSTRUCTION.into()));
    }
    Ok(())
}

fn source_digest(sources: &[Source]) -> Result<String, EngineError> {
    digest(
        "ordered-quotation-source-receipts.v1",
        &sources
            .iter()
            .map(|s| (&s.path, &s.operation, &s.call, &s.content_hash))
            .collect::<Vec<_>>(),
    )
}

pub(super) fn save_receipt(
    db: &Connection,
    run: &str,
    invocation: &str,
    text: &str,
    sources: &[Source],
) -> Result<(), EngineError> {
    db.execute("INSERT INTO agent_quote_answers(run_id,invocation,answer_sha256,sources_sha256,source_count) VALUES(?,?,?,?,?)",
        params![run,invocation,hex::encode(Sha256::digest(text.as_bytes())),source_digest(sources)?,u8::try_from(sources.len()).map_err(|_|EngineError::Invalid)?])?;
    Ok(())
}

/// Verify the committed response and all original read receipts before exposing a recovered answer.
pub(super) fn check_completed(
    db: &Connection,
    run: &str,
    paths: &[String],
    final_text: &str,
) -> Result<(), EngineError> {
    let (raw,response_digest,answer_digest,source_hash,count):(String,String,String,String,u8)=db.query_row(
        "SELECT p.body,p.digest,q.answer_sha256,q.sources_sha256,q.source_count FROM agent_quote_answers q
         JOIN responses p ON q.run_id=p.run_id AND q.invocation=p.invocation
         JOIN runtime_runs rr ON rr.run_id=q.run_id AND rr.active_invocation=q.invocation AND rr.phase='completed'
         WHERE q.run_id=?",[run],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?)))
         .optional()?.ok_or(EngineError::RecoveryRequired)?;
    let model: ResponseCandidate =
        serde_json::from_str(&raw).map_err(|_| EngineError::RecoveryRequired)?;
    let sources = evidence(db, run, Some(paths))?.ok_or(EngineError::RecoveryRequired)?;
    if digest("model-response-v1", &model)? != response_digest
        || !model.tool_calls.is_empty()
        || model.text != final_text
        || usize::from(count) != paths.len()
        || source_digest(&sources)? != source_hash
        || hex::encode(Sha256::digest(final_text.as_bytes())) != answer_digest
        || final_text != answer(&sources)
    {
        return Err(EngineError::RecoveryRequired);
    }
    Ok(())
}

pub(super) fn receipt(db: &Connection, target: &RunRef) -> Result<Outcome, HostCode> {
    let version: i64 = db
        .query_row("PRAGMA user_version", [], |r| r.get(0))
        .map_err(|_| HostCode::StorageUnavailable)?;
    if version < 46 {
        return Err(HostCode::UnsupportedVersion);
    }
    let run = target.run_id.as_str();
    let selected = paths(db, run)
        .map_err(|_| HostCode::RecoveryRequired)?
        .ok_or(HostCode::UnsupportedAction)?;
    let active: bool = db
        .query_row("SELECT active FROM runs WHERE run_id=?", [run], |r| {
            r.get(0)
        })
        .map_err(|_| HostCode::StorageUnavailable)?;
    if !active {
        return Err(HostCode::Forbidden);
    }
    let receipt=db.query_row("SELECT invocation,answer_sha256,sources_sha256,source_count FROM agent_quote_answers WHERE run_id=?",[run],|r|Ok(orange_protocol::agent_host::QuoteProof{
        invocation_id:r.get(0)?,answer_sha256:r.get(1)?,sources_sha256:r.get(2)?,source_count:r.get(3)?})).optional().map_err(|_|HostCode::StorageUnavailable)?;
    if receipt.is_some() {
        let text: String = db
            .query_row(
                "SELECT final_text FROM runtime_runs WHERE run_id=? AND phase='completed'",
                [run],
                |r| r.get(0),
            )
            .map_err(|_| HostCode::RecoveryRequired)?;
        check_completed(db, run, &selected, &text).map_err(|_| HostCode::RecoveryRequired)?;
    }
    Ok(Outcome::QuoteProof {
        target: target.clone(),
        receipt,
    })
}

pub(crate) fn preflight(db: &Connection) -> rusqlite::Result<()> {
    let valid:bool=db.query_row("SELECT (SELECT count(*) FROM sqlite_schema WHERE (type='table' AND name='agent_quote_answers') OR
      (type='trigger' AND name IN('keep_quoted_paths','validate_quote_answer','keep_quote_answer','retain_quote_answer')))=5
      AND NOT EXISTS(SELECT 1 FROM runtime_runs rr LEFT JOIN agent_quote_answers q USING(run_id)
       WHERE (rr.phase='completed' AND rr.quoted_paths IS NOT NULL) != (q.run_id IS NOT NULL))",[],|r|r.get(0))?;
    if !valid {
        return Err(rusqlite::Error::InvalidQuery);
    }
    Ok(())
}
