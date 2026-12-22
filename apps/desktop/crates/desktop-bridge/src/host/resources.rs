//! Only measure paths owned by this host. Workspace files, secrets, and item
//! names are never exposed by the storage report.
use super::{BridgeError, failure, studio::snapshots};
use crate::api::resources::LocalResources;
use rusqlite::Connection;
use std::{fs, io, path::Path, time::Instant};
type Result<T> = std::result::Result<T, BridgeError>;
const RESERVE: u64 = 256 * 1024 * 1024;
fn error<T>(_: T) -> BridgeError {
    failure("RESOURCE_STORAGE")
}
#[cfg(unix)]
fn available(root: &Path) -> Result<Option<u64>> {
    let v = rustix::fs::statvfs(root).map_err(error)?;
    let unit = if v.f_frsize > 0 {
        v.f_frsize
    } else {
        v.f_bsize
    };
    if unit == 0 {
        return Err(error(()));
    }
    Ok(Some(v.f_bavail.saturating_mul(unit)))
}
#[cfg(not(unix))]
fn available(_root: &Path) -> Result<Option<u64>> {
    Ok(None)
}
fn require(free: Option<u64>, expected: u64) -> Result<()> {
    if free.is_some_and(|bytes| bytes.saturating_sub(RESERVE) < expected || bytes < RESERVE) {
        return Err(failure("RESOURCE_DISK_LOW"));
    }
    Ok(())
}
pub(crate) fn admit(root: &Path, expected: u64) -> Result<()> {
    require(available(root)?, expected)
}
pub(super) fn before_dispatch(c: &Connection) -> Result<()> {
    let path = c
        .path()
        .and_then(|s| Path::new(s).parent())
        .ok_or_else(|| error(()))?;
    admit(path, 2 * 1024 * 1024)
}
fn file_len(path: &Path) -> Result<u64> {
    match path.symlink_metadata() {
        Ok(m) if m.is_file() => {
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                if m.nlink() != 1 {
                    return Err(error(()));
                }
            }
            Ok(m.len())
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(0),
        _ => Err(error(())),
    }
}
fn db_bytes(root: &Path, name: &str) -> Result<u64> {
    ["", "-wal", "-shm", "-journal"]
        .iter()
        .try_fold(0u64, |sum, suffix| {
            sum.checked_add(file_len(&root.join(format!("{name}{suffix}")))?)
                .ok_or_else(|| error(()))
        })
}
fn models(root: &Path) -> Result<(u64, u64)> {
    let dir = root.join("models");
    match dir.symlink_metadata() {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok((0, 0)),
        Ok(m) if m.is_dir() => (),
        _ => return Err(error(())),
    }
    let (mut installed, mut staging) = (0u64, 0u64);
    for (i, file) in fs::read_dir(dir).map_err(error)?.enumerate() {
        if i >= 4096 {
            return Err(error(()));
        }
        let path = file.map_err(error)?.path();
        let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        if stem.len() != 64 || !stem.bytes().all(|v| v.is_ascii_hexdigit()) {
            continue;
        }
        let counter = match path.extension().and_then(|s| s.to_str()) {
            Some("gguf") => &mut installed,
            Some("part" | "import" | "resume") => &mut staging,
            _ => continue,
        };
        *counter = counter
            .checked_add(file_len(&path)?)
            .ok_or_else(|| error(()))?;
    }
    Ok((installed, staging))
}
fn elapsed(start: Instant) -> u32 {
    u32::try_from(start.elapsed().as_millis()).unwrap_or(u32::MAX)
}
fn report(root: &Path) -> Result<LocalResources> {
    let start = Instant::now();
    let (models_bytes, staging) = models(root)?;
    let mut c = snapshots::connect(root)?;
    let tx = c.transaction().map_err(error)?;
    let count: u32 = tx
        .query_row("SELECT count(*) FROM studio_backup_keys_v1", [], |r| {
            r.get(0)
        })
        .map_err(error)?;
    let (orphan_count, orphan_bytes, orphan_digest) = snapshots::orphans(&tx)?;
    let pages: u32 = tx
        .query_row("PRAGMA main.freelist_count", [], |r| r.get(0))
        .map_err(error)?;
    let size: u32 = tx
        .query_row("PRAGMA main.page_size", [], |r| r.get(0))
        .map_err(error)?;
    let journals = db_bytes(root, "host.sqlite")?
        .checked_add(db_bytes(root, "personal-jobs.sqlite")?)
        .ok_or_else(|| error(()))?;
    Ok(LocalResources {
        available_bytes: available(root)?.map(|n| n.to_string()),
        reserve_bytes: RESERVE.to_string(),
        models_bytes: models_bytes.to_string(),
        staging_bytes: staging.to_string(),
        journals_bytes: journals.to_string(),
        backups_bytes: db_bytes(root, snapshots::FILE)?.to_string(),
        backup_count: count,
        reusable_bytes: (u64::from(pages) * u64::from(size)).to_string(),
        orphan_bytes: orphan_bytes.to_string(),
        orphan_count,
        orphan_digest,
        elapsed_ms: elapsed(start),
    })
}
pub(crate) async fn inspect(handle: String) -> Result<LocalResources> {
    crate::actor::call(handle.clone(), move |registry, _| {
        report(&registry.current(&handle)?.root)
    })
    .await
}
fn integrity(c: &Connection) -> Result<()> {
    for sql in ["PRAGMA main.quick_check(1)", "PRAGMA vault.quick_check(1)"] {
        let status: String = c.query_row(sql, [], |r| r.get(0)).map_err(error)?;
        if status != "ok" {
            return Err(failure("RESOURCE_DAMAGED"));
        }
    }
    let mut fk = c.prepare("PRAGMA main.foreign_key_check").map_err(error)?;
    if fk.exists([]).map_err(error)? {
        return Err(failure("RESOURCE_DAMAGED"));
    }
    let missing: bool = c
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM studio_backup_keys_v1 k
       LEFT JOIN vault.sealed_v1 v ON k.id=v.id WHERE v.id IS NULL OR length(v.body)!=k.bytes)",
            [],
            |r| r.get(0),
        )
        .map_err(error)?;
    if missing {
        return Err(failure("RESOURCE_DAMAGED"));
    }
    Ok(())
}
pub(crate) async fn check(handle: String) -> Result<u32> {
    // Bounded read transaction on a separate connection, off the desktop actor.
    let session = handle.clone();
    let root = crate::actor::call(handle.clone(), move |r, _| {
        Ok(r.current(&session)?.root.clone())
    })
    .await?;
    let ms = tokio::task::spawn_blocking(move || {
        let start = Instant::now();
        let mut c = snapshots::connect(&root)?;
        c.progress_handler(2000, Some(move || start.elapsed().as_secs() >= 8))
            .map_err(error)?;
        let tx = c.transaction().map_err(error)?;
        integrity(&tx)?;
        Ok::<_, BridgeError>(elapsed(start))
    })
    .await
    .map_err(error)??;
    crate::actor::call(handle.clone(), move |r, _| {
        r.current(&handle)?;
        Ok(ms)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn storage_floor_reserves_room_for_cancellation_and_recovery() {
        assert!(require(Some(RESERVE - 1), 0).is_err());
        assert!(require(Some(RESERVE + 511), 512).is_err());
        assert!(require(Some(RESERVE + 512), 512).is_ok());
        assert!(require(Some(u64::MAX), u64::MAX).is_err());
    }
    #[cfg(unix)]
    #[test]
    fn inventory_excludes_user_files_and_never_follows_links() {
        let dir = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("resolve test directory"),
        )
        .expect("create private test directory");
        let root = dir.path();
        let models = root.join("models");
        fs::create_dir(&models).expect("create test directory");
        let id = "e".repeat(64);
        for (ext, len) in [("gguf", 400), ("part", 300), ("resume", 12), ("import", 22)] {
            fs::write(models.join(format!("{id}.{ext}")), vec![7; len]).expect("write test data");
        }
        fs::write(models.join("user.gguf"), [1; 54]).expect("write test data");
        let x = report(root).expect("read storage report");
        assert_eq!(x.models_bytes, "400");
        assert_eq!(x.staging_bytes, "334");
        assert!(
            x.available_bytes
                .expect("read available bytes")
                .parse::<u64>()
                .expect("expected value present")
                > 0
        );
        assert!(admit(root, u64::MAX).is_err());
        let alias = models.join(format!("{}.part", "a".repeat(64)));
        std::os::unix::fs::symlink(models.join("user.gguf"), alias).expect("create test symlink");
        assert!(report(root).is_err());
        assert_eq!(
            fs::read(models.join("user.gguf"))
                .expect("read test data")
                .len(),
            54
        );
    }
}
