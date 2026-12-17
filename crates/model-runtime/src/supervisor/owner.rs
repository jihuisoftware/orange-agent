//! Recovery of a single pinned local CPU engine under the personal node lock.
//! The lease is inherited by the backend. Neither a saved PID nor a broken
//! connection is sufficient to authorize re-use. No process is signalled here.
use super::*;

const BACKEND: &str = "d65c8c8f6ceafff9ba11130ba53e6572e1e0f8f2cc03b3aac6851776f4665a23";
const MARKER: &str = "owner.json";
type Result<T> = std::result::Result<T, ProcessError>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CpuRecovery {
    Clean,
    LeaseHeld,
    ProcessPresent,
    SocketActive,
    ReadyToRecover,
    Recovered,
}

pub(super) fn supported(p: &CpuProfile) -> bool {
    cfg!(all(target_os = "macos", target_arch = "aarch64"))
        && p.socket_directory.is_none()
        && p.executable_sha256 == BACKEND
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
struct Identity(u64, u64);
impl Identity {
    fn of(m: &fs::Metadata) -> Self {
        Self(m.dev(), m.ino())
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Evidence {
    version: u8,
    instance: String,
    pid: u32,
    directory: Identity,
    lease: Identity,
    socket: Identity,
    key: Identity,
    key_digest: String,
    backend: String,
    model: String,
}

fn require(ok: bool) -> Result<()> {
    if ok {
        Ok(())
    } else {
        Err(ProcessError::RecoveryRequired)
    }
}

fn meta(path: &Path) -> Result<Option<fs::Metadata>> {
    match path.symlink_metadata() {
        Ok(m) => Ok(Some(m)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

fn private(m: &fs::Metadata) -> Result<()> {
    require(
        m.is_file()
            && m.nlink() == 1
            && m.uid() == rustix::process::geteuid().as_raw()
            && m.mode() & 0o077 == 0,
    )
}

fn open(path: &Path) -> Result<File> {
    let f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    private(&f.metadata()?)?;
    Ok(f)
}

fn bytes(path: &Path, limit: u64) -> Result<Vec<u8>> {
    let mut data = Vec::new();
    open(path)?.take(limit + 1).read_to_end(&mut data)?;
    require(data.len() as u64 <= limit)?;
    Ok(data)
}

pub(super) fn lease(root: &Path, read_only: bool) -> Result<File> {
    let path = root.join("engine.lease");
    let original = private_file(&path, false)?;
    if !read_only {
        return Ok(original);
    }
    let read = open(&path)?;
    require(Identity::of(&read.metadata()?) == Identity::of(&original.metadata()?))?;
    Ok(read)
}

pub(super) fn record(model: &ManagedCpuModel, key: &str) -> Result<()> {
    let root = &model.root;
    let (dev, ino) = model
        .socket
        .identity
        .ok_or(ProcessError::RecoveryRequired)?;
    let evidence = Evidence {
        version: 1,
        instance: model.record.instance_id.clone(),
        pid: model.record.pid.ok_or(ProcessError::Startup)?,
        directory: Identity::of(&root.symlink_metadata()?),
        lease: Identity::of(&model.lease.as_ref().ok_or(ProcessError::Busy)?.metadata()?),
        socket: Identity(dev, ino),
        key: Identity::of(&open(&root.join("api.key"))?.metadata()?),
        key_digest: hex::encode(Sha256::digest(key.as_bytes())),
        backend: model.record.executable_sha256.clone(),
        model: model.record.model_sha256.clone(),
    };
    let tmp = root.join("owner.new");
    write_private(
        &tmp,
        &serde_json::to_vec(&evidence).map_err(|_| ProcessError::Invalid)?,
    )?;
    fs::rename(tmp, root.join(MARKER))?;
    File::open(root)?.sync_all()?;
    Ok(())
}

pub(super) fn remove_marker(root: &Path) -> Result<()> {
    let path = root.join(MARKER);
    if let Some(m) = meta(&path)? {
        private(&m)?;
        fs::remove_file(path)?;
        File::open(root)?.sync_all()?;
    }
    Ok(())
}

fn gone(pid: u32) -> Result<bool> {
    let id = i32::try_from(pid)
        .ok()
        .filter(|n| *n > 1)
        .and_then(rustix::process::Pid::from_raw)
        .ok_or(ProcessError::RecoveryRequired)?;
    match rustix::process::test_kill_process(id) {
        Err(rustix::io::Errno::SRCH) => Ok(true),
        Ok(()) => Ok(false),
        Err(_) => Err(ProcessError::RecoveryRequired),
    }
}

fn check_socket(path: &Path, expected: Identity) -> Result<bool> {
    let Some(m) = meta(path)? else {
        return Ok(false);
    };
    require(
        m.file_type().is_socket()
            && m.nlink() == 1
            && m.uid() == rustix::process::geteuid().as_raw()
            && Identity::of(&m) == expected,
    )?;
    Ok(true)
}

fn check_key(path: &Path, e: &Evidence) -> Result<bool> {
    let Some(m) = meta(path)? else {
        return Ok(false);
    };
    private(&m)?;
    require(
        Identity::of(&m) == e.key
            && m.len() == 64
            && hex::encode(Sha256::digest(bytes(path, 64)?)) == e.key_digest,
    )?;
    Ok(true)
}

/// Caller must hold the node lock. This inspection never creates or removes files.
pub async fn inspect_personal_cpu(root: &Path, profile: &CpuProfile) -> Result<CpuRecovery> {
    inspect(root, profile, false).await
}

/// Caller must hold the node lock until the resource broker has independently
/// reconciled its previous grant. This never resumes an invocation.
pub async fn recover_personal_cpu(root: &Path, profile: &CpuProfile) -> Result<CpuRecovery> {
    inspect(root, profile, true).await
}

async fn inspect(root: &Path, profile: &CpuProfile, apply: bool) -> Result<CpuRecovery> {
    use CpuRecovery::*;
    let directory = root.symlink_metadata()?;
    require(
        directory.is_dir()
            && root.canonicalize()? == root
            && directory.mode() & 0o077 == 0
            && directory.uid() == rustix::process::geteuid().as_raw(),
    )?;
    let process = root.join("process.json");
    let key = root.join("api.key");
    let socket = root.join("engine.sock");
    let stamp = root.join(MARKER);
    let lock = root.join("engine.lease");
    if meta(&lock)?.is_none() {
        require(
            meta(&process)?.is_none()
                && meta(&key)?.is_none()
                && meta(&socket)?.is_none()
                && meta(&stamp)?.is_none(),
        )?;
        return Ok(Clean);
    }
    let held = open(&lock)?;
    match held.try_lock() {
        Ok(()) => (),
        Err(std::fs::TryLockError::WouldBlock) => return Ok(LeaseHeld),
        Err(_) => return Err(ProcessError::RecoveryRequired),
    }
    if meta(&process)?.is_none() {
        require(meta(&key)?.is_none() && meta(&socket)?.is_none() && meta(&stamp)?.is_none())?;
        return Ok(Clean);
    }
    let mut saved: ProcessRecord = serde_json::from_slice(&bytes(&process, 16384)?)
        .map_err(|_| ProcessError::RecoveryRequired)?;
    require(
        saved.cpu_only
            && valid_id(&saved.instance_id)
            && saved.model_sha256 == profile.model_sha256
            && saved.model_version == profile.model_version
            && saved.executable_sha256 == profile.executable_sha256,
    )?;
    if saved.phase == "stopped" && meta(&stamp)?.is_none() {
        require(meta(&socket)?.is_none() && meta(&key)?.is_none())?;
        return Ok(Clean);
    }
    require(
        supported(profile)
            && matches!(
                saved.phase.as_str(),
                "ready" | "starting" | "draining" | "unknown" | "stopped"
            ),
    )?;
    let e: Evidence = serde_json::from_slice(&bytes(&stamp, 4096)?)
        .map_err(|_| ProcessError::RecoveryRequired)?;
    require(
        e.version == 1
            && e.instance == saved.instance_id
            && Some(e.pid) == saved.pid
            && e.backend == saved.executable_sha256
            && e.model == saved.model_sha256
            && e.directory == Identity::of(&directory)
            && e.lease == Identity::of(&held.metadata()?)
            && valid_digest(&e.key_digest),
    )?;
    if !gone(e.pid)? {
        return Ok(ProcessPresent);
    }
    check_key(&key, &e)?;
    if check_socket(&socket, e.socket)? {
        match tokio::time::timeout(
            Duration::from_secs(1),
            tokio::net::UnixStream::connect(&socket),
        )
        .await
        {
            Ok(Err(err)) if err.kind() == std::io::ErrorKind::ConnectionRefused => (),
            _ => return Ok(SocketActive),
        }
    }
    if !apply {
        return Ok(ReadyToRecover);
    }
    require(
        Identity::of(&root.symlink_metadata()?) == e.directory
            && Identity::of(&open(&lock)?.metadata()?) == e.lease
            && gone(e.pid)?,
    )?;
    if check_socket(&socket, e.socket)? {
        fs::remove_file(&socket)?;
    }
    if check_key(&key, &e)? {
        fs::remove_file(&key)?;
    }
    // Record only that the engine is absent. Its exit status and any answer
    // remain unknown. A crash during cleanup can resume from this same proof.
    saved.phase = "stopped".into();
    saved.exit_code = None;
    save_record(root, &saved)?;
    remove_marker(root)?;
    Ok(Recovered)
}

#[cfg(all(test, target_os = "macos", target_arch = "aarch64"))]
mod tests {
    use super::*;
    use std::os::unix::{fs::PermissionsExt, net::UnixListener};

    struct Fixture {
        _dir: tempfile::TempDir,
        path: PathBuf,
        profile: CpuProfile,
        evidence: Evidence,
        listener: Option<UnixListener>,
    }

    impl Fixture {
        fn new() -> Self {
            let dir = tempfile::tempdir_in("/private/tmp").unwrap();
            let path = dir.path().to_path_buf();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
            let profile = CpuProfile {
                socket_directory: None,
                executable: path.join("not-executed"),
                executable_sha256: BACKEND.into(),
                model: path.join("not-loaded"),
                model_sha256: "1".repeat(64),
                model_bytes: 4,
                model_version: "unit-test".into(),
                context_tokens: 4096,
                startup_timeout: Duration::from_secs(3),
            };
            let mut child = std::process::Command::new("/usr/bin/true").spawn().unwrap();
            let pid = child.id();
            assert!(child.wait().unwrap().success());
            let lease = lease(&path, true).unwrap();
            let listener = UnixListener::bind(path.join("engine.sock")).unwrap();
            let key = b"a".repeat(64);
            write_private(&path.join("api.key"), &key).unwrap();
            let evidence = Evidence {
                version: 1,
                instance: "current-instance".into(),
                pid,
                directory: Identity::of(&path.metadata().unwrap()),
                lease: Identity::of(&lease.metadata().unwrap()),
                socket: Identity::of(&path.join("engine.sock").symlink_metadata().unwrap()),
                key: Identity::of(&path.join("api.key").metadata().unwrap()),
                key_digest: hex::encode(Sha256::digest(&key)),
                backend: BACKEND.into(),
                model: profile.model_sha256.clone(),
            };
            let f = Self {
                _dir: dir,
                path,
                profile,
                evidence,
                listener: Some(listener),
            };
            f.write();
            f
        }
        fn write(&self) {
            let e = &self.evidence;
            save_record(
                &self.path,
                &ProcessRecord {
                    instance_id: e.instance.clone(),
                    pid: Some(e.pid),
                    model_version: self.profile.model_version.clone(),
                    model_sha256: e.model.clone(),
                    executable_sha256: e.backend.clone(),
                    phase: "ready".into(),
                    cpu_only: true,
                    exit_code: None,
                },
            )
            .unwrap();
            write_private(&self.path.join(MARKER), &serde_json::to_vec(e).unwrap()).unwrap();
        }
        fn intact(&self) {
            for name in ["process.json", MARKER, "engine.sock", "api.key"] {
                assert!(self.path.join(name).exists(), "{name}");
            }
        }
    }

    #[tokio::test]
    async fn live_socket_or_pid_never_authorizes_cleanup() {
        let mut f = Fixture::new();
        assert_eq!(
            recover_personal_cpu(&f.path, &f.profile).await.unwrap(),
            CpuRecovery::SocketActive
        );
        f.intact();
        f.listener.take();
        f.evidence.pid = std::process::id();
        f.write();
        assert_eq!(
            recover_personal_cpu(&f.path, &f.profile).await.unwrap(),
            CpuRecovery::ProcessPresent
        );
        f.intact();
    }

    #[tokio::test]
    async fn changed_file_identity_and_mismatched_receipt_are_retained() {
        for name in ["engine.sock", "api.key", "engine.lease", MARKER] {
            let mut f = Fixture::new();
            f.listener.take();
            let target = f.path.join(name);
            fs::rename(&target, f.path.join("other")).unwrap();
            match name {
                "engine.sock" => drop(UnixListener::bind(&target).unwrap()),
                MARKER => {
                    f.evidence.instance = "old".into();
                    write_private(&target, &serde_json::to_vec(&f.evidence).unwrap()).unwrap();
                }
                _ => {
                    fs::copy(f.path.join("other"), &target).unwrap();
                }
            }
            assert!(recover_personal_cpu(&f.path, &f.profile).await.is_err());
            f.intact();
        }
    }

    #[tokio::test]
    async fn dry_run_never_modifies_files_and_recovery_is_repeatable() {
        let mut f = Fixture::new();
        f.listener.take();
        let lock = lease(&f.path, true).unwrap();
        lock.try_lock().unwrap();
        assert_eq!(
            recover_personal_cpu(&f.path, &f.profile).await.unwrap(),
            CpuRecovery::LeaseHeld
        );
        drop(lock);
        assert_eq!(
            inspect_personal_cpu(&f.path, &f.profile).await.unwrap(),
            CpuRecovery::ReadyToRecover
        );
        f.intact();
        fs::remove_file(f.path.join("engine.sock")).unwrap();
        assert_eq!(
            recover_personal_cpu(&f.path, &f.profile).await.unwrap(),
            CpuRecovery::Recovered
        );
        assert_eq!(
            recover_personal_cpu(&f.path, &f.profile).await.unwrap(),
            CpuRecovery::Clean
        );
        assert!(!f.path.join("api.key").exists() && !f.path.join(MARKER).exists());
        let r: ProcessRecord =
            serde_json::from_slice(&bytes(&f.path.join("process.json"), 16384).unwrap()).unwrap();
        assert_eq!(r.phase, "stopped");
        assert!(r.exit_code.is_none());
    }
    #[tokio::test]
    async fn missing_proof_gpu_record_or_foreign_profile_blocks_reuse() {
        let mut f = Fixture::new();
        f.listener.take();
        let file = f.path.join("process.json");
        let mut r: ProcessRecord = serde_json::from_slice(&bytes(&file, 16384).unwrap()).unwrap();
        r.cpu_only = false;
        save_record(&f.path, &r).unwrap();
        assert!(recover_personal_cpu(&f.path, &f.profile).await.is_err());
        f.write();
        f.profile.executable_sha256 = "2".repeat(64);
        assert!(recover_personal_cpu(&f.path, &f.profile).await.is_err());
        f.intact();
        f.profile.executable_sha256 = BACKEND.into();
        fs::remove_file(f.path.join(MARKER)).unwrap();
        assert!(recover_personal_cpu(&f.path, &f.profile).await.is_err());
        assert!(f.path.join("engine.sock").exists() && f.path.join("api.key").exists());
    }
}
