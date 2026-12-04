#[cfg(unix)]
use super::private_read;
#[cfg(unix)]
use serde::Deserialize;
use std::path::Path;
#[cfg(unix)]
use std::path::PathBuf;

#[cfg(unix)]
#[derive(Deserialize)]
struct HostProfile {
    protocol: u32,
    runtime_directory: PathBuf,
    socket_directory: Option<PathBuf>,
    instance_id: String,
    model_version: String,
    model_sha256: String,
    executable_sha256: String,
    model_bytes: u64,
    context_tokens: u32,
}

/// A qualified template may use only the private process registered by the model host.
/// The key is read before this check so a concurrently replaced instance cannot inherit a new key.
#[cfg(unix)]
fn read_cpu(
    key: &Path,
    socket: Option<&Path>,
    model_version: &str,
    context: u32,
    require_private_ipc: bool,
) -> Result<
    (
        orange_protocol::local_model::LocalModelIdentity,
        u64,
        String,
    ),
    Box<dyn std::error::Error>,
> {
    use orange_model_runtime::supervisor::ProcessRecord;
    use orange_protocol::local_model::LocalModelIdentity;
    use std::os::unix::fs::{FileTypeExt, PermissionsExt};
    let rejected = "qualified model process mismatch";
    let root = key.parent().ok_or(rejected)?;
    let root_meta = std::fs::symlink_metadata(root)?;
    if !root.is_absolute()
        || !root_meta.is_dir()
        || root_meta.permissions().mode() & 0o077 != 0
        || key.file_name().and_then(|n| n.to_str()) != Some("api.key")
    {
        return Err(rejected.into());
    }
    let profile: HostProfile = serde_json::from_slice(&private_read(&root.join("profile.json"))?)?;
    let live: ProcessRecord = serde_json::from_slice(&private_read(&root.join("process.json"))?)?;
    let socket = socket.ok_or(rejected)?;
    let ipc = profile
        .socket_directory
        .as_ref()
        .unwrap_or(&profile.runtime_directory);
    let ipc_meta = std::fs::symlink_metadata(ipc)?;
    if require_private_ipc
        && (!ipc.is_absolute() || !ipc_meta.is_dir() || ipc_meta.permissions().mode() & 0o077 != 0)
    {
        return Err(rejected.into());
    }
    let socket_meta = std::fs::symlink_metadata(socket)?;
    let facts = LocalModelIdentity {
        alias: profile.model_version,
        model_sha256: profile.model_sha256,
        executable_sha256: profile.executable_sha256,
        context_tokens: profile.context_tokens,
    };
    if !socket_meta.file_type().is_socket()
        || socket.canonicalize()? != ipc.canonicalize()?.join("engine.sock")
        || profile.protocol != 1
        || profile.runtime_directory.canonicalize()? != root.canonicalize()?
        || !live.cpu_only
        || live.phase != "ready"
        || live.pid.is_none()
        || live.instance_id != profile.instance_id
        || facts.alias != model_version
        || live.model_version != facts.alias
        || live.model_sha256 != facts.model_sha256
        || live.executable_sha256 != facts.executable_sha256
        || facts.context_tokens != context
        || profile.model_bytes == 0
    {
        return Err(rejected.into());
    }
    facts.connection_id().map_err(|_| rejected)?;
    Ok((facts, profile.model_bytes, live.instance_id))
}

#[cfg(unix)]
pub(super) fn observed_cpu(
    key: &Path,
    socket: Option<&Path>,
    model_version: &str,
    context: u32,
) -> Result<(orange_protocol::local_model::LocalModelIdentity, u64), Box<dyn std::error::Error>> {
    let (facts, bytes, _) = read_cpu(key, socket, model_version, context, true)?;
    Ok((facts, bytes))
}

#[cfg(unix)]
pub(super) fn check(
    key: &Path,
    socket: Option<&Path>,
    model_version: &str,
    context: u32,
) -> Result<(), Box<dyn std::error::Error>> {
    let (facts, bytes, _) = read_cpu(key, socket, model_version, context, false)?;
    let rejected = "qualified model process mismatch";
    if !facts.matches_local_7b().map_err(|_| rejected)?
        || bytes
            != orange_protocol::local_model::local_7b_pin()
                .map_err(|_| rejected)?
                .bytes
    {
        return Err(rejected.into());
    }
    Ok(())
}

#[cfg(not(unix))]
pub(super) fn check(
    _: &Path,
    _: Option<&Path>,
    _: &str,
    _: u32,
) -> Result<(), Box<dyn std::error::Error>> {
    Err("qualified local CPU model service is unavailable on this target".into())
}

#[cfg(unix)]
pub(super) fn route(
    config: &super::Config,
    policy: orange_protocol::provider_route::RoutingPolicy,
) -> Result<orange_protocol::provider_route::ProviderRoute, Box<dyn std::error::Error>> {
    use orange_model_runtime::llama::LocalTextProtocol;
    use orange_protocol::model_capabilities::ModelProtocol;
    use orange_protocol::provider_route::{ModelEndpoint, ProviderRoute};
    if config.model_endpoint.is_some() {
        return Err("route-bound local Runs require a private model socket".into());
    }
    let socket = config
        .model_socket
        .as_deref()
        .ok_or("missing private model socket")?;
    let (facts, _, instance) = read_cpu(
        &config.model_key_file,
        Some(socket),
        &config.run.model_version,
        config.context_tokens,
        true,
    )?;
    let caps = orange_model_runtime::capabilities::bundled(&config.run.model_version)?;
    if !caps
        .descriptor
        .chat_template
        .as_ref()
        .is_some_and(|pin| pin.artifact_sha256 == facts.model_sha256)
    {
        return Err("running model differs from the selected capability release".into());
    }
    let connection_id = facts
        .connection_id()
        .map_err(|_| "invalid connection identity")?;
    let pin = |purpose: &str, path: &Path| -> Result<String, Box<dyn std::error::Error>> {
        let p = path.canonicalize()?;
        orange_protocol::request_digest(
            purpose,
            &(
                &config.run.owner,
                &instance,
                p.to_str().ok_or("non UTF-8 private path")?,
            ),
        )
        .map_err(|_| "could not bind private endpoint".into())
    };
    let endpoint = ModelEndpoint::LocalModelHost {
        connection_id,
        endpoint_sha256: pin("model.route.private-socket.v1", socket)?,
        credential_scope_sha256: pin("model.route.owner-credential.v1", &config.model_key_file)?,
    };
    Ok(ProviderRoute {
        schema_version: 1,
        policy,
        endpoint,
        protocol: match config.model_protocol {
            LocalTextProtocol::Responses => ModelProtocol::Responses,
            LocalTextProtocol::ChatCompletions => ModelProtocol::ChatCompletions,
        },
        model_version: config.run.model_version.clone(),
        capability_sha256: caps.capability_sha256,
    })
}

#[cfg(not(unix))]
pub(super) fn route(
    _: &super::Config,
    _: orange_protocol::provider_route::RoutingPolicy,
) -> Result<orange_protocol::provider_route::ProviderRoute, Box<dyn std::error::Error>> {
    Err("private model endpoint observations are unavailable on this target".into())
}
