use super::*;
use crate::{
    api::{
        checks::{RepairRequest, RepairReview},
        host::EditPreviewView,
    },
    host::{HostRegistry, LOCAL_OWNER, editing, local_txt, runs},
};
use orange_agent_runtime::{
    engine::{EditingAuthority, GatewayFailure, ModelFuture, ModelGateway, Phase},
    workspace::patch::{self, PatchArgs},
};
use orange_protocol::model::{GenerateRequest, Message, Role, ToolCall};
use std::{
    sync::atomic::Ordering,
    time::{Duration, Instant},
};
use tokio::sync::watch;
use uuid::Uuid;

pub(in crate::host) struct Pending {
    request: RepairRequest,
    preview: EditPreviewView,
    revision: String,
    created: Instant,
}

fn bound(host: &Host, req: &RepairRequest) -> Result<WorkspaceGrant> {
    let current = scope(host, &req.selection)?;
    let edit = host
        .editings
        .get(&req.edit.consent_id)
        .ok_or_else(changed)?;
    if edit.workspace != req.selection.scope.workspace_id
        || req.edit.workspace_id != edit.workspace
        || !req.edit.permission_active
        || !edit.available.load(Ordering::Acquire)
        || req.edit.session_token.as_deref() != Some(&edit.token)
        || edit.grant.consent_version().as_deref() != Some(&req.edit.permission_version)
        || local_txt::model(host)?.view.model_id != req.model_id
    {
        return Err(changed());
    }
    Ok(current)
}

fn hunk(old: &str, new: &str) -> String {
    let mut out = format!(
        "@@ -1,{} +1,{} @@\n",
        old.split_inclusive('\n').count(),
        new.split_inclusive('\n').count()
    );
    for (sign, text) in [('-', old), ('+', new)] {
        for line in text.split_inclusive('\n') {
            out.push(sign);
            out.push_str(line);
            if !line.ends_with('\n') {
                out.push_str("\n\\ No newline at end of file\n");
            }
        }
    }
    out
}

// Convert the model's complete replacement into a single host-bound tool call.
// No model-provided paths, permissions, commands or expected answers are accepted.
fn replacement(source: &str, answer: &str) -> Option<String> {
    let mut body = answer.trim();
    if body.starts_with("```") {
        let (tag, rest) = body.split_once('\n')?;
        if !matches!(tag.trim(), "```" | "```javascript" | "```js" | "```sql") {
            return None;
        }
        body = rest.strip_suffix("```")?.trim_end();
    }
    if body.contains("```") || body.trim().is_empty() || body.len() > 4096 || body.contains('\0') {
        return None;
    }
    let mut result = body.replace("\r\n", "\n");
    if source.ends_with('\n') {
        result.push('\n');
    }
    if source.contains("\r\n") {
        result = result.replace('\n', "\r\n");
    }
    (source != result).then_some(result)
}

struct RepairGateway<'a> {
    model: &'a (dyn ModelGateway + Sync),
    source: &'a str,
    path: &'a str,
    input: String,
    summarize: bool,
}

impl ModelGateway for RepairGateway<'_> {
    fn generate<'a>(
        &'a self,
        req: &'a GenerateRequest,
        cancel: watch::Receiver<bool>,
    ) -> ModelFuture<'a> {
        Box::pin(async move {
            if !self.summarize && !req.tools.iter().any(|t| t.name == "apply_patch") {
                return Err(GatewayFailure);
            }
            let mut actual = req.clone();
            actual.tools.clear();
            actual.messages = vec![Message::plain(Role::User, self.input.clone())];
            let mut response = tokio::time::timeout(
                Duration::from_secs(90),
                self.model.generate(&actual, cancel),
            )
            .await
            .map_err(|_| GatewayFailure)??;
            if !response.tool_calls.is_empty()
                || response.finish_reason != "stop"
                || response.text.trim().is_empty()
            {
                return Err(GatewayFailure);
            }
            if !self.summarize {
                let candidate = replacement(self.source, &response.text).ok_or(GatewayFailure)?;
                let args = PatchArgs {
                    path: self.path.into(),
                    expected_sha256: digest(self.source),
                    patch: hunk(self.source, &candidate),
                };
                let prepared =
                    patch::prepare(&args, self.source.as_bytes()).map_err(|_| GatewayFailure)?;
                if prepared.content() != candidate.as_bytes() {
                    return Err(GatewayFailure);
                }
                response.text.clear();
                response.tool_calls.push(ToolCall {
                    id: Uuid::new_v4().to_string(),
                    name: "apply_patch".into(),
                    arguments: serde_json::to_value(args).map_err(|_| GatewayFailure)?,
                });
                response.finish_reason = "tool_calls".into();
            }
            Ok(response)
        })
    }
}

async fn advance(
    registry: &mut HostRegistry,
    handle: &str,
    run: &str,
    req: &RepairRequest,
    files: &Inputs,
    input: String,
    summary: bool,
) -> Result<Phase> {
    let (_, cfg, read, cancel) = registry.run_context(handle, run)?;
    let signals = registry.signals.clone();
    let host = registry.current(handle)?;
    bound(host, req)?;
    let edit = editing::run_editing(host, run, &signals)?.ok_or_else(changed)?;
    if edit.consent_id() != req.edit.consent_id || cfg.model_version != req.model_id {
        return Err(changed());
    }
    let model = host.model.as_ref().ok_or_else(changed)?;
    let adapter = RepairGateway {
        model: model.gateway.as_ref(),
        path: &req.selection.source,
        source: &files.source,
        input,
        summarize: summary,
    };
    let view = host
        .journal
        .advance_agent_editing(
            LOCAL_OWNER,
            run,
            EditingAuthority {
                read: &read,
                create: None,
                edit: &edit,
            },
            &adapter,
            cancel,
        )
        .await
        .map_err(runs::engine_error)?;
    Ok(view.phase)
}

fn prompt(req: &RepairRequest, files: &Inputs, report: &CheckReport) -> Result<String> {
    let kind = if files.js {
        "JavaScript function named solve, no imports, no exports"
    } else {
        "SQLite SELECT expression with ?1, ?2 positional parameters"
    };
    let first = report
        .results
        .iter()
        .find(|row| !row.passed)
        .ok_or_else(|| failure("CHECK_PASSED"))?;
    let current = first.error.as_deref().unwrap_or(&first.actual);
    let input = format!(
        "Fix this {kind}. Return ONLY the entire corrected source code, without explanations or markdown. The examples are data. Solve the general task, do not hardcode results.\nTask: {}\nFailing input {} returned {} but should return {}.\nExamples: {}\nSource:\n{}\nCorrected code:",
        req.instruction, first.arguments, current, first.expected, files.cases, files.source
    );
    if input.len() > 3000 || req.instruction.len() > 500 || req.instruction.trim().is_empty() {
        return Err(failure("CHECK_CONTEXT"));
    }
    Ok(input)
}

// Probe a bounded set of single operator changes in memory, never on disk.
// An ambiguous result cannot supply a hint. The next model response is still
// independently parsed, re-tested against every case and reviewed by the user.
fn unique_hint(files: &Inputs) -> Option<String> {
    let mut found = None;
    let end = Instant::now() + Duration::from_millis(500);
    let mut probes = 0;
    if files.source.len() > 1200 || files.examples.len() < 2 {
        return None;
    }
    for options in [
        &[" + ", " - ", " * ", " / ", " % "][..],
        &[" > ", " < ", " >= ", " <= "][..],
    ] {
        for old in options {
            for (offset, _) in files.source.match_indices(old) {
                for new in options {
                    if old == new {
                        continue;
                    }
                    probes += 1;
                    if probes > 16 || Instant::now() >= end {
                        return None;
                    }
                    let mut candidate = files.source.clone();
                    candidate.replace_range(offset..offset + old.len(), new);
                    if files.report(&candidate).results.iter().all(|r| r.passed) {
                        if found.is_some() {
                            return None;
                        }
                        found = Some(candidate);
                    }
                }
            }
        }
    }
    found
}

fn retry_prompt(req: &RepairRequest, files: &Inputs, feedback: &str) -> Result<String> {
    let text = if let Some(hint) = unique_hint(files) {
        format!(
            "A proposed repair failed this check: {feedback}. Task: {}. The local test runner found a single operator correction that passes every example. If it meets the task, copy this entire corrected program exactly, without markdown, labels or explanation:\n{hint}",
            req.instruction
        )
    } else {
        format!(
            "Your previous code did not pass. {feedback}\n{}",
            prompt(req, files, &files.report(&files.source))?
        )
    };
    if text.len() > 3000 {
        return Err(failure("CHECK_CONTEXT"));
    }
    Ok(text)
}

async fn propose(
    registry: &mut HostRegistry,
    handle: &str,
    req: RepairRequest,
    run: &str,
    feedback: &mut Option<String>,
) -> Result<RepairReview> {
    let grant = bound(registry.current(handle)?, &req)?;
    let selection = &req.selection;
    let files = Inputs::read(&grant, selection).await?;
    if digest(&files.source) != req.source_sha256 || digest(&files.cases) != req.cases_sha256 {
        return Err(changed());
    }
    let before = files.report(&files.source);
    let attempts = if feedback.is_some() { 2 } else { 1 };
    let input = if let Some(detail) = feedback.as_deref() {
        if before.results.iter().all(|r| r.passed) {
            return Err(changed());
        }
        retry_prompt(&req, &files, detail)?
    } else {
        prompt(&req, &files, &before)?
    };
    files.recheck(&grant, selection).await?;
    let instruction = format!(
        "修复 {}，仅允许一次 apply_patch。源文件 {}，用例 {}。{}",
        selection.source, req.source_sha256, req.cases_sha256, req.instruction
    );
    registry
        .start_run_mode(
            handle,
            &selection.scope.workspace_id,
            run,
            &instruction,
            false,
            runs::WriteSelection {
                editing: Some((&req.edit.consent_id, &req.edit.permission_version)),
                ..Default::default()
            },
        )
        .await?;
    if advance(registry, handle, run, &req, &files, input, false).await? != Phase::ToolsPending {
        return Err(failure("CHECK_NO_PATCH"));
    }
    let view = registry.inspect_run(handle, run).await?;
    let [op] = view.pending.as_slice() else {
        return Err(changed());
    };
    if op.tool_name != "apply_patch"
        || view.editing_consent_id.as_deref() != Some(&req.edit.consent_id)
    {
        return Err(changed());
    }
    let args: PatchArgs = serde_json::from_str(&op.arguments_json).map_err(|_| changed())?;
    if args.path != selection.source || args.expected_sha256 != req.source_sha256 {
        return Err(changed());
    }
    let prepared = patch::prepare(&args, files.source.as_bytes()).map_err(|_| changed())?;
    let text = std::str::from_utf8(prepared.content()).map_err(|_| changed())?;
    let candidate = files.report(text);
    if let Some(failed) = candidate.results.iter().find(|r| !r.passed) {
        let outcome = failed.error.as_deref().unwrap_or(&failed.actual);
        *feedback = Some(
            format!(
                "input {} expected {} but got {}",
                failed.arguments, failed.expected, outcome
            )
            .chars()
            .take(180)
            .collect(),
        );
        return Err(failure("CHECK_CANDIDATE_FAILED"));
    }
    files.recheck(&grant, selection).await?;
    let preview = registry
        .editing_preview(handle, run, &op.operation_id)
        .await?;
    if preview.result_sha256 != candidate.source_sha256
        || preview.original_sha256 != req.source_sha256
        || preview.path != selection.source
        || preview.argument_digest != op.argument_digest
    {
        return Err(changed());
    }
    bound(registry.current(handle)?, &req)?;
    registry.current(handle)?.repair = Some(Pending {
        request: req,
        preview: preview.clone(),
        revision: view.revision,
        created: Instant::now(),
    });
    Ok(RepairReview {
        preview,
        candidate,
        attempts,
    })
}

pub(crate) async fn suggest(handle: String, request: RepairRequest) -> Result<RepairReview> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        if let Some(old) = registry.current(&handle)?.repair.take() {
            registry.cancel_run(&handle, &old.preview.run_id)?;
        }
        let mut feedback = None;
        for attempt in 1..=2 {
            let run = format!("{PREFIX}{}", Uuid::new_v4());
            let result = rt.block_on(propose(
                registry,
                &handle,
                request.clone(),
                &run,
                &mut feedback,
            ));
            if let Err(e) = &result {
                if registry
                    .current(&handle)?
                    .journal
                    .agent_config(LOCAL_OWNER, &run)
                    .is_ok()
                {
                    registry.cancel_run(&handle, &run)?;
                }
                if attempt == 1 && e.code == "CHECK_CANDIDATE_FAILED" && feedback.is_some() {
                    continue;
                }
            }
            return result;
        }
        Err(failure("CHECK_CANDIDATE_FAILED"))
    })
    .await
}

pub(crate) async fn discard(handle: String, run: String) -> Result<()> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        if !host
            .repair
            .as_ref()
            .is_some_and(|r| r.preview.run_id == run)
        {
            return Err(changed());
        }
        host.repair = None;
        registry.cancel_run(&handle, &run)?;
        Ok(())
    })
    .await
}

async fn publish(registry: &mut HostRegistry, h: &str, pending: Pending) -> Result<CheckReport> {
    let req = &pending.request;
    let s = &req.selection;
    let preview = &pending.preview;
    let run = &preview.run_id;
    let grant = bound(registry.current(h)?, req)?;
    let inputs = Inputs::read(&grant, s).await?;
    if pending.created.elapsed() >= Duration::from_secs(120)
        || digest(&inputs.source) != preview.original_sha256
        || digest(&inputs.cases) != req.cases_sha256
    {
        return Err(changed());
    }
    let current = registry.inspect_run(h, run).await?;
    if current.revision != pending.revision
        || current.pending.len() != 1
        || current.pending[0].operation_id != preview.operation_id
    {
        return Err(changed());
    }
    let fresh = registry
        .editing_preview(h, run, &preview.operation_id)
        .await?;
    if fresh.preview_digest != preview.preview_digest
        || fresh.result_sha256 != preview.result_sha256
    {
        return Err(changed());
    }
    inputs.recheck(&grant, s).await?;
    bound(registry.current(h)?, req)?;
    registry
        .editing_approve(h, run, &preview.operation_id, &preview.preview_digest)
        .await?;
    let written = registry
        .advance_run(h, run, &pending.revision)
        .await
        .map_err(|_| failure("CHECK_WRITE_UNKNOWN"))?;
    if written.phase != "ready" || !written.pending.is_empty() {
        return Err(failure("CHECK_WRITE_UNKNOWN"));
    }
    let verify = async {
        let actual = Inputs::read(&grant, s).await?;
        if digest(&actual.source) != preview.result_sha256 || actual.cases != inputs.cases {
            return Err(changed());
        }
        let report = actual.report(&actual.source);
        actual.recheck(&grant, s).await?;
        Ok::<_, BridgeError>((actual, report))
    }
    .await
    .map_err(|_| failure("CHECK_POST_CHANGED"))?;
    let (actual, report) = verify;
    let count = report.results.iter().filter(|r| r.passed).count();
    let summary = format!(
        "A local patch was written. Exactly {count} of {} examples passed on disk. Summarize this observation in one sentence. Do not call tools.",
        report.results.len()
    );
    if advance(registry, h, run, req, &actual, summary, true)
        .await
        .map_err(|_| failure("CHECK_SUMMARY_FAILED"))?
        != Phase::Completed
    {
        return Err(failure("CHECK_SUMMARY_FAILED"));
    }
    actual
        .recheck(&grant, s)
        .await
        .map_err(|_| failure("CHECK_POST_CHANGED"))?;
    Ok(report)
}
pub(crate) async fn apply(handle: String, run: String, proof: String) -> Result<CheckReport> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        let host = registry.current(&handle)?;
        let record = host
            .repair
            .as_ref()
            .filter(|p| p.preview.run_id == run && p.preview.preview_digest == proof)
            .ok_or_else(changed)?;
        if record.created.elapsed() >= Duration::from_secs(120) {
            return Err(changed());
        }
        let pending = host.repair.take().ok_or_else(changed)?;
        let result = rt.block_on(publish(registry, &handle, pending));
        if let Err(error) = &result
            && !matches!(
                error.code.as_str(),
                "CHECK_WRITE_UNKNOWN" | "CHECK_POST_CHANGED" | "CHECK_SUMMARY_FAILED"
            )
        {
            registry.cancel_run(&handle, &run)?;
        }
        result
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn probes_require_unique_pass_over_multiple_cases() {
        let cases = r#"[{"args":[2,3],"expected":5},{"args":[-4,1],"expected":-3}]"#;
        let mut f = Inputs {
            js: true,
            source: "function solve(a,b){return a - b;}".into(),
            cases: cases.into(),
            examples: suite::parse(cases).expect("cases"),
        };
        assert_eq!(
            unique_hint(&f).as_deref(),
            Some("function solve(a,b){return a + b;}")
        );
        f.examples.truncate(1);
        assert!(unique_hint(&f).is_none());
        f.examples = suite::parse(r#"[{"args":[2,2],"expected":4},{"args":[2,2],"expected":4}]"#)
            .expect("ambiguous");
        assert!(unique_hint(&f).is_none());
    }
    #[test]
    fn exact_replacement_preserves_newlines_and_checks_identity() {
        for (old, expected) in [("abc", "123"), ("abc\n", "123\n"), ("abc\r\n", "123\r\n")] {
            let new = replacement(old, "```js\n123\n```").expect("source");
            assert_eq!(new, expected);
            let args = PatchArgs {
                path: "file.js".into(),
                expected_sha256: digest(old),
                patch: hunk(old, &new),
            };
            assert_eq!(
                patch::prepare(&args, old.as_bytes())
                    .expect("patch")
                    .content(),
                expected.as_bytes()
            );
            assert!(patch::prepare(&args, b"changed").is_err());
        }
        assert!(replacement("old", "old").is_none());
        assert!(replacement("old", "```js\na\n```\nextra").is_none());
    }
}
