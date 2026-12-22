//! Trusted local developer CLI. Never auto-approves tool requests.
#[path = "local-agent/verified_model.rs"]
mod verified_model;
use orange_agent_runtime::{
    Journal,
    engine::{CreationApproval, GatewayFailure, ModelFuture, ModelGateway, RunConfig},
    kernel::{AgentKernel, HostContext},
    workspace::WorkspaceGrant,
};
use orange_model_runtime::llama::{LlamaClient, LocalTextProtocol};
use orange_protocol::model::{GenerateRequest, Message, Role};
use serde::Deserialize;
use std::{
    io::Read,
    path::{Path, PathBuf},
};
use tokio::sync::watch;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    run: RunConfig,
    grant_id: String,
    workspace: PathBuf,
    journal: PathBuf,
    private_roots: Vec<PathBuf>,
    #[serde(default)]
    model_endpoint: Option<String>,
    #[serde(default)]
    model_socket: Option<PathBuf>,
    #[serde(default)]
    model_protocol: LocalTextProtocol,
    model_key_file: PathBuf,
    context_tokens: u32,
    prompt: String,
    #[serde(default)]
    verbatim_read_path: Option<String>,
    #[serde(default)]
    skill: Option<orange_agent_runtime::skills::SkillPin>,
    #[serde(default)]
    skill_activation_revision: Option<i64>,
    #[serde(default)]
    user_questions: bool,
    #[serde(default)]
    creation_consent_id: Option<String>,
    #[serde(default)]
    editing_consent_id: Option<String>,
}
impl Config {
    fn workspace_grant(
        &self,
        config_file: &Path,
    ) -> Result<WorkspaceGrant, Box<dyn std::error::Error>> {
        let workspace = self.workspace.canonicalize()?;
        let config_file = config_file.canonicalize()?;
        if config_file.starts_with(&workspace) {
            return Err("Host configuration must be outside the granted workspace".into());
        }
        let mut private = self.private_roots.clone();
        for file in [
            Some(&self.journal),
            Some(&self.model_key_file),
            self.model_socket.as_ref(),
        ]
        .into_iter()
        .flatten()
        {
            let parent = file
                .parent()
                .ok_or("private host directory required")?
                .to_owned();
            if !private.contains(&parent) {
                private.push(parent);
            }
        }
        let config_dir = config_file
            .parent()
            .ok_or("configuration directory required")?;
        if !workspace.starts_with(config_dir) && !private.iter().any(|p| p == config_dir) {
            private.push(config_dir.to_owned());
        }
        Ok(WorkspaceGrant::open(
            &self.run.owner,
            &self.grant_id,
            &self.run.policy,
            &workspace,
            &private,
        )?)
    }
}
struct LocalModel(
    LlamaClient,
    Option<orange_protocol::provider_route::ProviderRoute>,
);
impl ModelGateway for LocalModel {
    fn observed_route(&self) -> Option<&orange_protocol::provider_route::ProviderRoute> {
        self.1.as_ref()
    }
    fn generate<'a>(
        &'a self,
        request: &'a GenerateRequest,
        cancel: watch::Receiver<bool>,
    ) -> ModelFuture<'a> {
        let pending = self.generate_observed(request, cancel);
        Box::pin(async move { pending.await.map_err(|_| GatewayFailure) })
    }
    fn generate_verbatim_retry<'a>(
        &'a self,
        request: &'a GenerateRequest,
        cancel: watch::Receiver<bool>,
        source: &'a str,
    ) -> orange_agent_runtime::engine::ObservedModelFuture<'a> {
        Box::pin(async move {
            match self
                .0
                .for_verbatim_retry(source)
                .map_err(orange_protocol::model::GatewayIssue::from)?
            {
                Some(client) => {
                    LocalModel(client, self.1.clone())
                        .generate_observed(request, cancel)
                        .await
                }
                None => self.generate_observed(request, cancel).await,
            }
        })
    }
    fn generate_observed<'a>(
        &'a self,
        request: &'a GenerateRequest,
        cancel: watch::Receiver<bool>,
    ) -> orange_agent_runtime::engine::ObservedModelFuture<'a> {
        Box::pin(async move {
            let candidate = self.0.generate(request, cancel).await.map_err(|error| {
                // ModelError has only fixed variants, no prompt, key or URL.
                eprintln!("model_gateway_rejected kind={error:?}");
                orange_protocol::model::GatewayIssue::from(error)
            })?;
            for call in &candidate.tool_calls {
                let valid = if call.name == "ask_user" {
                    request.tools.iter().any(|t| t.name == "ask_user")
                        && orange_protocol::questions::AskUser::parse(&call.arguments).is_some()
                } else {
                    request.tools.iter().any(|t| t.name == call.name)
                        && orange_agent_runtime::workspace::WorkspaceRequest::parse(
                            &call.name,
                            &call.arguments,
                        )
                        .is_ok()
                };
                if !valid {
                    // Shape-only diagnostics: never log model text, argument
                    // values, unknown field names or identifiers supplied by it.
                    let (name, known): (&str, &[&str]) = match call.name.as_str() {
                        "write_file" => ("write_file", &["path", "content"]),
                        "apply_patch" => ("apply_patch", &["path", "expected_sha256", "patch"]),
                        "read_file" => (
                            "read_file",
                            &[
                                "path",
                                "start_byte",
                                "max_bytes",
                                "start_line",
                                "end_line",
                                "expected_sha256",
                            ],
                        ),
                        "list_directory" => ("list_directory", &["path", "cursor", "limit"]),
                        "search_files" => ("search_files", &["path", "glob", "limit"]),
                        "search_text" => (
                            "search_text",
                            &[
                                "path",
                                "query",
                                "glob",
                                "limit",
                                "regular_expression",
                                "case_sensitive",
                            ],
                        ),
                        "ask_user" => ("ask_user", &["questions"]),
                        _ => ("unavailable", &[]),
                    };
                    let object = call.arguments.as_object();
                    let present: Vec<&str> = known
                        .iter()
                        .copied()
                        .filter(|key| object.is_some_and(|value| value.contains_key(*key)))
                        .collect();
                    eprintln!("model_tool_known_fields={present:?}");
                    eprintln!(
                        "model_tool_argument_rejected tool={} object={} fields={} nulls={} empty_strings={} unexpected_fields={}",
                        name,
                        object.is_some(),
                        object.map_or(0, |v| v.len()),
                        object.map_or(0, |v| v.values().filter(|v| v.is_null()).count()),
                        object.map_or(0, |v| v
                            .values()
                            .filter(|v| v.as_str().is_some_and(str::is_empty))
                            .count()),
                        object.map_or(0, |v| v
                            .keys()
                            .filter(|key| !known.contains(&key.as_str()))
                            .count())
                    );
                }
            }
            Ok(candidate)
        })
    }
}
fn private_read(path: &Path) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    if !std::fs::symlink_metadata(path)?.is_file() {
        return Err("private regular input file required".into());
    }
    let mut options = std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // FILE_FLAG_OPEN_REPARSE_POINT keeps the opened handle on a raced replacement link.
        options.custom_flags(0x0020_0000);
    }
    let file = options.open(path)?;
    let metadata = file.metadata()?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if metadata.file_attributes() & 0x400 != 0 {
            return Err("private regular input file required".into());
        }
    }
    if !metadata.is_file() || metadata.file_type().is_symlink() || metadata.len() > 256 * 1024 {
        return Err("private regular input file required".into());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.mode() & 0o077 != 0 || metadata.nlink() != 1 {
            return Err("private input permissions required (0600)".into());
        }
    }
    let mut bytes = Vec::new();
    file.take(256 * 1024 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > 256 * 1024 {
        return Err("input exceeds limit".into());
    }
    Ok(bytes)
}
fn host_open_error(e: orange_agent_runtime::JournalError) -> orange_protocol::agent_host::HostCode {
    use orange_agent_runtime::JournalError;
    use orange_protocol::agent_host::HostCode;
    match e {
        JournalError::UnsupportedVersion => HostCode::UnsupportedVersion,
        JournalError::Busy => HostCode::Busy,
        JournalError::Revoked => HostCode::Forbidden,
        _ => HostCode::StorageUnavailable,
    }
}
fn emit_host(
    result: Result<orange_protocol::agent_host::Outcome, orange_protocol::agent_host::HostCode>,
) -> Result<(), Box<dyn std::error::Error>> {
    use orange_protocol::agent_host::{HostReply, Outcome};
    let refused = result.is_err();
    let body = result.unwrap_or_else(|code| Outcome::Error { code });
    println!("{}", serde_json::to_string(&HostReply::new(body))?);
    if refused {
        return Err("host request refused; see structured stdout".into());
    }
    Ok(())
}
fn drive_host(
    path: &Path,
) -> Result<orange_protocol::agent_host::Outcome, orange_protocol::agent_host::HostCode> {
    use orange_protocol::agent_host::{Command, HostCode, HostRequest};
    let mut bytes = Vec::new();
    std::io::stdin()
        .take(65537)
        .read_to_end(&mut bytes)
        .map_err(|_| HostCode::InvalidRequest)?;
    let req = HostRequest::decode(&bytes)?;
    let config: Config =
        serde_json::from_slice(&private_read(path).map_err(|_| HostCode::Forbidden)?)
            .map_err(|_| HostCode::InvalidRequest)?;
    if !orange_protocol::valid_id(&config.run.owner) {
        return Err(HostCode::Forbidden);
    }
    if matches!(
        req.command,
        Command::CreateThread { .. } | Command::CancelRun { .. }
    ) {
        return host_write(&config, None, &req);
    }
    let grant = config
        .workspace_grant(path)
        .map_err(|_| HostCode::Forbidden)?;
    if config.run.environment != grant.environment() {
        return Err(HostCode::Forbidden);
    }
    if req.command.is_read_only() {
        let mut reader = orange_agent_runtime::checkpoints::CheckpointReader::open(&config.journal)
            .map_err(host_open_error)?;
        return reader.execute(
            HostContext {
                owner: &config.run.owner,
                workspace: Some(&grant),
                new_run: None,
            },
            &req,
        );
    }
    host_write(&config, Some(&grant), &req)
}
fn host_write(
    config: &Config,
    grant: Option<&WorkspaceGrant>,
    request: &orange_protocol::agent_host::HostRequest,
) -> Result<orange_protocol::agent_host::Outcome, orange_protocol::agent_host::HostCode> {
    use orange_protocol::agent_host::{Command, HostCode};
    if let Command::StartRoutedRun { target, .. }
    | Command::StartRun { target, .. }
    | Command::StartQuotedRun { target, .. } = &request.command
        && config.run.run_id != target.run_id.as_str()
    {
        return Err(HostCode::Forbidden);
    }
    if let Command::StartRoutedRun { route, .. } = &request.command {
        let live = verified_model::route(config, route.policy).map_err(|_| HostCode::Forbidden)?;
        if &live != route {
            return Err(HostCode::Forbidden);
        }
    }
    if !matches!(request.command, Command::CreateThread { .. }) {
        if !config.journal.is_file() {
            return Err(HostCode::Forbidden);
        }
        let reader = orange_agent_runtime::checkpoints::CheckpointReader::open(&config.journal)
            .map_err(host_open_error)?;
        reader.check_host_write(&config.run.owner, grant, request)?;
    }
    let mut journal = Journal::open(&config.journal).map_err(host_open_error)?;
    journal.execute(
        HostContext {
            owner: &config.run.owner,
            workspace: grant,
            new_run: Some(&config.run),
        },
        request,
    )
}
#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    if args.get(2).map(String::as_str) == Some("host-request") {
        if args.len() != 3 {
            return emit_host(Err(orange_protocol::agent_host::HostCode::InvalidRequest));
        }
        return emit_host(drive_host(Path::new(&args[1])));
    }
    if let [_, mode] = args.as_slice()
        && matches!(mode.as_str(), "calendar-preview" | "calendar-forecast")
    {
        let mut bytes = Vec::new();
        std::io::stdin().take(16385).read_to_end(&mut bytes)?;
        if bytes.len() > 16384 {
            return Err("calendar input exceeds limit".into());
        }
        let output = if mode == "calendar-preview" {
            serde_json::to_string(&orange_agent_runtime::calendar::preview(
                &serde_json::from_slice(&bytes)?,
            )?)?
        } else {
            serde_json::to_string(&orange_agent_runtime::calendar::forecast(
                serde_json::from_slice(&bytes)?,
            )?)?
        };
        println!("{output}");
        return Ok(());
    }
    let command=args.get(2).map(String::as_str).ok_or("usage: local-agent PRIVATE_CONFIG COMMAND; editing requires separate authorize-edit, preview-edit and approve-edit")?;
    let checked_step = command == "step-from-checkpoint";
    let expected = match command {
        "checkpoint-head" | "fork-family" => 3,
        "workspace-consent" => 4,
        "schedule-consent" | "schedule-list" | "host-request" => 3,
        "schedule-activate" | "schedule-tick" => 6,
        "schedule-latest" => 5,
        "schedule-consent-status" | "schedule-consent-withdraw" => 5,
        "schedule-consent-preview" => 6,
        "checkpoint-get" => 4,
        "checkpoint-history" if args.len() == 5 && args[4] == "--cursor" => 5,
        "checkpoint-history" => 4,
        "checkpoint-save" if args.len() == 4 => 4,
        "checkpoint-save" => 5,
        "step-from-checkpoint" | "checkpoint-verify" => 4,
        "skills" | "skill-binding" | "review-skill" | "model-observation" => 3,
        "install-skill" | "uninstall-skill" => 5,
        "enable-skill" | "disable-skill" => 4,
        "pending-edits" if args.len() == 4 => 4,
        "pending-edits" => 3,
        "derive" | "fork" | "start" | "show" | "status" | "step" | "answer" | "cancel"
        | "grant-info" | "local-route" => 3,
        "approve" | "authorize-create" | "revoke-create" | "authorize-edit" | "revoke-edit"
        | "preview-edit" | "inspect-edit" => 4,
        "approve-create" | "approve-edit" => 5,
        _ => return Err("unknown command".into()),
    };
    if args.len() != expected {
        return Err(
            "wrong command argument count; approval requires the exact displayed digest".into(),
        );
    }
    let config: Config = serde_json::from_slice(&private_read(Path::new(&args[1]))?)?;
    if command == "schedule-latest" {
        let journal = orange_agent_runtime::checkpoints::CheckpointReader::open(&config.journal)?;
        let receipt = journal.latest_local_occurrence(&config.run.owner, &args[3], &args[4])?;
        println!("{}", serde_json::to_string(&receipt)?);
        return Ok(());
    }
    if matches!(
        command,
        "schedule-consent-status" | "schedule-consent-withdraw"
    ) {
        let mut journal = Journal::open(&config.journal)?;
        let receipt = if command == "schedule-consent-status" {
            journal.schedule_consent(&config.run.owner, &args[3], &args[4])?
        } else {
            journal.withdraw_schedule_consent(&config.run.owner, &args[3], &args[4])?
        };
        println!("{}", serde_json::to_string(&receipt)?);
        return Ok(());
    }
    if matches!(
        command,
        "checkpoint-get" | "checkpoint-history" | "fork-family"
    ) {
        let journal = orange_agent_runtime::checkpoints::CheckpointReader::open(&config.journal)?;
        if command == "fork-family" {
            println!(
                "{}",
                serde_json::to_string_pretty(
                    &journal.fork_family(&config.run.owner, &config.run.run_id)?
                )?
            );
            return Ok(());
        }
        if command == "checkpoint-get" {
            let receipt =
                journal.read_checkpoint(&config.run.owner, &config.run.run_id, &args[3])?;
            println!("{}", serde_json::to_string_pretty(&receipt)?);
            return Ok(());
        }
        let cursor = if args.len() == 5 {
            let mut bytes = Vec::new();
            std::io::stdin().take(4097).read_to_end(&mut bytes)?;
            if bytes.len() > 4096 {
                return Err("checkpoint cursor exceeds its limit".into());
            }
            Some(serde_json::from_slice(&bytes)?)
        } else {
            None
        };
        let page = journal.checkpoint_history(
            &config.run.owner,
            &config.run.run_id,
            args[3].parse()?,
            cursor.as_ref(),
        )?;
        println!("{}", serde_json::to_string_pretty(&page)?);
        return Ok(());
    }
    if matches!(
        command,
        "checkpoint-head" | "checkpoint-save" | "checkpoint-verify"
    ) {
        let mut journal = Journal::open(&config.journal)?;
        let owner = &config.run.owner;
        let run = &config.run.run_id;
        let view = match command {
            "checkpoint-head" => journal.latest_checkpoint(owner, run)?,
            "checkpoint-save" => Some(journal.save_checkpoint(
                owner,
                run,
                &args[3],
                args.get(4).map(String::as_str),
            )?),
            _ => Some(journal.verify_checkpoint_resume(owner, run, &args[3])?),
        };
        println!("{}", serde_json::to_string_pretty(&view)?);
        return Ok(());
    }
    let command = if checked_step { "step" } else { command };
    if matches!(
        command,
        "skills"
            | "skill-binding"
            | "enable-skill"
            | "disable-skill"
            | "review-skill"
            | "install-skill"
            | "uninstall-skill"
    ) {
        let mut journal = Journal::open(&config.journal)?;
        match command {
            "review-skill" | "install-skill" => {
                let mut bytes = Vec::new();
                std::io::stdin()
                    .take(orange_agent_runtime::skills::LOCAL_SKILL_MAX_BYTES as u64 + 1)
                    .read_to_end(&mut bytes)?;
                if command == "review-skill" {
                    println!(
                        "{}",
                        serde_json::to_string_pretty(
                            &journal.review_skill_package(&config.run.owner, &bytes)?
                        )?
                    );
                } else {
                    let revision = journal.install_skill_package(
                        &config.run.owner,
                        &bytes,
                        &args[3],
                        args[4].parse()?,
                    )?;
                    println!("{}", serde_json::json!({"installation_revision":revision}));
                }
            }
            "uninstall-skill" => {
                let pin = config
                    .skill
                    .as_ref()
                    .ok_or("Select the reviewed skill pin")?;
                let revision = journal.uninstall_skill_package(
                    &config.run.owner,
                    pin,
                    args[3].parse()?,
                    args[4].parse()?,
                )?;
                println!("{}", serde_json::json!({"installation_revision":revision}));
            }
            "skills" => println!(
                "{}",
                serde_json::to_string_pretty(&journal.skills(&config.run.owner)?)?
            ),
            "skill-binding" => println!(
                "{}",
                serde_json::to_string_pretty(
                    &journal.run_skill(&config.run.owner, &config.run.run_id)?
                )?
            ),
            _ => {
                let pin = config
                    .skill
                    .as_ref()
                    .ok_or("Select a catalog pin in the private configuration")?;
                let revision = journal.set_skill_enabled(
                    &config.run.owner,
                    pin,
                    args[3].parse()?,
                    command == "enable-skill",
                )?;
                println!(
                    "{}",
                    serde_json::json!({"pin":pin,"revision":revision,"enabled":command=="enable-skill"})
                );
            }
        }
        return Ok(());
    }
    if command == "model-observation" {
        let journal = Journal::open(&config.journal)?;
        println!(
            "{}",
            serde_json::to_string_pretty(
                &journal.latest_model_observation(&config.run.owner, &config.run.run_id)?
            )?
        );
        return Ok(());
    }
    if command == "status" {
        let journal = Journal::open(&config.journal)?;
        let view = journal.agent_view(&config.run.owner, &config.run.run_id)?;
        println!(
            "{}",
            serde_json::json!({"run_id":view.run_id,"phase":view.phase,"steps":view.steps,"invocations":view.invocations,"pending_operations":view.pending.len(),"awaiting_user":view.user_question.is_some(),"failure":view.failure})
        );
        return Ok(());
    }
    #[cfg(target_vendor = "apple")]
    if command == "pending-edits" {
        let journal = Journal::open(&config.journal)?;
        let ids = journal.agent_unresolved_patch_ids(
            &config.run.owner,
            &config.run.run_id,
            args.get(3).map(String::as_str),
            100,
        )?;
        let next = if ids.len() == 100 { ids.last() } else { None };
        println!(
            "{}",
            serde_json::json!({"operation_ids":ids,"next_before":next})
        );
        return Ok(());
    }
    #[cfg(not(target_vendor = "apple"))]
    if config.editing_consent_id.is_some()
        || matches!(
            command,
            "authorize-edit"
                | "revoke-edit"
                | "preview-edit"
                | "approve-edit"
                | "inspect-edit"
                | "pending-edits"
        )
    {
        return Err("editing is unavailable on this target".into());
    }
    if config.model_endpoint.is_some() == config.model_socket.is_some() {
        return Err("Exactly one local model transport is required".into());
    }
    let grant = config.workspace_grant(Path::new(&args[1]))?;
    if command == "local-route" {
        let route = verified_model::route(
            &config,
            orange_protocol::provider_route::RoutingPolicy::LocalOnly,
        )?;
        println!("{}", serde_json::to_string(&route)?);
        return Ok(());
    }
    if args[2] == "grant-info" {
        println!("{}", serde_json::json!({"environment":grant.environment()}));
        return Ok(());
    }
    if config.run.environment != grant.environment() {
        return Err(format!(
            "grant identity differs; expected environment {}",
            grant.environment()
        )
        .into());
    }
    if command == "schedule-list" {
        let reader = orange_agent_runtime::checkpoints::CheckpointReader::open(&config.journal)?;
        let rows = reader.local_schedule_inventory(&config.run.owner, &config.grant_id, &grant)?;
        println!("{}", serde_json::to_string(&rows)?);
        return Ok(());
    }
    if matches!(command, "schedule-activate" | "schedule-tick") {
        #[cfg(unix)]
        {
            if config.model_endpoint.is_some()
                || config.creation_consent_id.is_some()
                || config.editing_consent_id.is_some()
                || config.verbatim_read_path.is_some()
            {
                return Err("scheduled summaries require the registered private local model and read-only workspace".into());
            }
            let socket = config
                .model_socket
                .as_deref()
                .ok_or("private model socket required")?;
            let key = String::from_utf8(private_read(&config.model_key_file)?)?;
            let (facts, _) = verified_model::observed_cpu(
                &config.model_key_file,
                Some(socket),
                &config.run.model_version,
                config.context_tokens,
            )?;
            let client = LlamaClient::private_socket(
                socket,
                key.trim().into(),
                facts.alias.clone(),
                facts.context_tokens,
            )?;
            client.health().await?;
            let mut journal = Journal::open(&config.journal)?;
            if command == "schedule-activate" {
                let receipt = journal.activate_local_summary(
                    &config.run.owner,
                    &args[3],
                    &args[4],
                    &args[5],
                    &grant,
                    &facts,
                )?;
                println!("{}", serde_json::to_string(&receipt)?);
            } else {
                let tick = journal.tick_local_summary(
                    &config.run.owner,
                    &args[3],
                    &args[4],
                    &args[5],
                    &grant,
                    &facts,
                )?;
                let mut phase = None;
                if let Some(run) = tick.runnable_run_id.as_deref() {
                    let model = LocalModel(client.with_protocol(config.model_protocol), None);
                    let (stop, rx) = watch::channel(false);
                    let interrupt = tokio::spawn(async move {
                        let _ = tokio::signal::ctrl_c().await;
                        let _ = stop.send(true);
                    });
                    let result = journal
                        .advance_local_summary(
                            &config.run.owner,
                            orange_agent_runtime::schedules::ActivatedRun {
                                activation_id: &args[5],
                                run_id: run,
                            },
                            &grant,
                            &facts,
                            &model,
                            rx,
                        )
                        .await;
                    interrupt.abort();
                    phase = Some(result?.phase);
                }
                println!(
                    "{}",
                    serde_json::to_string(&serde_json::json!({"tick":tick,"phase":phase}))?
                );
            }
            return Ok(());
        }
        #[cfg(not(unix))]
        return Err("registered private model transport unavailable on this target".into());
    }
    if command == "workspace-consent" {
        let mut journal = Journal::open(&config.journal)?;
        let view = journal.authorize_workspace(
            &config.run.owner,
            &args[3],
            &config.workspace,
            &config.run.policy,
        )?;
        println!(
            "{}",
            serde_json::to_string(&serde_json::json!({"workspace_id":view.workspace_id,
            "revision":view.version,"environment":view.environment,"active":view.active}))?
        );
        return Ok(());
    }
    if command == "schedule-consent" {
        let mut input = Vec::new();
        std::io::stdin().take(524289).read_to_end(&mut input)?;
        if input.len() > 524288 {
            return Err("schedule consent input exceeds limit".into());
        }
        let req = serde_json::from_slice(&input)?;
        let mut journal = Journal::open(&config.journal)?;
        let receipt = journal.grant_summary_schedule(
            &config.run.owner,
            &req,
            &grant,
            &config.run.model_version,
        )?;
        println!("{}", serde_json::to_string(&receipt)?);
        return Ok(());
    }
    if command == "schedule-consent-preview" {
        let mut journal = Journal::open(&config.journal)?;
        let page = journal.consent_forecast(
            &config.run.owner,
            &args[3],
            &args[4],
            &grant,
            &config.run.model_version,
            args[5].parse()?,
        )?;
        println!("{}", serde_json::to_string(&page)?);
        return Ok(());
    }
    // Read user data before acquiring the exclusive Journal owner lock.
    let answer_input = if args[2] == "answer" {
        if args.len() != 3 {
            return Err("answer data must use stdin, not process arguments".into());
        }
        let mut bytes = Vec::new();
        std::io::stdin()
            .take(128 * 1024 + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() > 128 * 1024 {
            return Err("answer input exceeds bound".into());
        }
        Some(
            serde_json::from_slice::<orange_protocol::questions::AnswerUser>(&bytes)
                .map_err(|_| "invalid answer request")?,
        )
    } else {
        None
    };
    if command == "fork" || command == "derive" {
        if config.skill.is_some()
            || config.skill_activation_revision.is_some()
            || config.user_questions
            || config.editing_consent_id.is_some()
            || config.creation_consent_id.is_some()
            || config.verbatim_read_path.is_some()
        {
            return Err("fork requires a fresh plain Run configuration".into());
        }
        let mut bytes = Vec::new();
        std::io::stdin().take(4097).read_to_end(&mut bytes)?;
        if bytes.len() > 4096 {
            return Err("fork request exceeds limit".into());
        }
        let view = if command == "derive" {
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Request {
                origin: orange_agent_runtime::engine::ForkOrigin,
                purpose: orange_protocol::agent_host::DerivedPurpose,
            }
            let r: Request = serde_json::from_slice(&bytes)?;
            let observed = verified_model::route(
                &config,
                orange_protocol::provider_route::RoutingPolicy::LocalOnly,
            )?;
            {
                let reader =
                    orange_agent_runtime::checkpoints::CheckpointReader::open(&config.journal)?;
                reader.check_derived_model(&config.run, &r.origin, r.purpose, &grant, &observed)?;
            }
            let mut journal = Journal::open(&config.journal)?;
            journal
                .derive_local_answer(&config.run, &r.origin, r.purpose, &grant)
                .await?
        } else {
            let origin = serde_json::from_slice(&bytes)?;
            let mut journal = Journal::open(&config.journal)?;
            journal
                .fork_agent(&config.run, &origin, config.prompt, &grant)
                .await?
        };
        println!("{}", serde_json::to_string_pretty(&view)?);
        return Ok(());
    }
    let mut journal = Journal::open(&config.journal)?;
    if checked_step {
        journal.verify_checkpoint_resume(&config.run.owner, &config.run.run_id, &args[3])?;
    }
    // Configured exclusions may include readonly model assets, not writable
    // private state namespaces. WorkspaceGrant already rejects overlap with
    // every exclusion; creation must match that independently checked resource.
    if args[2] == "authorize-create" {
        if args.len() != 4 {
            return Err("explicit create consent request ID required".into());
        }
        let create = journal.authorize_file_creation(
            &config.run.owner,
            &args[3],
            &config.run.policy,
            &config.workspace,
        )?;
        if create.resource_identity() != grant.resource_identity() {
            create.request_revoke();
            journal.revoke_file_creation(
                &config.run.owner,
                create.consent_id(),
                &create.consent_version(),
            )?;
            return Err("workspace identity changed during create authorization".into());
        }
        println!(
            "{}",
            serde_json::to_string_pretty(
                &journal.creation_consent(&config.run.owner, create.consent_id())?
            )?
        );
        return Ok(());
    }
    if args[2] == "revoke-create" {
        if args.len() != 4 {
            return Err("exact consent version required".into());
        }
        let id = config
            .creation_consent_id
            .as_deref()
            .ok_or("explicit consent ID required")?;
        journal.revoke_file_creation(&config.run.owner, id, &args[3])?;
        println!(
            "{}",
            serde_json::to_string_pretty(&journal.creation_consent(&config.run.owner, id)?)?
        );
        return Ok(());
    }
    #[cfg(target_vendor = "apple")]
    match command {
        "authorize-edit" => {
            let edit = journal.authorize_file_edit(
                &config.run.owner,
                &args[3],
                &config.run.policy,
                &config.workspace,
            )?;
            if edit.resource_identity() != grant.resource_identity() {
                edit.request_revoke();
                journal.revoke_file_edit(
                    &config.run.owner,
                    edit.consent_id(),
                    &edit
                        .consent_version()
                        .ok_or("durable consent version required")?,
                )?;
                return Err("workspace identity changed during edit authorization".into());
            }
            println!(
                "{}",
                serde_json::to_string_pretty(
                    &journal.editing_consent(&config.run.owner, edit.consent_id())?
                )?
            );
            return Ok(());
        }
        "revoke-edit" => {
            let id = config
                .editing_consent_id
                .as_deref()
                .ok_or("explicit edit consent ID required")?;
            journal.revoke_file_edit(&config.run.owner, id, &args[3])?;
            println!(
                "{}",
                serde_json::to_string_pretty(&journal.editing_consent(&config.run.owner, id)?)?
            );
            return Ok(());
        }
        "inspect-edit" => {
            let observed = journal
                .inspect_patch_recovery(&config.run.owner, &args[3], &grant)
                .await?;
            println!("{}", serde_json::to_string_pretty(observed.snapshot()?)?);
            return Ok(());
        }
        _ => {}
    }
    let create = if matches!(
        command,
        "start" | "step" | "approve-create" | "preview-edit" | "approve-edit"
    ) {
        config
            .creation_consent_id
            .as_deref()
            .map(|id| journal.restore_file_creation(&config.run.owner, id))
            .transpose()?
    } else {
        None
    };
    #[cfg(target_vendor = "apple")]
    let edit = if matches!(command, "start" | "step" | "preview-edit" | "approve-edit") {
        config
            .editing_consent_id
            .as_deref()
            .map(|id| journal.restore_file_edit(&config.run.owner, id))
            .transpose()?
    } else {
        None
    };
    #[cfg(target_vendor = "apple")]
    if command == "preview-edit" || command == "approve-edit" {
        let edit = edit.as_ref().ok_or("explicit edit consent ID required")?;
        let authority = orange_agent_runtime::engine::EditingAuthority {
            read: &grant,
            create: create.as_ref(),
            edit,
        };
        if command == "preview-edit" {
            let preview = journal
                .agent_patch_preview(&config.run.owner, &config.run.run_id, &args[3], authority)
                .await?;
            println!("{}", serde_json::to_string_pretty(&preview)?);
            return Ok(());
        }
        let seconds = i64::try_from(
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)?
                .as_secs(),
        )?;
        journal
            .approve_agent_editing(
                &config.run.owner,
                &config.run.run_id,
                orange_agent_runtime::engine::EditingApproval {
                    operation_id: &args[3],
                    preview_digest: &args[4],
                    expires_at: (seconds + 60).min(config.run.deadline_unix),
                },
                authority,
            )
            .await?;
        let view = journal
            .agent_view_authorized(&config.run.owner, &config.run.run_id, &grant)
            .await?;
        println!("{}", serde_json::to_string_pretty(&view)?);
        return Ok(());
    }
    if command == "start" && config.skill_activation_revision.is_some() && config.skill.is_none() {
        return Err("Activation revision requires a skill pin".into());
    }
    let view = match command {
        "start" if config.verbatim_read_path.is_some() => journal.start_verbatim_source_skill(
            &config.run,
            config
                .skill
                .as_ref()
                .ok_or("source-grounded skill required")?,
            config.skill_activation_revision,
            config.prompt,
            &grant,
            config
                .verbatim_read_path
                .as_deref()
                .ok_or("source path required")?,
        )?,
        #[cfg(target_vendor = "apple")]
        "start"
            if config
                .skill
                .as_ref()
                .is_some_and(|p| p.id == "orange.reviewed-patch") =>
        {
            journal.start_agent_patch_skill(
                &config.run,
                config.skill.as_ref().expect("selected patch template"),
                config.skill_activation_revision,
                config.prompt,
                orange_agent_runtime::engine::EditingAuthority {
                    read: &grant,
                    create: create.as_ref(),
                    edit: edit.as_ref().ok_or("separate edit consent required")?,
                },
            )?
        }
        "start" if config.skill.is_some() => journal.start_agent_skill_reviewed(
            &config.run,
            config.skill.as_ref().expect("selected skill"),
            config.skill_activation_revision,
            config.prompt,
            &grant,
        )?,
        "start" => {
            let messages = vec![Message::plain(Role::User, config.prompt)];
            #[cfg(target_vendor = "apple")]
            {
                if let Some(edit) = &edit {
                    journal.start_agent_editing(
                        &config.run,
                        messages,
                        orange_agent_runtime::engine::EditingAuthority {
                            read: &grant,
                            create: create.as_ref(),
                            edit,
                        },
                        config.user_questions,
                    )?
                } else {
                    start_base(
                        &mut journal,
                        &config.run,
                        messages,
                        &grant,
                        create.as_ref(),
                        config.user_questions,
                    )?
                }
            }
            #[cfg(not(target_vendor = "apple"))]
            start_base(
                &mut journal,
                &config.run,
                messages,
                &grant,
                create.as_ref(),
                config.user_questions,
            )?
        }
        "show" => {
            journal
                .agent_view_authorized(&config.run.owner, &config.run.run_id, &grant)
                .await?
        }
        "answer" => {
            let answer = answer_input.as_ref().ok_or("answer input required")?;
            let (sender, receiver) = watch::channel(false);
            let signal = tokio::spawn(async move {
                let _ = tokio::signal::ctrl_c().await;
                let _ = sender.send(true);
            });
            let result = journal
                .answer_agent_question(
                    &config.run.owner,
                    &config.run.run_id,
                    answer,
                    &grant,
                    receiver,
                )
                .await;
            signal.abort();
            result?
        }
        "approve-create" => {
            if args.len() != 5 {
                return Err("operation ID and reviewed argument digest required".into());
            }
            let create = create.as_ref().ok_or("explicit consent ID required")?;
            let seconds = i64::try_from(
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)?
                    .as_secs(),
            )?;
            journal
                .approve_agent_creation(
                    &config.run.owner,
                    &config.run.run_id,
                    CreationApproval {
                        operation_id: &args[3],
                        argument_digest: &args[4],
                        expires_at: (seconds + 60).min(config.run.deadline_unix),
                    },
                    &grant,
                    create,
                )
                .await?;
            journal
                .agent_view_authorized(&config.run.owner, &config.run.run_id, &grant)
                .await?
        }
        "approve" => {
            let id = args
                .get(3)
                .ok_or("operation ID required; inspect show before approval")?;
            let seconds = i64::try_from(
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)?
                    .as_secs(),
            )?;
            journal.approve_agent_tool(
                &config.run.owner,
                &config.run.run_id,
                id,
                (seconds + 60).min(config.run.deadline_unix),
                &grant,
            )?;
            journal
                .agent_view_authorized(&config.run.owner, &config.run.run_id, &grant)
                .await?
        }
        "cancel" => {
            let view = journal.cancel_agent(&config.run.owner, &config.run.run_id, &grant)?;
            grant.wait_drained().await;
            view
        }
        "step" => {
            let key = String::from_utf8(private_read(&config.model_key_file)?)?;
            if journal
                .run_skill(&config.run.owner, &config.run.run_id)?
                .is_some_and(|p| {
                    matches!(
                        p.id.as_str(),
                        "orange.code-review" | "orange.reviewed-patch"
                    )
                })
            {
                verified_model::check(
                    &config.model_key_file,
                    config.model_socket.as_deref(),
                    &config.run.model_version,
                    config.context_tokens,
                )?;
            }
            let client = match (&config.model_endpoint, &config.model_socket) {
                (Some(endpoint), None) => LlamaClient::new(
                    endpoint,
                    key.trim().into(),
                    config.run.model_version.clone(),
                    config.context_tokens,
                )?,
                #[cfg(unix)]
                (None, Some(socket)) => LlamaClient::private_socket(
                    socket,
                    key.trim().into(),
                    config.run.model_version.clone(),
                    config.context_tokens,
                )?,
                _ => return Err("Local model transport unavailable on this target".into()),
            };
            let observed = journal
                .model_route(&config.run.owner, &config.run.run_id)?
                .map(|bound| verified_model::route(&config, bound.policy))
                .transpose()?;
            let model = LocalModel(client.with_protocol(config.model_protocol), observed);
            let (sender, receiver) = watch::channel(false);
            let signal = tokio::spawn(async move {
                let _ = tokio::signal::ctrl_c().await;
                let _ = sender.send(true);
            });
            #[cfg(target_vendor = "apple")]
            let result = if let Some(edit) = &edit {
                journal
                    .advance_agent_editing(
                        &config.run.owner,
                        &config.run.run_id,
                        orange_agent_runtime::engine::EditingAuthority {
                            read: &grant,
                            create: create.as_ref(),
                            edit,
                        },
                        &model,
                        receiver,
                    )
                    .await
            } else {
                advance_base(
                    &mut journal,
                    &config.run,
                    &grant,
                    create.as_ref(),
                    &model,
                    receiver,
                )
                .await
            };
            #[cfg(not(target_vendor = "apple"))]
            let result = advance_base(
                &mut journal,
                &config.run,
                &grant,
                create.as_ref(),
                &model,
                receiver,
            )
            .await;
            signal.abort();
            #[cfg(target_vendor = "apple")]
            if let Some(edit) = &edit {
                edit.wait_drained().await;
            }
            let view = result?;
            grant.wait_drained().await;
            if let Some(create) = &create {
                create.wait_drained().await;
            }
            view
        }
        _ => return Err("unknown command".into()),
    };
    let view = if journal
        .run_skill(&config.run.owner, &config.run.run_id)?
        .is_some()
        || view.final_text.is_some()
        || !view.pending.is_empty()
        || view.user_question.is_some()
    {
        journal
            .agent_view_authorized(&config.run.owner, &config.run.run_id, &grant)
            .await?
    } else {
        view
    };
    println!("{}", serde_json::to_string_pretty(&view)?);
    Ok(())
}

fn start_base(
    journal: &mut Journal,
    run: &RunConfig,
    messages: Vec<Message>,
    read: &WorkspaceGrant,
    create: Option<&orange_agent_runtime::workspace::creation::CreateFileGrant>,
    questions: bool,
) -> Result<orange_agent_runtime::engine::RunView, orange_agent_runtime::engine::EngineError> {
    if let Some(create) = create {
        journal.start_agent_creating(run, messages, read, create, questions)
    } else if questions {
        journal.start_agent_interactive(run, messages, read)
    } else {
        journal.start_agent(run, messages, read)
    }
}
async fn advance_base(
    journal: &mut Journal,
    run: &RunConfig,
    read: &WorkspaceGrant,
    create: Option<&orange_agent_runtime::workspace::creation::CreateFileGrant>,
    model: &impl ModelGateway,
    cancel: watch::Receiver<bool>,
) -> Result<orange_agent_runtime::engine::RunView, orange_agent_runtime::engine::EngineError> {
    if let Some(create) = create {
        journal
            .advance_agent_creating(&run.owner, &run.run_id, read, create, model, cancel)
            .await
    } else {
        journal
            .advance_agent(&run.owner, &run.run_id, read, model, cancel)
            .await
    }
}
