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
pub(crate) fn gpu_lease(root: &Path) -> Result<File> {
    let uid = rustix::process::geteuid().as_raw();
    let meta = root.symlink_metadata()?;
    if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o077 != 0 {
        return Err(BrokerError::StoragePolicy);
    }
    let file = File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(root.join("orange-question.lock"))?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.uid() != uid || meta.nlink() != 1 || meta.mode() & 0o077 != 0 {
        return Err(BrokerError::StoragePolicy);
    }
    file.try_lock().map_err(|e| match e {
        std::fs::TryLockError::WouldBlock => BrokerError::Occupied,
        _ => BrokerError::StoragePolicy,
    })?;
    Ok(file)
}

pub(crate) fn account_lease() -> Result<File> {
    gpu_lease(&PathBuf::from(format!(
        "/run/user/{}",
        rustix::process::geteuid().as_raw()
    )))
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
