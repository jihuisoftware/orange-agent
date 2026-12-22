use super::cache_error;
use orange_model_runtime::cache::CacheError;
use std::io::{Error, ErrorKind};

#[test]
fn filesystem_errors_keep_their_own_recovery_codes() {
    for (kind, expected) in [
        (ErrorKind::StorageFull, "MODEL_DISK_FULL"),
        (ErrorKind::QuotaExceeded, "MODEL_FILESYSTEM_QUOTA"),
        (ErrorKind::PermissionDenied, "MODEL_STORAGE_UNAVAILABLE"),
    ] {
        assert_eq!(
            cache_error(CacheError::Io(Error::from(kind))).code,
            expected
        );
    }
    assert_eq!(cache_error(CacheError::Quota).code, "MODEL_CACHE_QUOTA");
}

#[cfg(all(target_os = "macos", feature = "cache-volume-tests"))]
#[tokio::test]
async fn full_owned_volume_does_not_activate_a_partial_model_and_import_can_resume()
-> Result<(), Box<dyn std::error::Error>> {
    use orange_model_runtime::cache::{ArtifactSpec, ModelCache};
    use sha2::{Digest, Sha256};
    use std::io::Write;
    use std::os::unix::fs::MetadataExt;
    use std::path::PathBuf;

    // Only the integration harness mounts this small disposable volume. Cap all
    // writes even when invoked by a caller with incorrect fixture parameters.
    let volume =
        PathBuf::from(std::env::var_os("ORANGE_TEST_CACHE_VOLUME").ok_or("missing volume")?);
    let pressure: usize = std::env::var("ORANGE_TEST_CACHE_FILL_BYTES")?.parse()?;
    if !volume.is_absolute()
        || volume != volume.canonicalize()?
        || pressure > 32 * 1024 * 1024
        || volume.metadata()?.dev() == volume.parent().ok_or("missing parent")?.metadata()?.dev()
    {
        return Err("a separate mounted fixture volume is required".into());
    }
    let owner = tempfile::tempdir_in(&volume)?;
    let denied = crate::host::resources::admit(owner.path(), 1).expect_err("small volume");
    assert_eq!(denied.code, "RESOURCE_DISK_LOW");
    assert_eq!(std::fs::read_dir(owner.path())?.count(), 0);
    println!("PASS preflight denied writes on the isolated low-space volume");
    let directory = owner.path().join("cache");
    let cache = ModelCache::new(&directory, 32 * 1024 * 1024)?;
    let mut source = tempfile::NamedTempFile::new()?;
    let mut bytes = vec![0x5a; 2 * 1024 * 1024];
    bytes[..4].copy_from_slice(b"GGUF");
    source.write_all(&bytes)?;
    source.as_file().sync_all()?;
    let hash = hex::encode(Sha256::digest(&bytes));
    let spec = ArtifactSpec::local_only(&hash, bytes.len() as u64, b"GGUF")?;
    let mut filler = tempfile::NamedTempFile::new_in(owner.path())?;
    for part in vec![0x42; pressure].chunks(64 * 1024) {
        if let Err(error) = filler.write_all(part) {
            if error.kind() != ErrorKind::StorageFull {
                return Err(error.into());
            }
            break;
        }
    }
    if let Err(error) = filler.as_file().sync_all()
        && error.kind() != ErrorKind::StorageFull
    {
        return Err(error.into());
    }
    let error = match cache.import_file(&spec, source.path()).await {
        Ok(_) => return Err("entire import fit into the pressure fixture".into()),
        Err(error) => error,
    };
    assert_eq!(cache_error(error).code, "MODEL_DISK_FULL");
    assert!(!directory.join(format!("{hash}.gguf")).exists());
    filler.close()?;
    let ready = cache.import_file(&spec, source.path()).await?;
    assert_eq!(ready.sha256(), hash);
    assert_eq!(std::fs::read(ready.path())?, bytes);
    println!(
        "PASS real ENOSPC refused model activation; the same pinned bytes imported after freeing space"
    );
    Ok(())
}
