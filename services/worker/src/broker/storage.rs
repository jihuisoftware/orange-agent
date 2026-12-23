use super::BrokerError;
use rusqlite::{Connection, OpenFlags};
use std::{
    fs::{self, File},
    path::Path,
};
/// Closed after the owning SQLite connection. A descriptor briefly inherited by
/// another process must not retain the journal once its actual owner has stopped.
pub(crate) struct JournalLock(File);

impl Drop for JournalLock {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

pub(crate) fn open(path: &Path) -> Result<(Connection, JournalLock), BrokerError> {
    let parent = path
        .parent()
        .ok_or(BrokerError::StoragePolicy)?
        .canonicalize()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if fs::metadata(&parent)?.mode() & 0o077 != 0 {
            return Err(BrokerError::StoragePolicy);
        }
    }
    let path = parent.join(path.file_name().ok_or(BrokerError::StoragePolicy)?);
    let name = path.to_str().ok_or(BrokerError::StoragePolicy)?;
    let lock = private_file(&path.with_extension("broker-lock"))?;
    lock.try_lock().map_err(|error| match error {
        std::fs::TryLockError::WouldBlock => BrokerError::Busy,
        std::fs::TryLockError::Error(cause) => BrokerError::Io(cause),
    })?;
    let lock = JournalLock(lock);
    for suffix in ["-wal", "-shm", "-journal"] {
        let side = std::path::PathBuf::from(format!("{name}{suffix}"));
        if fs::symlink_metadata(&side).is_ok() {
            validate(&side)?;
        }
    }
    drop(private_file(&path)?);
    Ok((
        Connection::open_with_flags(path, OpenFlags::default() | OpenFlags::SQLITE_OPEN_NOFOLLOW)?,
        lock,
    ))
}
fn validate(path: &Path) -> Result<(), BrokerError> {
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file() || metadata.file_type().is_symlink() {
        return Err(BrokerError::StoragePolicy);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.nlink() != 1 || metadata.mode() & 0o077 != 0 {
            return Err(BrokerError::StoragePolicy);
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if metadata.file_attributes() & 0x400 != 0 {
            return Err(BrokerError::StoragePolicy);
        }
    }
    Ok(())
}
fn private_file(path: &Path) -> Result<File, BrokerError> {
    if fs::symlink_metadata(path).is_ok() {
        validate(path)?;
    }
    let mut options = File::options();
    options.create(true).truncate(false).read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.custom_flags(0x00200000);
    }
    let file = options.open(path)?;
    validate(path)?;
    if !file.metadata()?.is_file() {
        return Err(BrokerError::StoragePolicy);
    }
    Ok(file)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn owner_shutdown_releases_the_journal_with_a_retained_descriptor() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().expect("private journal fixture");
        fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).expect("private root");
        let path = root.path().join("journal.sqlite");
        let (connection, lock) = open(&path).expect("initial owner");
        let duplicate = lock.0.try_clone().expect("retained open file description");
        assert!(matches!(open(&path), Err(BrokerError::Busy)));
        drop(connection);
        drop(lock);
        let (next_database, next_lock) = open(&path).expect("new owner after explicit shutdown");
        drop(duplicate);
        assert!(matches!(open(&path), Err(BrokerError::Busy)));
        drop(next_database);
        drop(next_lock);
        assert!(open(&path).is_ok());
    }
}

/// Open only an existing owner's journal. The shared lock excludes an active broker without starting its recovery epoch.
#[cfg(unix)]
pub(super) fn open_closed_readonly(path: &Path) -> Result<(Connection, JournalLock), BrokerError> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    if !path.is_absolute() {
        return Err(BrokerError::StoragePolicy);
    }
    let parent = path
        .parent()
        .ok_or(BrokerError::StoragePolicy)?
        .canonicalize()?;
    let dir = parent.metadata()?;
    let uid = rustix::process::geteuid().as_raw();
    if !dir.is_dir() || dir.uid() != uid || dir.mode() & 0o077 != 0 {
        return Err(BrokerError::StoragePolicy);
    }
    let path = parent.join(path.file_name().ok_or(BrokerError::StoragePolicy)?);
    let check = |p: &Path| -> Result<(), BrokerError> {
        validate(p)?;
        if fs::symlink_metadata(p)?.uid() != uid {
            return Err(BrokerError::StoragePolicy);
        }
        Ok(())
    };
    let lockfile = path.with_extension("broker-lock");
    check(&lockfile)?;
    let file = File::options()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&lockfile)?;
    let open = file.metadata()?;
    let named = fs::symlink_metadata(&lockfile)?;
    if open.ino() != named.ino()
        || open.dev() != named.dev()
        || open.nlink() != 1
        || open.uid() != uid
        || open.mode() & 0o077 != 0
    {
        return Err(BrokerError::StoragePolicy);
    }
    file.try_lock_shared().map_err(|e| match e {
        std::fs::TryLockError::WouldBlock => BrokerError::Busy,
        std::fs::TryLockError::Error(e) => BrokerError::Io(e),
    })?;
    let lock = JournalLock(file);
    check(&path)?;
    let name = path.to_str().ok_or(BrokerError::StoragePolicy)?;
    for suffix in ["-wal", "-shm", "-journal"] {
        let side = std::path::PathBuf::from(format!("{name}{suffix}"));
        match fs::symlink_metadata(&side) {
            Ok(_) => check(&side)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
            Err(e) => return Err(e.into()),
        }
    }
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY
            | OpenFlags::SQLITE_OPEN_NOFOLLOW
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    db.execute_batch("PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;")?;
    Ok((db, lock))
}
