//! The host verifies a requested quotation against a completed, approved read in this Run.
use super::*;
use crate::workspace::WorkspaceResult;

pub(super) fn encode_config(config: &RunConfig, path: Option<&str>) -> Result<String, EngineError> {
    let Some(path) = path else {
        return encode(config);
    };
    let mut value = serde_json::to_value(config).map_err(|_| EngineError::Invalid)?;
    value["verbatim_read_path"] = serde_json::json!(path);
    encode(&value)
}

pub(super) fn decode_config(raw: &str) -> Result<(RunConfig, Option<String>), EngineError> {
    let mut value: serde_json::Value =
        serde_json::from_str(raw).map_err(|_| EngineError::RecoveryRequired)?;
    let path = value
        .as_object_mut()
        .ok_or(EngineError::RecoveryRequired)?
        .remove("verbatim_read_path")
        .map(serde_json::from_value::<String>)
        .transpose()
        .map_err(|_| EngineError::RecoveryRequired)?;
    if let Some(path) = &path {
        workspace::components(path, false).map_err(|_| EngineError::RecoveryRequired)?;
    }
    Ok((
        serde_json::from_value(value).map_err(|_| EngineError::RecoveryRequired)?,
        path,
    ))
}

pub(super) fn source(
    db: &rusqlite::Connection,
    run: &str,
    path: Option<&str>,
) -> Result<Option<String>, EngineError> {
    let Some(path) = path else { return Ok(None) };
    let raw:Option<String>=db.query_row("SELECT result_json FROM operations WHERE run_id=? AND state='succeeded'
        AND context_applied=1 AND tool_version='read_file.v1' AND json_extract(result_json,'$.data.path')=?
        ORDER BY rowid DESC LIMIT 1",params![run,path],|r|r.get(0)).optional()?;
    let Some(raw) = raw else { return Ok(None) };
    let WorkspaceResult::ReadFile(read) =
        serde_json::from_str(&raw).map_err(|_| EngineError::RecoveryRequired)?
    else {
        return Err(EngineError::RecoveryRequired);
    };
    if read.path != path
        || read.truncated
        || read.next_byte.is_some()
        || read.start_byte != "0"
        || read.end_byte != read.total_bytes
        || read.total_bytes != read.content.len().to_string()
    {
        return Ok(None);
    }
    use sha2::{Digest, Sha256};
    if hex::encode(Sha256::digest(read.content.as_bytes())) != read.sha256 {
        return Err(EngineError::RecoveryRequired);
    }
    // One conventional final line terminator can belong to the file instead of the quotation.
    let text = read
        .content
        .strip_suffix("\r\n")
        .or_else(|| read.content.strip_suffix('\n'))
        .unwrap_or(&read.content);
    if text.trim().is_empty() {
        return Ok(None);
    }
    Ok(Some(text.to_owned()))
}

pub(super) fn prepare(
    request: &mut GenerateRequest,
    path: &str,
    source: &str,
) -> Result<(), EngineError> {
    // Keep the exact approved bytes in a tool-result message. The Run journal retains the original response envelope.
    for message in request
        .messages
        .iter_mut()
        .rev()
        .filter(|m| m.role == Role::Tool)
    {
        let Ok(WorkspaceResult::ReadFile(read)) =
            serde_json::from_str::<WorkspaceResult>(&message.content)
        else {
            continue;
        };
        if read.path == path
            && !read.truncated
            && read.start_byte == "0"
            && read.end_byte == read.total_bytes
            && read
                .content
                .strip_suffix("\r\n")
                .or_else(|| read.content.strip_suffix('\n'))
                .unwrap_or(&read.content)
                == source
        {
            message.content = source.to_owned();
            if request
                .messages
                .last()
                .is_some_and(|m| m.role == Role::Tool)
            {
                request.messages.push(Message::plain(Role::User,"Quote the complete authorized file text exactly. Copy each character in order. Return the text without commentary.".into()));
            }
            return Ok(());
        }
    }
    Err(EngineError::RecoveryRequired)
}

pub(super) fn contains_quote(answer: &str, source: &str) -> bool {
    answer.match_indices(source).any(|(at, _)| {
        let before = &answer[..at];
        let after = &answer[at + source.len()..];
        (before.is_empty() || before.ends_with('\n'))
            && (after.is_empty() || after.starts_with('\n') || after.starts_with("\r\n"))
    })
}

/// Give a bounded diagnostic from the authorized source. Never accept the suggested correction as the answer.
pub(super) fn correction(candidate: &str, source: &str) -> String {
    let wanted: Vec<char> = source.chars().collect();
    let first_mismatch = candidate
        .lines()
        .map(|line| {
            line.chars()
                .zip(wanted.iter().copied())
                .take_while(|(a, b)| a == b)
                .count()
        })
        .max()
        .unwrap_or(0);
    let start = first_mismatch.saturating_sub(4);
    let stop = (first_mismatch + 5).min(wanted.len());
    let nearby: String = wanted[start..stop].iter().collect();
    format!(
        "Your last quotation was inaccurate. The original file contains {} characters. Recheck character {} and the surrounding source fragment {}. Copy the complete tool result from beginning to end, including every character. Return only this quotation.",
        wanted.len(),
        (first_mismatch + 1).min(wanted.len()),
        serde_json::json!(nearby)
    )
}
