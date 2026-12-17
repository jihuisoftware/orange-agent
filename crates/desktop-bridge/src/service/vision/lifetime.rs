//! The pinned llama.cpp server's router-child mode exits when stdin reaches
//! EOF. The launcher's write end never leaves the owner process. Its status
//! channel holds a second copy of the file lock through exec, so an immediate
//! restart cannot mistake a still-loading child for a stale socket.
use super::{Result, failure};
use crate::service::io;
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File},
    io::{ErrorKind, Read, Write},
    os::unix::{
        ffi::OsStrExt,
        fs::{FileTypeExt, MetadataExt},
        net::UnixStream,
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
};
use uuid::Uuid;

fn cleanup() -> crate::api::host::BridgeError {
    failure("VISION_CLEANUP")
}
fn busy() -> crate::api::host::BridgeError {
    failure("MODEL_SERVICE_BUSY")
}
const RECORD: &str = "vision-owner-v1.json";
const STATUS: &str = "vision-child-v1.lock";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    name: String,
    directory: (u64, u64),
    socket: Option<(u64, u64)>,
}
impl Record {
    fn path(&self, ipc: &Path) -> Result<PathBuf> {
        let meta = fs::symlink_metadata(ipc).map_err(|_| cleanup())?;
        if self.name.len() != 7
            || !self.name.bytes().all(|b| b.is_ascii_hexdigit())
            || !meta.is_dir()
            || (meta.dev(), meta.ino()) != self.directory
        {
            return Err(cleanup());
        }
        Ok(ipc.join(format!("{}.sock", self.name)))
    }
    fn identity(&self, ipc: &Path) -> Result<Option<(u64, u64)>> {
        let path = self.path(ipc)?;
        let meta = match fs::symlink_metadata(path) {
            Ok(m) => m,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            _ => return Err(cleanup()),
        };
        let id = (meta.dev(), meta.ino());
        if !meta.file_type().is_socket()
            || meta.nlink() != 1
            || self.socket.is_some_and(|old| old != id)
            || fs::metadata(ipc).map_err(|_| cleanup())?.uid() != meta.uid()
        {
            return Err(cleanup());
        }
        Ok(Some(id))
    }
    fn clear(&self, ipc: &Path) -> Result<()> {
        if let Some(identity) = self.identity(ipc)? {
            let path = self.path(ipc)?;
            // The app can die after bind but before the first identity observation.
            // Never unlink an accepting listener, a substituted file or a symlink.
            match UnixStream::connect(&path) {
                Err(e) if e.kind() == ErrorKind::ConnectionRefused => {}
                _ => return Err(busy()),
            }
            if self.identity(ipc)? != Some(identity) {
                return Err(cleanup());
            }
            fs::remove_file(path).map_err(|_| cleanup())?;
        }
        fs::remove_file(ipc.join(RECORD)).map_err(|_| cleanup())
    }
}

pub(crate) fn reserve(ipc: &Path) -> Result<File> {
    let root = io::directory(ipc)?;
    if root != ipc {
        return Err(cleanup());
    }
    let state = root.join(RECORD);
    let mut lock = io::bounded_lease(&root.join(STATUS), 64 * 1024)?;
    // This stream is reserved by the pinned server exclusively for router
    // status (no prompts or answers). Don't truncate an unrelated file.
    let mut bytes = Vec::new();
    lock.read_to_end(&mut bytes).map_err(|_| cleanup())?;
    if !bytes.is_empty() && !bytes.starts_with(b"cmd_child_to_router:state:") {
        return Err(cleanup());
    }
    match fs::symlink_metadata(&state) {
        Ok(_) => {
            let record: Record =
                serde_json::from_slice(&io::read(&state, 1024, true)?).map_err(|_| cleanup())?;
            record.clear(ipc)?;
        }
        Err(e) if e.kind() == ErrorKind::NotFound => {}
        _ => return Err(cleanup()),
    }
    lock.set_len(0).map_err(|_| cleanup())?;
    lock.rewind().map_err(|_| cleanup())?;
    Ok(lock)
}

use std::io::Seek;

pub(super) struct Lifetime {
    ipc: PathBuf,
    record: Record,
    lock: File,
    finished: bool,
}
impl Lifetime {
    pub(super) fn begin(ipc: &Path) -> Result<Self> {
        let lock = reserve(ipc)?;
        let m = fs::metadata(ipc).map_err(|_| cleanup())?;
        let record = Record {
            name: Uuid::new_v4().simple().to_string()[..7].into(),
            directory: (m.dev(), m.ino()),
            socket: None,
        };
        let socket = record.path(ipc)?;
        if socket.as_os_str().as_bytes().len() > 100
            || !matches!(fs::symlink_metadata(&socket),Err(e) if e.kind()==ErrorKind::NotFound)
        {
            return Err(cleanup());
        }
        io::write_json(&ipc.join(RECORD), &record)?;
        Ok(Self {
            ipc: ipc.into(),
            record,
            lock,
            finished: false,
        })
    }
    pub(super) fn path(&self) -> Result<PathBuf> {
        self.record.path(&self.ipc)
    }
    pub(super) fn observe(&mut self) -> Result<bool> {
        match self.record.identity(&self.ipc)? {
            None if self.record.socket.is_none() => Ok(false),
            None => Err(cleanup()),
            Some(id) => {
                if self.record.socket.is_none() {
                    self.record.socket = Some(id);
                    io::write_json(&self.ipc.join(RECORD), &self.record)?;
                }
                Ok(true)
            }
        }
    }
    pub(super) fn attach(&self, command: &mut Command, key: &str) -> Result<()> {
        if key.len() != 64 || !key.bytes().all(|v| v.is_ascii_hexdigit()) {
            return Err(cleanup());
        }
        // fd 2 is an isolated, read-only anonymous pipe. This child disables
        // logs. Feed the key before spawn so parent death cannot stall parsing.
        let (read, mut write) = std::io::pipe().map_err(|_| cleanup())?;
        writeln!(write, "{key}").map_err(|_| cleanup())?;
        drop(write);
        command
            .env("LLAMA_SERVER_ROUTER_PORT", "0")
            .args(["--api-key-file", "/dev/fd/2", "--log-disable"])
            .stdin(Stdio::piped())
            .stdout(Stdio::from(self.lock.try_clone().map_err(|_| cleanup())?))
            .stderr(Stdio::from(read));
        Ok(())
    }
    pub(super) fn finish(&mut self) -> Result<()> {
        if !self.finished {
            self.record.clear(&self.ipc)?;
            self.finished = true;
            self.lock.set_len(0).map_err(|_| cleanup())?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::{fs::symlink, net::UnixListener};
    fn root() -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir_in("/private/tmp").expect("create private test directory");
        let path = io::directory(&dir.path().join("ipc")).expect("open test directory");
        (dir, path)
    }
    #[test]
    fn only_a_released_recorded_and_unbound_socket_is_recovered() {
        let (_d, path) = root();
        let mut slot = Lifetime::begin(&path).expect("start test lifetime");
        let sock = slot.path().expect("resolve test path");
        let other = path.join("1234567.sock");
        let foreign = UnixListener::bind(&other).expect("bind local test listener");
        let listener = UnixListener::bind(&sock).expect("bind local test listener");
        assert!(slot.observe().expect("inspect test socket"));
        assert!(reserve(&path).is_err());
        drop(slot);
        assert!(reserve(&path).is_err());
        assert!(sock.exists());
        drop(listener);
        drop(reserve(&path).expect("reserve extension call"));
        assert!(!sock.exists() && other.exists());
        drop(foreign);
    }
    #[test]
    fn a_replaced_path_or_record_is_never_retired() {
        let (_d, path) = root();
        let mut slot = Lifetime::begin(&path).expect("start test lifetime");
        let sock = slot.path().expect("resolve test path");
        let listener = UnixListener::bind(&sock).expect("bind local test listener");
        assert!(slot.observe().expect("inspect test socket"));
        drop(listener);
        drop(slot);
        fs::rename(&sock, path.join("saved")).expect("move fixture");
        let replaced = UnixListener::bind(&sock).expect("bind local test listener");
        drop(replaced);
        assert!(reserve(&path).is_err());
        assert!(sock.exists());
        fs::remove_file(&sock).expect("remove test file");
        symlink(path.join("saved"), &sock).expect("create test symlink");
        assert!(reserve(&path).is_err() && sock.is_symlink());
        fs::remove_file(&sock).expect("remove test file");
        fs::write(&sock, b"keep").expect("write test data");
        assert!(reserve(&path).is_err());
        assert_eq!(fs::read(&sock).expect("read test data"), b"keep");
        io::write_json(
            &path.join(RECORD),
            &Record {
                name: "../file".into(),
                socket: None,
                directory: (0, 0),
            },
        )
        .expect("save test state");
        assert!(reserve(&path).is_err());
    }
}
