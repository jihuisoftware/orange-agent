use super::*;
use crate::api::host::HostWorkspaceRef;
use orange_agent_runtime::kernel::{AgentKernel, HostContext, KernelResult};
use orange_protocol::agent_host::{Command, HostCode, HostReply, HostRequest, Outcome, RunRef};

fn encode(outcome: KernelResult) -> Result<String, BridgeError> {
    let result = outcome.unwrap_or_else(|code| Outcome::Error { code });
    serde_json::to_string(&HostReply::new(result)).map_err(|_| failure("HOST_INTERNAL"))
}

pub(super) fn locate(
    journal: &mut Journal,
    grant: &workspace::WorkspaceGrant,
    id: &str,
) -> Result<RunRef, BridgeError> {
    let run_id = id
        .to_owned()
        .try_into()
        .map_err(|_| failure("INVALID_RUN_REQUEST"))?;
    let request = HostRequest {
        schema_version: 1,
        command: Command::LocateRun { run_id },
    };
    match journal.execute(
        HostContext {
            owner: LOCAL_OWNER,
            workspace: Some(grant),
            new_run: None,
        },
        &request,
    ) {
        Ok(Outcome::RunReceipt { target, .. }) => Ok(target),
        _ => Err(failure("RUN_CONTEXT_UNAVAILABLE")),
    }
}

fn execute(
    host: &mut Host,
    workspace: Option<&HostWorkspaceRef>,
    request: &HostRequest,
) -> Result<KernelResult, BridgeError> {
    let context = HostContext {
        owner: LOCAL_OWNER,
        workspace: None,
        new_run: None,
    };
    if matches!(
        &request.command,
        Command::CreateThread { .. } | Command::CancelRun { .. }
    ) {
        return Ok(host.journal.execute(context, request));
    }
    let Some(selection) = workspace else {
        return Ok(Err(HostCode::Forbidden));
    };
    let Ok(grant) = selected_workspace_grant(
        host,
        &selection.workspace_id,
        &selection.permission_version,
        &selection.session_token,
    ) else {
        return Ok(Err(HostCode::Forbidden));
    };
    if let Command::StartRun { target, .. } = &request.command {
        let (config, registered) =
            runs::prepare_run(host, &selection.workspace_id, target.run_id.as_str())?;
        if grant.is_revoked() || registered.is_revoked() {
            return Ok(Err(HostCode::Forbidden));
        }
        let result = host.journal.execute(
            HostContext {
                workspace: Some(&registered),
                new_run: Some(&config),
                ..context
            },
            request,
        );
        if result.is_ok() && host.service.as_ref().is_some_and(|s| !s.ready()) {
            host.journal
                .cancel_agent_run(LOCAL_OWNER, target.run_id.as_str())
                .map_err(runs::engine_error)?;
            return Err(failure("MODEL_SERVICE_UNAVAILABLE"));
        }
        return Ok(result);
    }
    Ok(host.journal.execute(
        HostContext {
            workspace: Some(&grant),
            ..context
        },
        request,
    ))
}

pub(crate) async fn dispatch(
    handle: String,
    workspace: Option<HostWorkspaceRef>,
    wire: String,
) -> Result<String, BridgeError> {
    let request = match HostRequest::decode(wire.as_bytes()) {
        Ok(r) => r,
        Err(e) => return encode(Err(e)),
    };
    if let Command::QueueInput {
        target,
        input_id,
        text,
    } = &request.command
    {
        let Some(scope) = workspace.as_ref() else {
            return encode(Err(HostCode::Forbidden));
        };
        let sender = match crate::actor::session_input(&handle, scope, target) {
            Ok(sender) => sender,
            Err(e) if e.code == "WORKSPACE_SESSION_ACCESS_REQUIRED" => {
                return encode(Err(HostCode::Forbidden));
            }
            Err(e) => return Err(e),
        };
        if let Some(sender) = sender {
            static WRITERS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(8);
            let Ok(permit) = WRITERS.try_acquire() else {
                return encode(Err(HostCode::Busy));
            };
            let id = input_id.clone();
            let text = text.clone();
            let receipt = tokio::task::spawn_blocking(move || {
                let _permit = permit;
                sender.queue(&id, &text)
            })
            .await
            .map_err(|_| failure("HOST_INTERNAL"))?;
            return encode(receipt.map(|receipt| Outcome::Input { receipt }));
        }
    }
    if let Command::CancelRun { target } = &request.command {
        crate::actor::signal_thread_cancel(
            &handle,
            target.run_id.as_str(),
            Some(&target.thread_id),
        )?;
    }
    crate::actor::call(handle.clone(), move |registry, _| {
        let result = execute(registry.current(&handle)?, workspace.as_ref(), &request)?;
        if let (Command::StartRun { target, .. }, Ok(Outcome::RunReceipt { .. })) =
            (&request.command, &result)
        {
            registry.run_context(&handle, target.run_id.as_str())?;
        }
        encode(result)
    })
    .await
}
