//! Local operator bootstrap for the private-network pilot. Keys never appear
//! in arguments, logs, the relay, or the coordination database.
use orange_network::{SecretKey, protocol::Binding};
use rustix::fs::OFlags;
use std::{
    fs::{File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
};
type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

pub fn root(path: &Path) -> Result<()> {
    let m = path.symlink_metadata()?;
    if !path.is_absolute()
        || path.canonicalize()? != path
        || !m.is_dir()
        || m.mode() & 0o077 != 0
        || m.uid() != rustix::process::geteuid().as_raw()
    {
        return Err("choose a private owner-only absolute directory".into());
    }
    Ok(())
}
pub fn read(path: &Path, max: u64) -> Result<Vec<u8>> {
    let f = OpenOptions::new()
        .read(true)
        .custom_flags((OFlags::NOFOLLOW | OFlags::NONBLOCK).bits() as i32)
        .open(path)?;
    let m = f.metadata()?;
    if !m.is_file()
        || m.nlink() != 1
        || m.mode() & 0o077 != 0
        || m.uid() != rustix::process::geteuid().as_raw()
        || m.len() > max
    {
        return Err("unsafe local credential file".into());
    }
    let mut data = Vec::new();
    f.take(max + 1).read_to_end(&mut data)?;
    if data.len() as u64 != m.len() {
        return Err("credential changed".into());
    }
    Ok(data)
}
pub fn create(dir: &Path) -> Result<String> {
    root(dir)?;
    let key = SecretKey::generate();
    let mut out = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(dir.join("endpoint.key"))?;
    out.write_all(&key.to_bytes())?;
    out.sync_all()?;
    File::open(dir)?.sync_all()?;
    Ok(key.public().to_string())
}
pub fn key(dir: &Path) -> Result<SecretKey> {
    root(dir)?;
    let data = read(&dir.join("endpoint.key"), 32)?;
    Ok(SecretKey::from_bytes(data.as_slice().try_into()?))
}
pub fn binding(path: &Path) -> Result<Binding> {
    let b: Binding = serde_json::from_slice(&read(path, 2048)?)?;
    if !b.valid() {
        return Err("invalid binding".into());
    }
    Ok(b)
}
