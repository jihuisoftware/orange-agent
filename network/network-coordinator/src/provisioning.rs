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

// Share the exact node enrollment schema. This command builds an offer only;
// the node and caller must still independently authorize the reviewed route.
#[path = "../../../server/contracts/personal-node/network_v1.rs"]
pub mod wire;

pub fn offer(
    dir: &Path,
    binding_path: &Path,
    request_path: &Path,
    relay: &str,
    ips: &[String],
) -> Result<wire::Approval> {
    let key = key(dir)?;
    let b = binding(binding_path)?;
    let request: wire::Enrollment = serde_json::from_slice(&read(request_path, 4096)?)?;
    let (adaptive, ips) = match ips {
        [flag, caller, node] if flag == "--adaptive" => (
            Some(wire::DirectPair {
                caller: caller.parse()?,
                node: node.parse()?,
            }),
            &ips[3..],
        ),
        _ => (None, ips),
    };
    let direct = match ips {
        [] => None,
        [caller, node] => Some(wire::DirectPair {
            caller: caller.parse()?,
            node: node.parse()?,
        }),
        _ => return Err("expected both private IPv4 addresses or neither".into()),
    };
    let route = wire::Route {
        coordinator: key.public().to_string(),
        binding: b,
        relay: relay.to_owned(),
        direct,
        adaptive,
    };
    let at = super::now()?;
    if request.state != "pending"
        || request.route.is_some()
        || request.expires <= at
        || !route.valid(&request.registration, &request.node)
    {
        return Err("pending request does not match the selected route".into());
    }
    // Do not bootstrap a fresh database or mint any votes as a side effect.
    let db = rusqlite::Connection::open_with_flags(
        dir.join("bindings.sqlite"),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )?;
    let b = &route.binding;
    let active: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM bindings
        WHERE id=? AND caller=? AND node=? AND epoch=? AND revoked=0 AND expires>?
        AND caller_ok=0 AND node_ok=0)",
        rusqlite::params![b.id, b.caller, b.node, b.epoch, at],
        |r| r.get(0),
    )?;
    if !active {
        return Err("binding is missing, expired or already decided".into());
    }
    Ok(wire::Approval {
        registration: request.registration,
        route,
    })
}
