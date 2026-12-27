//! Owned backend process. Callers must reserve this private directory
//! outside every workspace grant. The CPU entry points never select an accelerator.
use crate::llama::LlamaClient;
use orange_protocol::{valid_digest, valid_id};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::{
        ffi::OsStrExt,
        fs::{FileTypeExt, MetadataExt, OpenOptionsExt},
    },
    path::{Path, PathBuf},
    process::{ExitStatus, Stdio},
    sync::Arc,
    time::Duration,
};
use tokio::process::{Child, Command};
mod owner;
pub use owner::{CpuRecovery, inspect_personal_cpu, recover_personal_cpu};

#[derive(Debug, thiserror::Error)]
pub enum ProcessError {
    #[error("invalid or nonprivate runtime profile")]
    Invalid,
    #[error("another model instance retains the execution lease")]
    Busy,
    #[error("unresolved prior process requires reconciliation")]
    RecoveryRequired,
    #[error("model/backend artifact integrity mismatch")]
    Integrity,
    #[error("model process did not become ready")]
    Startup,
    #[error("model startup cancelled after confirmed cleanup")]
    Cancelled,
    #[error("model process cleanup is not confirmed")]
    CleanupUnknown,
    #[error("runtime filesystem operation failed")]
    Io(#[from] std::io::Error),
}
/// Constructed by the trusted installer/profile registry, never model arguments.
pub struct CpuProfile {
    /// Trusted private IPC directory, optionally shorter than durable state.
    /// Contains only the socket and a non-secret binding to this state root.
    pub socket_directory: Option<PathBuf>,
    pub executable: PathBuf,
    pub executable_sha256: String,
    pub model: PathBuf,
    pub model_sha256: String,
    pub model_bytes: u64,
    pub model_version: String,
    pub context_tokens: u32,
    pub startup_timeout: Duration,
}
impl CpuProfile {
    fn market_compatible(&self) -> bool {
        crate::market_text::valid_profile(
            &self.model_version,
            &self.model_sha256,
            self.model_bytes,
            self.context_tokens,
        )
    }

    /// Reject an invalid backend or model before advertising a profile.
    /// Launch repeats the verification while holding the execution lease.
    pub fn verify_artifacts(&self) -> Result<(), ProcessError> {
        if !self.market_compatible() {
            return Err(ProcessError::Integrity);
        }
        verify_file(
            &self.executable,
            &self.executable_sha256,
            None,
            128 * 1024 * 1024,
            false,
        )?;
        verify_file(
            &self.model,
            &self.model_sha256,
            Some(self.model_bytes),
            64 * 1024 * 1024 * 1024,
            true,
        )
    }
    pub fn execution_digest(&self) -> Result<String, crate::ModelError> {
        self.execution_digest_with_threads(2)
    }
    pub fn execution_digest_with_threads(&self, threads: u16) -> Result<String, crate::ModelError> {
        if !(1..=16).contains(&threads) || !self.market_compatible() {
            return Err(crate::ModelError::Invalid);
        }
        orange_protocol::request_digest("orange-owned-cpu-v1",&serde_json::json!({"backend_sha256":self.executable_sha256,"model_sha256":self.model_sha256,"model_bytes":self.model_bytes.to_string(),"model_version":self.model_version,"context_tokens":self.context_tokens,"startup_timeout_ms":self.startup_timeout.as_millis().to_string(),"gpu_layers":0,"parallel":1,"threads":threads})).map_err(|_|crate::ModelError::Invalid)
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProcessRecord {
    pub instance_id: String,
    pub model_version: String,
    pub executable_sha256: String,
    pub model_sha256: String,
    pub phase: String,
    pub pid: Option<u32>,
    pub exit_code: Option<i32>,
    pub cpu_only: bool,
}
pub struct ManagedCpuModel {
    child: Child,
    root: PathBuf,
    socket: PrivateEndpoint,
    record: ProcessRecord,
    lease: Option<Arc<File>>,
    evidence: Option<owner::Evidence>,
    client: Option<LlamaClient>,
    stopped: bool,
}
impl ManagedCpuModel {
    pub async fn launch(root: &Path, profile: CpuProfile) -> Result<Self, ProcessError> {
        let (_keep, receiver) = tokio::sync::watch::channel(false);
        Self::launch_with_cancel(root, profile, receiver).await
    }
    pub async fn launch_with_cancel(
        root: &Path,
        profile: CpuProfile,
        cancellation: tokio::sync::watch::Receiver<bool>,
    ) -> Result<Self, ProcessError> {
        Self::launch_from_host(root, profile, cancellation, None).await
    }
    /// Trusted supervisor may preallocate an instance identity to bind an OS job
    /// and its private control channel to this exact model startup. Never reuse it.
    pub async fn launch_from_host(
        root: &Path,
        profile: CpuProfile,
        cancellation: tokio::sync::watch::Receiver<bool>,
        instance_id: Option<String>,
    ) -> Result<Self, ProcessError> {
        Self::launch_from_host_with_threads(root, profile, cancellation, instance_id, 2).await
    }
    /// Explicit local allocation. The public Worker and metering callers keep their pinned two-thread profile.
    pub async fn launch_from_host_with_threads(
        root: &Path,
        profile: CpuProfile,
        cancellation: tokio::sync::watch::Receiver<bool>,
        instance_id: Option<String>,
        threads: u16,
    ) -> Result<Self, ProcessError> {
        Self::launch_selected(
            root,
            profile,
            cancellation,
            instance_id,
            threads,
            None,
            false,
        )
        .await
    }

    /// Only the pinned standalone personal CPU backend is qualified for
    /// parent-pipe monitoring. Other deployments retain the original lease.
    pub async fn launch_personal_cpu(
        root: &Path,
        profile: CpuProfile,
        cancellation: tokio::sync::watch::Receiver<bool>,
    ) -> Result<Self, ProcessError> {
        let guarded = owner::supported(&profile);
        Self::launch_selected(root, profile, cancellation, None, 2, None, guarded).await
    }

    /// A separate entry point for a single physical GPU selected by the
    /// personal node broker. The caller must independently verify residency.
    pub async fn launch_personal_nvidia(
        root: &Path,
        profile: CpuProfile,
        cancellation: tokio::sync::watch::Receiver<bool>,
        gpu_uuid: &str,
    ) -> Result<Self, ProcessError> {
        Self::launch_nvidia(root, profile, cancellation, gpu_uuid, None).await
    }

    /// The authenticated contributor preallocates a journal identity. It
    /// must independently validate the board, process and memory budget.
    pub async fn launch_contributor_nvidia(
        root: &Path,
        profile: CpuProfile,
        cancellation: tokio::sync::watch::Receiver<bool>,
        gpu_uuid: &str,
        instance_id: String,
    ) -> Result<Self, ProcessError> {
        Self::launch_nvidia(root, profile, cancellation, gpu_uuid, Some(instance_id)).await
    }
    async fn launch_nvidia(
        root: &Path,
        profile: CpuProfile,
        cancellation: tokio::sync::watch::Receiver<bool>,
        gpu_uuid: &str,
        instance_id: Option<String>,
    ) -> Result<Self, ProcessError> {
        if !cfg!(target_os = "linux")
            || !gpu_uuid.strip_prefix("GPU-").is_some_and(|s| {
                uuid::Uuid::parse_str(s).is_ok_and(|id| !id.is_nil() && id.to_string() == s)
            })
        {
            return Err(ProcessError::Invalid);
        }
        Self::launch_selected(
            root,
            profile,
            cancellation,
            instance_id,
            2,
            Some(gpu_uuid),
            false,
        )
        .await
    }
    async fn launch_selected(
        root: &Path,
        profile: CpuProfile,
        mut cancellation: tokio::sync::watch::Receiver<bool>,
        instance_id: Option<String>,
        threads: u16,
        gpu: Option<&str>,
        owner_pipe: bool,
    ) -> Result<Self, ProcessError> {
        if !(1..=16).contains(&threads) {
            return Err(ProcessError::Invalid);
        }
        if *cancellation.borrow() || cancellation.has_changed().is_err() {
            return Err(ProcessError::Cancelled);
        }
        if !root.is_absolute()
            || instance_id.as_ref().is_some_and(|id| !valid_id(id))
            || !profile.executable.is_absolute()
            || !profile.model.is_absolute()
            || root.is_symlink()
            || !valid_id(&profile.model_version)
            || !profile.market_compatible()
            || !valid_digest(&profile.executable_sha256)
            || !valid_digest(&profile.model_sha256)
            || profile.model_bytes < 4
            || profile.model_bytes > 64 * 1024 * 1024 * 1024
            || !(256..=32768).contains(&profile.context_tokens)
            || profile.startup_timeout < Duration::from_secs(1)
            || profile.startup_timeout > Duration::from_secs(120)
        {
            return Err(ProcessError::Invalid);
        }
        let metadata = fs::symlink_metadata(root)?;
        if !metadata.is_dir() || metadata.mode() & 0o077 != 0 {
            return Err(ProcessError::Invalid);
        }
        let root = root.canonicalize()?;
        let socket = PrivateEndpoint::open(&root, profile.socket_directory.as_deref())?;
        let lease = Arc::new(owner::lease(&root, owner_pipe)?);
        lease.try_lock().map_err(|_| ProcessError::Busy)?;
        let prior = root.join("process.json");
        if fs::symlink_metadata(&prior).is_ok() {
            let bytes = private_read(&prior, 16 * 1024)?;
            let record: ProcessRecord =
                serde_json::from_slice(&bytes).map_err(|_| ProcessError::RecoveryRequired)?;
            if record.phase != "stopped"
                || record.cpu_only != gpu.is_none()
                || !valid_id(&record.instance_id)
                || !valid_id(&record.model_version)
                || !valid_digest(&record.executable_sha256)
                || !valid_digest(&record.model_sha256)
            {
                return Err(ProcessError::RecoveryRequired);
            }
            if instance_id.as_deref() == Some(record.instance_id.as_str()) {
                return Err(ProcessError::Invalid);
            }
        }
        let hash_lease = lease.clone();
        let profile = tokio::task::spawn_blocking(move || {
            let _lease = hash_lease;
            profile.verify_artifacts()?;
            Ok::<_, ProcessError>(profile)
        })
        .await
        .map_err(|_| ProcessError::Integrity)??;
        if *cancellation.borrow() || cancellation.has_changed().is_err() {
            return Err(ProcessError::Cancelled);
        }
        if fs::symlink_metadata(&socket.path).is_ok() {
            // A confirmed shutdown removes the socket before its stopped receipt.
            // Any remaining endpoint is unresolved; never unlink a live listener.
            return Err(ProcessError::RecoveryRequired);
        }
        let key =
            uuid::Uuid::new_v4().simple().to_string() + &uuid::Uuid::new_v4().simple().to_string();
        let key_path = root.join("api.key");
        write_private(&key_path, key.as_bytes())?;
        let record = ProcessRecord {
            instance_id: instance_id.unwrap_or_else(|| uuid::Uuid::new_v4().to_string()),
            model_version: profile.model_version.clone(),
            executable_sha256: profile.executable_sha256,
            model_sha256: profile.model_sha256,
            phase: "starting".into(),
            pid: None,
            exit_code: None,
            cpu_only: gpu.is_none(),
        };
        save_record(&root, &record)?;
        let mut command = Command::new(&profile.executable);
        command.env_clear();
        if owner_pipe {
            // The pinned server uses the presence of ROUTER_PORT to monitor
            // stdin. The inference endpoint remains a private Unix socket.
            command
                .env("LLAMA_SERVER_ROUTER_PORT", "0")
                .env("LLAMA_SERVER_CHILD_ROLE", "instance")
                .stdin(Stdio::piped())
                // The lease is read-only. No model logs can be written to it.
                .stderr(Stdio::from(lease.try_clone()?));
        } else {
            command
                .stdin(Stdio::from(lease.try_clone()?))
                .stderr(Stdio::null());
        }
        let market = profile.model_version == crate::market_text::VERSION;
        if let Some(id) = gpu {
            command.env("CUDA_VISIBLE_DEVICES", id);
        } else if market {
            command
                .env("CUDA_VISIBLE_DEVICES", "")
                .args(["--device", "none"]);
        }
        // The trusted CPU counter and the GPU must render the same input.
        // Keep the historical private GPU profiles unchanged.
        if market
            || (gpu.is_some()
                && matches!(
                    profile.model_version.as_str(),
                    "orange-private-qwen3-14b" | "orange-private-qwen35-9b"
                ))
        {
            command.args([
                "--offline",
                "--no-mmproj",
                "--reasoning-budget",
                "0",
                "--chat-template-kwargs",
                r#"{"enable_thinking":false}"#,
            ]);
        }
        let child = command
            .args(["--model"])
            .arg(&profile.model)
            .args(["--host"])
            .arg(&socket.path)
            .args(["--api-key-file"])
            .arg(&key_path)
            .args([
                "--alias",
                &profile.model_version,
                "--ctx-size",
                &profile.context_tokens.to_string(),
                "--threads",
                &threads.to_string(),
                "--parallel",
                "1",
                "--n-gpu-layers",
                if gpu.is_some() { "99" } else { "0" },
            ])
            .args([
                "--threads-http",
                "2",
                "--no-ui",
                "--no-ui-mcp-proxy",
                "--jinja",
                "--no-context-shift",
            ])
            .current_dir(&root)
            .stdout(Stdio::null())
            .kill_on_drop(true)
            .spawn();
        let child = match child {
            Ok(child) => child,
            Err(error) => {
                fs::remove_file(&key_path)?;
                let mut failed = record;
                failed.phase = "stopped".into();
                save_record(&root, &failed)?;
                return Err(error.into());
            }
        };
        let mut managed = Self {
            child,
            root,
            socket,
            record,
            lease: Some(lease),
            evidence: None,
            client: None,
            stopped: false,
        };
        managed.record.pid = managed.child.id();
        managed.evidence = if owner_pipe {
            Some(owner::begin(&managed, &key)?)
        } else {
            None
        };
        save_record(&managed.root, &managed.record)?;
        let ready = tokio::select! {
            _=cancellation.changed()=>None,
            result=tokio::time::timeout(profile.startup_timeout, async {
            loop {
                if managed.child.try_wait()?.is_some() {
                    return Err(ProcessError::Startup);
                }
                let first = managed.socket.identity.is_none();
                managed.socket.observe()?;
                if owner_pipe && first && managed.socket.identity.is_some() {
                    owner::bind_socket(&mut managed)?;
                }
                if owner_pipe && managed.socket.identity.is_none() {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                    continue;
                }
                if let Ok(client) = LlamaClient::private_socket(
                    &managed.socket.path,
                    key.clone(),
                    profile.model_version.clone(),
                    profile.context_tokens,
                ) && client.health().await.is_ok()
                {
                    return Ok(client);
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        })=>Some(result),
        };
        if ready.is_none() || *cancellation.borrow() || cancellation.has_changed().is_err() {
            managed.shutdown().await?;
            return Err(ProcessError::Cancelled);
        }
        match ready {
            Some(Ok(Ok(client))) => {
                if owner_pipe {
                    managed.socket.observe()?;
                    owner::bind_socket(&mut managed)?;
                }
                managed.client = Some(client);
                managed.record.phase = "ready".into();
                save_record(&managed.root, &managed.record)?;
                Ok(managed)
            }
            _ => {
                managed.shutdown().await?;
                Err(ProcessError::Startup)
            }
        }
    }
    pub fn record(&self) -> &ProcessRecord {
        &self.record
    }
    /// Refresh the owned-child exit status before presenting a live status.
    pub fn poll_status(&mut self) -> Result<ProcessRecord, ProcessError> {
        if !self.stopped
            && self.record.phase == "ready"
            && let Some(status) = self.child.try_wait()?
        {
            self.client.take();
            self.record.phase = "draining".into();
            save_record(&self.root, &self.record)?;
            self.finish(status)?;
        }
        Ok(self.record.clone())
    }
    /// Borrowed access cannot outlive the owned process or race its shutdown.
    pub fn client(&mut self) -> Result<&LlamaClient, ProcessError> {
        self.poll_status()?;
        if self.stopped || self.record.phase != "ready" {
            return Err(ProcessError::RecoveryRequired);
        }
        self.client.as_ref().ok_or(ProcessError::Startup)
    }
    pub async fn shutdown(&mut self) -> Result<(), ProcessError> {
        self.stop(false).await
    }

    /// Only a cancelled Worker request gets a cooperative exit window. Never
    /// signal a PID from a journal or a desktop observation. Until the kernel
    /// confirms exit the lease and the ambiguous slot remain occupied.
    pub async fn shutdown_cancelled(&mut self) -> Result<(), ProcessError> {
        self.stop(true).await
    }

    async fn stop(&mut self, graceful: bool) -> Result<(), ProcessError> {
        if self.stopped {
            return Ok(());
        }
        self.record.phase = "draining".into();
        save_record(&self.root, &self.record)?;
        self.client.take();
        if self.evidence.is_some() {
            drop(self.child.stdin.take());
        }
        if let Some(status) = self.child.try_wait()? {
            return self.finish(status);
        }
        let started = tokio::time::Instant::now();
        let deadline = started + Duration::from_secs(10);
        // try_wait(None) left this direct child unreaped. The PID cannot be
        // reused while we own it. Leave four seconds to force and reap.
        if graceful
            && let Some(pid) = self
                .child
                .id()
                .and_then(|raw| rustix::process::Pid::from_raw(raw as i32))
            && rustix::process::kill_process(pid, rustix::process::Signal::TERM).is_ok()
            && let Ok(result) =
                tokio::time::timeout_at(started + Duration::from_secs(6), self.child.wait()).await
        {
            return self.finish(result?);
        }
        self.child.start_kill()?;
        let status = tokio::time::timeout_at(deadline, self.child.wait())
            .await
            .map_err(|_| ProcessError::CleanupUnknown)??;
        self.finish(status)
    }
    fn finish(&mut self, status: ExitStatus) -> Result<(), ProcessError> {
        if let Some(evidence) = &self.evidence {
            owner::finish(&self.root, evidence)?;
        } else {
            self.socket.remove_owned()?;
            fs::remove_file(self.root.join("api.key"))?;
        }
        self.record.phase = "stopped".into();
        self.record.exit_code = status.code();
        save_record(&self.root, &self.record)?;
        if self.evidence.is_some() {
            owner::remove_marker(&self.root)?;
        }
        self.stopped = true;
        self.lease.take();
        Ok(())
    }
}
struct PrivateEndpoint {
    path: PathBuf,
    parent_identity: (u64, u64),
    identity: Option<(u64, u64)>,
}
impl PrivateEndpoint {
    fn open(root: &Path, selected: Option<&Path>) -> Result<Self, ProcessError> {
        let directory = selected.unwrap_or(root);
        let metadata = fs::symlink_metadata(directory)?;
        if !directory.is_absolute() || !metadata.is_dir() || metadata.mode() & 0o077 != 0 {
            return Err(ProcessError::Invalid);
        }
        let directory = directory.canonicalize()?;
        let path = directory.join("engine.sock");
        if path.as_os_str().as_bytes().len() > 100 {
            return Err(ProcessError::Invalid);
        }
        if directory != root {
            // Different durable roots must never race to bind or unlink the
            // same short endpoint. This immutable binding also survives helper
            // death before the backend has created its socket. The backend keeps
            // the durable root's execution lease through inherited stdin.
            let state = fs::metadata(root)?;
            let mut digest = Sha256::new();
            digest.update(b"orange-private-endpoint-v1\0");
            digest.update(root.as_os_str().as_bytes());
            digest.update(state.dev().to_be_bytes());
            digest.update(state.ino().to_be_bytes());
            let binding = hex::encode(digest.finalize());
            let file = directory.join("state-binding");
            match OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(&file)
            {
                Ok(mut opened) => {
                    opened.write_all(binding.as_bytes())?;
                    opened.sync_all()?;
                }
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                    if private_read(&file, 64)? != binding.as_bytes() {
                        return Err(ProcessError::RecoveryRequired);
                    }
                }
                Err(error) => return Err(error.into()),
            }
        }
        Ok(Self {
            path,
            parent_identity: (metadata.dev(), metadata.ino()),
            identity: None,
        })
    }
    fn check_parent(&self) -> Result<(), ProcessError> {
        let parent = self.path.parent().ok_or(ProcessError::Invalid)?;
        let metadata = fs::symlink_metadata(parent)?;
        if !metadata.is_dir()
            || metadata.mode() & 0o077 != 0
            || (metadata.dev(), metadata.ino()) != self.parent_identity
        {
            return Err(ProcessError::CleanupUnknown);
        }
        Ok(())
    }
    fn observe(&mut self) -> Result<(), ProcessError> {
        self.check_parent()?;
        match fs::symlink_metadata(&self.path) {
            Ok(metadata) => {
                if !metadata.file_type().is_socket() {
                    return Err(ProcessError::CleanupUnknown);
                }
                let identity = (metadata.dev(), metadata.ino());
                if self.identity.is_some_and(|previous| previous != identity) {
                    return Err(ProcessError::CleanupUnknown);
                }
                self.identity = Some(identity);
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        Ok(())
    }
    fn remove_owned(&mut self) -> Result<(), ProcessError> {
        self.observe()?;
        if self.identity.is_some() {
            match fs::remove_file(&self.path) {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
        }
        Ok(())
    }
}
impl Drop for ManagedCpuModel {
    fn drop(&mut self) {
        if !self.stopped {
            self.record.phase = "unknown".into();
            let _ = save_record(&self.root, &self.record);
            // Never synthesize a stopped receipt from Drop or an RPC cancellation.
            let _ = self.child.start_kill();
        }
    }
}
fn private_file(path: &Path, truncate: bool) -> Result<File, ProcessError> {
    if let Ok(meta) = fs::symlink_metadata(path)
        && (!meta.is_file()
            || meta.file_type().is_symlink()
            || meta.nlink() != 1
            || meta.mode() & 0o077 != 0)
    {
        return Err(ProcessError::Invalid);
    }
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 || meta.mode() & 0o077 != 0 {
        return Err(ProcessError::Invalid);
    }
    if truncate {
        file.set_len(0)?;
    }
    Ok(file)
}
fn write_private(path: &Path, bytes: &[u8]) -> Result<(), ProcessError> {
    let mut file = private_file(path, true)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    Ok(())
}
fn private_read(path: &Path, limit: u64) -> Result<Vec<u8>, ProcessError> {
    let file = private_file(path, false)?;
    if file.metadata()?.len() > limit {
        return Err(ProcessError::Invalid);
    }
    let mut bytes = Vec::new();
    file.take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit {
        return Err(ProcessError::Invalid);
    }
    Ok(bytes)
}
fn save_record(root: &Path, record: &ProcessRecord) -> Result<(), ProcessError> {
    let bytes = serde_json::to_vec(record).map_err(|_| ProcessError::Invalid)?;
    let temporary = root.join("process.new");
    write_private(&temporary, &bytes)?;
    fs::rename(temporary, root.join("process.json"))?;
    File::open(root)?.sync_all()?;
    Ok(())
}
fn verify_file(
    path: &Path,
    expected: &str,
    bytes: Option<u64>,
    maximum: u64,
    gguf: bool,
) -> Result<(), ProcessError> {
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file()
        || metadata.file_type().is_symlink()
        || metadata.nlink() != 1
        || metadata.len() > maximum
        || bytes.is_some_and(|n| n != metadata.len())
    {
        return Err(ProcessError::Integrity);
    }
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let opened = file.metadata()?;
    if opened.dev() != metadata.dev() || opened.ino() != metadata.ino() {
        return Err(ProcessError::Integrity);
    }
    let mut sha = Sha256::new();
    let mut buffer = vec![0; 1024 * 1024];
    let mut read = 0u64;
    loop {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        if read == 0 && gguf && (count < 4 || &buffer[..4] != b"GGUF") {
            return Err(ProcessError::Integrity);
        }
        read += count as u64;
        if read > maximum {
            return Err(ProcessError::Integrity);
        }
        sha.update(&buffer[..count]);
    }
    let after = file.metadata()?;
    if read != metadata.len()
        || after.len() != metadata.len()
        || after.modified()? != metadata.modified()?
        || hex::encode(sha.finalize()) != expected
    {
        return Err(ProcessError::Integrity);
    }
    Ok(())
}
