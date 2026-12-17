//! A single-use removal grant binds one catalog item and the exact file
//! identities observed under the model runtime's cooperative locks. No UI paths.
use super::{BridgeError, HostRegistry, failure};
use crate::{
    actor,
    api::resources::{WeightCacheItem, WeightRemoval},
    service::Client,
};
use std::{
    path::Path,
    time::{Duration, Instant},
};
use uuid::Uuid;
type Result<T> = std::result::Result<T, BridgeError>;
fn stale() -> BridgeError {
    failure("WEIGHT_REVIEW_CHANGED")
}
fn busy() -> BridgeError {
    failure("MODEL_CACHE_BUSY")
}
fn unsafe_path() -> BridgeError {
    failure("MODEL_PRIVATE_PATH_REQUIRED")
}
fn unconfirmed() -> BridgeError {
    failure("WEIGHT_REMOVAL_UNCONFIRMED")
}

struct Descriptor {
    kind: String,
    filename: String,
    sha: String,
}
fn catalog(service: &Client) -> Result<Vec<Descriptor>> {
    let base = &service.settings().bundle;
    let coder = base.for_file("qwen2.5-coder-0.5b-instruct-q4_k_m.gguf")?;
    let mut items = vec![];
    for (kind, source) in [("general", base), ("coder", &coder)] {
        items.push(Descriptor {
            kind: kind.into(),
            filename: source.model_name.clone(),
            sha: source.model_sha.clone(),
        });
    }
    for (kind, filename, sha) in super::vision::cache_descriptors()? {
        items.push(Descriptor {
            kind,
            filename,
            sha,
        });
    }
    Ok(items)
}
fn selected(service: &Client, kind: &str) -> Result<Descriptor> {
    catalog(service)?
        .into_iter()
        .find(|v| v.kind == kind)
        .ok_or_else(stale)
}
fn idle(r: &mut HostRegistry, handle: &str) -> Result<Client> {
    let service = r
        .current(handle)?
        .service
        .clone()
        .ok_or_else(|| failure("MODEL_SERVICE_NOT_CONFIGURED"))?;
    if !matches!(service.view()?.phase.as_str(), "idle" | "stopped") {
        return Err(busy());
    }
    let signals = r.signals.lock().map_err(|_| busy())?;
    if !signals.imports.is_empty()
        || signals
            .vision
            .as_ref()
            .is_some_and(|(_, t)| t.receiver_count() > 0)
    {
        return Err(busy());
    }
    Ok(service)
}
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
struct Snapshot {
    root: (u64, u64),
    entries: Vec<FileIdentity>,
}
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
struct FileIdentity {
    suffix: &'static str,
    dev: u64,
    ino: u64,
    bytes: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}
impl Snapshot {
    fn bytes(&self) -> Result<Option<u64>> {
        if self.entries.is_empty() {
            return Ok(None);
        }
        self.entries
            .iter()
            .try_fold(0_u64, |sum, file| {
                sum.checked_add(file.bytes).ok_or_else(unsafe_path)
            })
            .map(Some)
    }
}

#[cfg(unix)]
mod disk {
    use super::*;
    use rustix::{
        fs::{AtFlags, Mode, OFlags, open, openat, unlinkat},
        io::Errno,
    };
    use std::{fs::File, os::unix::fs::MetadataExt};
    const FLAGS: OFlags = OFlags::CLOEXEC
        .union(OFlags::NOFOLLOW)
        .union(OFlags::NONBLOCK);
    fn directory(path: &Path) -> Result<File> {
        let dir = File::from(
            open(
                path,
                FLAGS | OFlags::RDONLY | OFlags::DIRECTORY,
                Mode::empty(),
            )
            .map_err(|_| unsafe_path())?,
        );
        let m = dir.metadata().map_err(|_| unsafe_path())?;
        if !m.is_dir()
            || m.mode() & 0o077 != 0
            || path.canonicalize().map_err(|_| unsafe_path())? != path
        {
            return Err(unsafe_path());
        }
        Ok(dir)
    }
    fn member(root: &File, name: &str, create: bool) -> Result<Option<File>> {
        let access = if create {
            OFlags::RDWR | OFlags::CREATE
        } else {
            OFlags::RDONLY
        };
        let file = match openat(root, name, FLAGS | access, Mode::RUSR | Mode::WUSR) {
            Ok(f) => File::from(f),
            Err(Errno::NOENT) if !create => return Ok(None),
            Err(_) => return Err(unsafe_path()),
        };
        let m = file.metadata().map_err(|_| unsafe_path())?;
        if !m.is_file()
            || m.nlink() != 1
            || m.uid() != root.metadata().map_err(|_| unsafe_path())?.uid()
        {
            return Err(unsafe_path());
        }
        Ok(Some(file))
    }
    fn lock(dir: &File, name: &str) -> Result<File> {
        let f = member(dir, name, true)?.ok_or_else(unsafe_path)?;
        f.try_lock().map_err(|_| busy())?;
        Ok(f)
    }
    fn capture(
        dir: &File,
        sha: &str,
        temporary: bool,
        locked: bool,
    ) -> Result<(Snapshot, Vec<File>)> {
        if !orange_protocol::valid_digest(sha) {
            return Err(unsafe_path());
        }
        let meta = dir.metadata().map_err(|_| unsafe_path())?;
        let mut snapshot = Snapshot {
            root: (meta.dev(), meta.ino()),
            entries: vec![],
        };
        let mut files = vec![];
        let suffixes: &[&'static str] = if temporary {
            &["resume", "part", "import"]
        } else {
            &["gguf"]
        };
        for &suffix in suffixes {
            let Some(file) = member(dir, &format!("{sha}.{suffix}"), false)? else {
                continue;
            };
            if locked {
                file.try_lock().map_err(|_| busy())?;
            }
            let m = file.metadata().map_err(|_| unsafe_path())?;
            snapshot.entries.push(FileIdentity {
                suffix,
                dev: m.dev(),
                ino: m.ino(),
                bytes: m.len(),
                modified: (m.mtime(), m.mtime_nsec()),
                changed: (m.ctime(), m.ctime_nsec()),
            });
            files.push(file);
        }
        Ok((snapshot, files))
    }
    pub(super) fn inspect(root: &Path, sha: &str, temporary: bool) -> Result<Snapshot> {
        Ok(capture(&directory(root)?, sha, temporary, false)?.0)
    }
    pub(super) fn guarded(
        root: &Path,
        sha: &str,
        temporary: bool,
        approved: Option<&Snapshot>,
    ) -> Result<Snapshot> {
        if !orange_protocol::valid_digest(sha) {
            return Err(unsafe_path());
        }
        let dir = directory(root)?;
        // Same subscription -> writer -> artifact order as the pinned model cache.
        let _subscriber = lock(&dir, &format!("{sha}.subscriptions"))?;
        let _writer = lock(&dir, ".model-cache-lock")?;
        let (snapshot, _readers) = capture(&dir, sha, temporary, true)?;
        if snapshot.entries.is_empty() {
            return Err(stale());
        }
        if let Some(expected) = approved {
            if expected != &snapshot || inspect(root, sha, temporary)? != snapshot {
                return Err(stale());
            }
            // Unlink only selected entries relative to the locked directory. A
            // partial filesystem error must not report a total or replay the grant.
            for entry in &snapshot.entries {
                let name = format!("{sha}.{}", entry.suffix);
                let current = member(&dir, &name, false)?.ok_or_else(unconfirmed)?;
                let m = current.metadata().map_err(|_| unconfirmed())?;
                if (m.dev(), m.ino(), m.len(), m.ctime(), m.ctime_nsec())
                    != (
                        entry.dev,
                        entry.ino,
                        entry.bytes,
                        entry.changed.0,
                        entry.changed.1,
                    )
                {
                    return Err(unconfirmed());
                }
                unlinkat(&dir, name.as_str(), AtFlags::empty()).map_err(|_| unconfirmed())?;
            }
            dir.sync_all().map_err(|_| unconfirmed())?;
            let after = inspect(root, sha, temporary).map_err(|_| unconfirmed())?;
            if after.root != snapshot.root || !after.entries.is_empty() {
                return Err(unconfirmed());
            }
        }
        Ok(snapshot)
    }
}
#[cfg(not(unix))]
mod disk {
    use super::*;
    pub(super) fn inspect(_: &Path, _: &str, _: bool) -> Result<Snapshot> {
        Err(failure("MODEL_PLATFORM_UNAVAILABLE"))
    }
    pub(super) fn guarded(_: &Path, _: &str, _: bool, _: Option<&Snapshot>) -> Result<Snapshot> {
        Err(failure("MODEL_PLATFORM_UNAVAILABLE"))
    }
}

pub(super) struct Pending {
    ticket: String,
    digest: String,
    kind: String,
    sha: String,
    temporary: bool,
    snapshot: Snapshot,
    at: Instant,
}
pub(crate) async fn items(handle: String) -> Result<Vec<WeightCacheItem>> {
    let service = actor::model_service(&handle)?;
    let dir = &service.settings().cache;
    catalog(&service)?
        .into_iter()
        .map(|d| {
            let size = |temporary| {
                Ok::<_, BridgeError>(
                    disk::inspect(dir, &d.sha, temporary)?
                        .bytes()?
                        .map(|n| n.to_string()),
                )
            };
            Ok(WeightCacheItem {
                installed_bytes: size(false)?,
                partial_bytes: size(true)?,
                kind: d.kind,
                filename: d.filename,
                sha256: d.sha,
            })
        })
        .collect()
}
pub(crate) async fn review(handle: String, kind: String, temporary: bool) -> Result<WeightRemoval> {
    actor::call(handle.clone(), move |r, _| {
        r.current(&handle)?.weight_removal = None;
        let client = idle(r, &handle)?;
        let d = selected(&client, &kind)?;
        let settings = client.settings();
        #[cfg(unix)]
        let _engine = crate::service::vision::reserve(&settings.ipc)?;
        let snapshot = disk::guarded(&settings.cache, &d.sha, temporary, None)?;
        let ticket = Uuid::new_v4().to_string();
        let digest = orange_protocol::request_digest(
            "desktop-weight-removal-v1",
            &(&ticket, &kind, &d.sha, temporary, &snapshot),
        )
        .map_err(|_| stale())?;
        let review = WeightRemoval {
            ticket: ticket.clone(),
            digest: digest.clone(),
            filename: d.filename,
            sha256: d.sha.clone(),
            temporary,
            bytes: snapshot.bytes()?.ok_or_else(stale)?.to_string(),
            files: snapshot.entries.len() as u32,
        };
        r.current(&handle)?.weight_removal = Some(Pending {
            ticket,
            digest,
            kind,
            sha: d.sha,
            temporary,
            snapshot,
            at: Instant::now(),
        });
        Ok(review)
    })
    .await
}
pub(crate) async fn cancel(handle: String, ticket: String) -> Result<()> {
    actor::call(handle.clone(), move |r, _| {
        let h = r.current(&handle)?;
        if h.weight_removal
            .as_ref()
            .is_some_and(|v| v.ticket == ticket)
        {
            h.weight_removal = None;
        }
        Ok(())
    })
    .await
}
pub(crate) async fn confirm(handle: String, ticket: String, digest: String) -> Result<String> {
    actor::call(handle.clone(), move |r, _| {
        let h = r.current(&handle)?;
        if h.weight_removal.as_ref().is_none_or(|v| v.ticket != ticket) {
            return Err(stale());
        }
        let p = h.weight_removal.take().ok_or_else(stale)?;
        if p.digest != digest || p.at.elapsed() >= Duration::from_secs(90) {
            return Err(stale());
        }
        let client = idle(r, &handle)?;
        let d = selected(&client, &p.kind)?;
        if p.sha != d.sha {
            return Err(stale());
        }
        let settings = client.settings();
        #[cfg(unix)]
        let _engine = crate::service::vision::reserve(&settings.ipc)?;
        let bytes = p.snapshot.bytes()?.ok_or_else(stale)?;
        let removing_current = !p.temporary && client.selected()?.bundle.model_sha == d.sha;
        let outcome = disk::guarded(&settings.cache, &d.sha, p.temporary, Some(&p.snapshot));
        if !p.temporary
            && (outcome.is_ok()
                || outcome
                    .as_ref()
                    .is_err_and(|e| e.code == "WEIGHT_REMOVAL_UNCONFIRMED"))
        {
            if removing_current {
                client.installed(false)?;
            }
            if matches!(p.kind.as_str(), "model" | "projector") {
                r.current(&handle)?.vision = None;
            }
        }
        outcome?;
        Ok(bytes.to_string())
    })
    .await
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use orange_model_runtime::cache::{ArtifactSpec, ModelCache};
    use sha2::{Digest, Sha256};
    use std::{fs, os::unix::fs::symlink, path::PathBuf};
    const DATA: &[u8] = b"GGUF local-only miniature artifact";
    fn sample() -> (tempfile::TempDir, PathBuf, String) {
        let tmp = tempfile::tempdir().expect("create temp directory");
        let path = tmp
            .path()
            .canonicalize()
            .expect("resolve test directory")
            .join("models");
        ModelCache::new(&path, 65536).expect("open model cache");
        let sha = hex::encode(Sha256::digest(DATA));
        fs::write(path.join(format!("{sha}.gguf")), DATA).expect("write test data");
        (tmp, path, sha)
    }
    #[tokio::test]
    async fn real_cache_leases_block_approved_removal_then_allow_one_unlink() {
        let (_dir, path, sha) = sample();
        let spec = ArtifactSpec::local_only(&sha, DATA.len() as u64, b"GGUF")
            .expect("describe local artifact");
        let storage = ModelCache::new(&path, 65536).expect("open model cache");
        let preview =
            disk::guarded(&path, &sha, false, None).expect("check model files against the preview");
        let reader = storage.ensure(&spec).await.expect("open approved model");
        assert_eq!(
            disk::guarded(&path, &sha, false, Some(&preview))
                .expect_err("reject unapproved cache change")
                .code,
            "MODEL_CACHE_BUSY"
        );
        assert_eq!(fs::read(reader.path()).expect("read test data"), DATA);
        drop(reader);
        let result = disk::guarded(&path, &sha, false, Some(&preview))
            .expect("check model files against the preview");
        assert_eq!(
            result.bytes().expect("measure file size"),
            Some(DATA.len() as u64)
        );
        assert!(disk::guarded(&path, &sha, false, Some(&preview)).is_err());
        assert!(storage.ensure(&spec).await.is_err());
    }
    #[test]
    fn temporary_files_are_independent_and_a_writer_or_subscriber_blocks_all_effects() {
        let (_dir, path, sha) = sample();
        let target = |suffix: &str| path.join(format!("{sha}.{suffix}"));
        fs::write(path.join("preserve.me"), b"other").expect("write test data");
        fs::write(target("part"), b"data").expect("write test data");
        fs::write(target("resume"), b"c").expect("write test data");
        fs::write(target("import"), b"xx").expect("write test data");
        let preview =
            disk::guarded(&path, &sha, true, None).expect("check model files against the preview");
        assert_eq!(preview.bytes().expect("measure file size"), Some(7));
        for lock in [
            target("subscriptions"),
            path.join(".model-cache-lock"),
            target("import"),
        ] {
            let guard = fs::File::open(lock).expect("open fixture");
            guard.try_lock_shared().expect("hold the active model lock");
            assert_eq!(
                disk::guarded(&path, &sha, true, Some(&preview))
                    .expect_err("reject unapproved cache change")
                    .code,
                "MODEL_CACHE_BUSY"
            );
            assert_eq!(
                disk::inspect(&path, &sha, true).expect("inspect cache"),
                preview
            );
        }
        disk::guarded(&path, &sha, true, Some(&preview))
            .expect("check model files against the preview");
        assert_eq!(
            disk::inspect(&path, &sha, true)
                .expect("inspect cache")
                .bytes()
                .expect("measure file size"),
            None
        );
        assert_eq!(fs::read(target("gguf")).expect("read test data"), DATA);
        assert_eq!(
            fs::read(path.join("preserve.me")).expect("read test data"),
            b"other"
        );
    }
    #[test]
    fn after_review_same_size_substitutions_changes_and_links_are_rejected() {
        let (_dir, path, sha) = sample();
        let target = path.join(format!("{sha}.gguf"));
        let snapshot =
            disk::guarded(&path, &sha, false, None).expect("check model files against the preview");
        let original = path.join("original");
        fs::rename(&target, &original).expect("move fixture");
        fs::write(&target, DATA).expect("write test data");
        assert!(disk::guarded(&path, &sha, false, Some(&snapshot)).is_err());
        let second =
            disk::guarded(&path, &sha, false, None).expect("check model files against the preview");
        fs::write(&target, b"modified").expect("write test data");
        assert!(disk::guarded(&path, &sha, false, Some(&second)).is_err());
        assert_eq!(fs::read(&target).expect("read test data"), b"modified");
        fs::remove_file(&target).expect("remove test file");
        symlink(&original, &target).expect("create test symlink");
        assert!(disk::guarded(&path, &sha, false, Some(&snapshot)).is_err());
        fs::remove_file(&target).expect("remove test file");
        fs::hard_link(&original, &target).expect("create test hard link");
        assert!(disk::guarded(&path, &sha, false, Some(&snapshot)).is_err());
        assert!(disk::guarded(&path, "../original", false, None).is_err());
        assert_eq!(fs::read(original).expect("read test data"), DATA);
    }
}
