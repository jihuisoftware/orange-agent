//! One lock per Linux account, shared across model roots. A lost file lock
//! alone is never a recovery receipt. Keep a minimal marker in the locked
//! inode until the same engine root has confirmed cleanup with its Broker.
use crate::broker::BrokerError;
use serde::{Deserialize, Serialize};
use std::{
    fs::File,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
type Result<T> = std::result::Result<T, BrokerError>;

// All model-specific state directories and the standalone ask command share
// one nonblocking lease per Linux account. Do not serialize across machines.
fn private_file(root: &Path, name: &str, create: bool) -> Result<File> {
    let uid = rustix::process::geteuid().as_raw();
    let meta = root.symlink_metadata()?;
    if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o077 != 0 {
        return Err(BrokerError::StoragePolicy);
    }
    let file = File::options()
        .read(true)
        .write(true)
        .create(create)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(root.join(name))?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.uid() != uid || meta.nlink() != 1 || meta.mode() & 0o077 != 0 {
        return Err(BrokerError::StoragePolicy);
    }
    Ok(file)
}
pub(crate) fn gpu_lease(root: &Path) -> Result<File> {
    let file = private_file(root, "orange-question.lock", true)?;
    file.try_lock().map_err(|e| match e {
        std::fs::TryLockError::WouldBlock => BrokerError::Occupied,
        _ => BrokerError::StoragePolicy,
    })?;
    Ok(file)
}

fn account_root() -> PathBuf {
    PathBuf::from(format!("/run/user/{}", rustix::process::geteuid().as_raw()))
}
pub(crate) fn account_lease() -> Result<File> {
    gpu_lease(&account_root())
}

const OWNER_INTENT: &str = "orange-owner-intent";
pub(crate) const PRIORITY: std::time::Duration = std::time::Duration::from_secs(30);
fn note_owner(root: &Path, at: std::time::SystemTime) -> Result<()> {
    private_file(root, OWNER_INTENT, true)?.set_modified(at)?;
    Ok(())
}
fn owner_waiting(root: &Path, now: std::time::SystemTime) -> Result<bool> {
    match private_file(root, OWNER_INTENT, false) {
        Ok(f) => Ok(now
            .duration_since(f.metadata()?.modified()?)
            .map_or(true, |elapsed| elapsed < PRIORITY)),
        Err(BrokerError::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(err),
    }
}
/// A user action (not passive observation) reserves the next admission window.
/// This signal never interrupts a running job and cannot override quarantine.
pub(crate) fn owner_lease() -> Result<File> {
    let root = account_root();
    note_owner(&root, std::time::SystemTime::now())?;
    available(gpu_lease(&root)?)
}
pub(crate) fn contribution_allowed() -> Result<()> {
    if owner_waiting(&account_root(), std::time::SystemTime::now())? {
        return Err(BrokerError::Occupied);
    }
    Ok(())
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Pending {
    pub(crate) scope: String,
    pub(crate) grant: String,
    pub(crate) free_mib: u32,
}
impl Pending {
    fn valid(&self) -> bool {
        self.free_mib > 0
            && orange_protocol::valid_digest(&self.scope)
            && self.grant.strip_prefix("grant-").is_some_and(|v| {
                uuid::Uuid::parse_str(v)
                    .is_ok_and(|id| id.get_version_num() == 4 && id.to_string() == v)
            })
    }
}

pub(crate) fn available(file: File) -> Result<File> {
    if file.metadata()?.len() != 0 {
        return Err(BrokerError::RecoveryRequired);
    }
    Ok(file)
}

pub(crate) fn read(file: &File) -> Result<Option<Pending>> {
    use std::os::unix::fs::FileExt;
    let meta = file.metadata()?;
    if meta.nlink() != 1 || meta.len() > 512 {
        return Err(BrokerError::RecoveryRequired);
    }
    if meta.len() == 0 {
        return Ok(None);
    }
    let mut bytes = vec![0u8; meta.len() as usize];
    file.read_exact_at(&mut bytes, 0)?;
    let marker: Pending =
        serde_json::from_slice(&bytes).map_err(|_| BrokerError::RecoveryRequired)?;
    if !marker.valid() {
        return Err(BrokerError::RecoveryRequired);
    }
    Ok(Some(marker))
}

pub(crate) fn begin(file: &File, scope: &str, grant: &str, free_mib: u32) -> Result<()> {
    use std::os::unix::fs::FileExt;
    let marker = Pending {
        scope: scope.to_owned(),
        grant: grant.to_owned(),
        free_mib,
    };
    if !marker.valid() {
        return Err(BrokerError::Invalid);
    }
    if read(file)?.is_some() {
        return Err(BrokerError::RecoveryRequired);
    }
    let bytes = serde_json::to_vec(&marker).map_err(|_| BrokerError::Invalid)?;
    file.write_all_at(&bytes, 0)?;
    file.sync_all()?;
    Ok(())
}

// Called only after successful release/reconciliation by the physical broker.
// Never clear the marker from a timeout, cancellation or Drop path.
pub(crate) fn confirmed(file: &File, scope: &str, grant: &str) -> Result<()> {
    let pending = read(file)?.ok_or(BrokerError::RecoveryRequired)?;
    if pending.scope != scope || pending.grant != grant {
        return Err(BrokerError::Stale);
    }
    file.set_len(0)?;
    file.sync_all()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{FileExt, PermissionsExt};
    #[test]
    fn owner_wait_has_a_bounded_window_and_never_grants_a_lease() {
        let tmp = tempfile::tempdir().expect("scratch");
        let root = tmp.path();
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).expect("mode");
        let now = std::time::SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_800_000_000);
        let remote = gpu_lease(root).expect("current grant");
        assert!(!owner_waiting(root, now).expect("no action"));
        note_owner(root, now).expect("local request");
        assert!(owner_waiting(root, now).expect("protected window"));
        assert!(gpu_lease(root).is_err());
        drop(remote);
        assert!(
            owner_waiting(root, now + PRIORITY - std::time::Duration::from_secs(1))
                .expect("owner first")
        );
        assert!(!owner_waiting(root, now + PRIORITY).expect("idle"));
        assert!(owner_waiting(root, now - PRIORITY).expect("clock reversal"));
        std::fs::remove_file(root.join(OWNER_INTENT)).expect("remove fixture marker");
        std::os::unix::fs::symlink(root.join("orange-question.lock"), root.join(OWNER_INTENT))
            .expect("substitution");
        assert!(note_owner(root, now).is_err());
        assert!(owner_waiting(root, now).is_err());
    }
    #[test]
    fn lost_lock_is_not_cleanup_and_another_model_cannot_clear_it() {
        let tmp = tempfile::tempdir().expect("scratch");
        let root = tmp.path();
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).expect("mode");
        let scope = "a".repeat(64);
        let grant = format!("grant-{}", uuid::Uuid::new_v4());
        let file = available(gpu_lease(root).expect("lock")).expect("fresh");
        begin(&file, &scope, &grant, 14550).expect("bind baseline");
        assert!(gpu_lease(root).is_err());
        drop(file);
        assert!(available(gpu_lease(root).expect("after process loss")).is_err());
        let lock = gpu_lease(root).expect("probe lock");
        let prior = read(&lock).expect("read").expect("recover");
        assert_eq!(prior.free_mib, 14550);
        assert!(confirmed(&lock, &"b".repeat(64), &grant).is_err());
        assert!(confirmed(&lock, &scope, "other").is_err());
        assert!(begin(&lock, &scope, &grant, 12288).is_err());
        confirmed(&lock, &scope, &grant).expect("matching proof");
        drop(lock);
        let lock = available(gpu_lease(root).expect("lock")).expect("recovered");
        lock.write_all_at(b"{", 0).expect("torn record");
        assert!(read(&lock).is_err());
        assert!(available(lock).is_err());
    }
}
