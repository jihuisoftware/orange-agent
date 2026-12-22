//! Import only archives named and authenticated by the project's frozen lock.
//! No access to the developer's Cargo configuration, credentials or live index.
use super::*;
use flate2::read::GzDecoder;

const FILE: usize = 8 * 1024 * 1024;
const MAX: usize = 64 * 1024 * 1024;

pub(super) fn prepare(work: &Path, files: &Files) -> Result<()> {
    let (_, archives) = cargo_layout::locked(&files["Cargo.lock"])?;
    if archives.is_empty() {
        return Ok(());
    }
    let cache = PathBuf::from(
        env::var_os("ORANGE_CRATE_DIR")
            .ok_or("set ORANGE_CRATE_DIR to the trusted directory of locked .crate archives")?,
    );
    if !cache.is_absolute() || cache.canonicalize()? != cache || !cache.is_dir() {
        return Err("expected canonical absolute path to offline .crate directory".into());
    }
    let vendor = work.join("vendor");
    fs::create_dir(&vendor)?;
    let mut remaining = MAX;
    let mut count = 4096usize;
    for archive in archives {
        let name = &archive.name;
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(cache.join(format!("{name}.crate")))
            .map_err(|_| format!("missing offline archive {name}.crate"))?;
        let meta = file.metadata()?;
        if !meta.is_file() || meta.nlink() != 1 || meta.len() > FILE as u64 {
            return Err("unsafe or oversized crate archive".into());
        }
        let mut bytes = vec![];
        file.take(FILE as u64 + 1).read_to_end(&mut bytes)?;
        if bytes.len() != meta.len() as usize || digest(&bytes) != archive.checksum {
            return Err(format!("locked checksum mismatch for {name}").into());
        }
        let dest = vendor.join(name);
        fs::create_dir(&dest)?;
        let mut hashes = BTreeMap::new();
        // Never delegate extraction or preserve links, ownership, modes or devices.
        let mut tar = tar::Archive::new(
            GzDecoder::new(bytes.as_slice()).take((remaining + 8 * 1024 * 1024) as u64),
        );
        for item in tar.entries()? {
            count = count
                .checked_sub(1)
                .ok_or("dependency file budget exceeded")?;
            let mut entry = item?;
            let full = entry
                .path()?
                .to_str()
                .ok_or("non-UTF8 archive path")?
                .to_owned();
            let relative = full
                .strip_prefix(name)
                .and_then(|p| p.strip_prefix('/'))
                .ok_or("wrong archive root")?;
            let kind = entry.header().entry_type();
            if kind.is_dir() {
                continue;
            }
            if !kind.is_file()
                || relative.len() > 240
                || !relative
                    .split('/')
                    .all(|part| !matches!(part, "" | "." | ".."))
                || relative.contains(['\\', ':'])
                || !safe_text(relative)
                || entry.size() > FILE as u64
            {
                return Err("unsafe dependency archive entry".into());
            }
            remaining = remaining
                .checked_sub(entry.size() as usize)
                .ok_or("extracted dependency budget exceeded")?;
            let mut data = Vec::new();
            entry.read_to_end(&mut data)?;
            if data.len() != entry.size() as usize {
                return Err("incomplete dependency".into());
            }
            let target = dest.join(relative);
            fs::create_dir_all(target.parent().ok_or("missing dependency parent")?)?;
            File::create_new(target)?.write_all(&data)?;
            hashes.insert(relative.to_owned(), digest(data));
        }
        if !hashes.contains_key("Cargo.toml") {
            return Err("missing dependency manifest".into());
        }
        serde_json::to_writer(
            File::create_new(dest.join(".cargo-checksum.json"))?,
            &serde_json::json!({"files":hashes,"package":archive.checksum}),
        )?;
    }
    fs::create_dir(work.join("cargo"))?;
    let mut config = File::create_new(work.join("cargo/config.toml"))?;
    writeln!(
        config,
        "[source.crates-io]\nreplace-with='verified'\n[source.verified]\ndirectory='{}'\n[net]\noffline=true",
        vendor.display()
    )?;
    Ok(())
}
