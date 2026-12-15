use super::{Error, Profile, Result, hex64};
use crate::owned::{
    wire::digest,
    workspace_wire::{MAX_FILE, MAX_INPUTS, MAX_TOTAL, rust_source},
};
use rustix::{
    fs::{MemfdFlags, memfd_create},
    process,
};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File},
    io::{self, Read, Seek, Write},
    os::fd::AsRawFd,
    os::unix::{fs::MetadataExt, process::CommandExt},
    process::{Command, Stdio},
};

pub(super) fn verify(vm: &Profile) -> Result<()> {
    let dir = &vm.dir;
    let meta = dir.metadata()?;
    let uid = process::geteuid().as_raw();
    if uid == 0
        || dir.canonicalize()? != *dir
        || !meta.is_dir()
        || meta.uid() != uid
        || meta.mode() & 0o077 != 0
        || dir.to_str().is_none_or(|s| s.contains([':', ',', '\n']))
    {
        return Err(Error::Config);
    }
    fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open("/dev/kvm")?;
    let manifest = dir.join("profile.json");
    if !manifest.symlink_metadata()?.is_file() || manifest.metadata()?.len() > 16384 {
        return Err(Error::Config);
    }
    let raw = fs::read(manifest)?;
    if digest(&raw) != vm.pin {
        return Err(Error::Config);
    }
    let files: BTreeMap<String, String> =
        serde_json::from_slice(&raw).map_err(|_| Error::Config)?;
    if files.len() + 1 != fs::read_dir(dir)?.count()
        || !["qemu", "bios", "kernel", "base.gz", "linuxboot_dma.bin"]
            .iter()
            .all(|k| files.contains_key(*k))
    {
        return Err(Error::Config);
    }
    for (name, hash) in files {
        if !hex64(&hash) || name.starts_with('.') || name.contains('/') {
            return Err(Error::Config);
        }
        let path = dir.join(name);
        let m = path.symlink_metadata()?;
        if !m.is_file()
            || m.uid() != uid
            || m.mode() & 0o6022 != 0
            || m.nlink() != 1
            || m.len() > 512 * 1024 * 1024
        {
            return Err(Error::Config);
        }
        let mut h = Sha256::new();
        let mut f = File::open(path)?;
        let mut buf = [0; 32768];
        loop {
            let n = f.read(&mut buf)?;
            if n == 0 {
                break;
            }
            h.update(&buf[..n]);
        }
        if hex::encode(h.finalize()) != hash {
            return Err(Error::Config);
        }
    }
    Ok(())
}

fn record(out: &mut File, name: &str, mode: u32, data: &[u8]) -> Result<()> {
    let ino = out.stream_position()? + 1;
    let n = data.len();
    let l = name.len() + 1;
    write!(
        out,
        "070701{ino:08x}{mode:08x}00000000000000000000000100000000{n:08x}00000000000000000000000000000000{l:08x}00000000{name}\0"
    )?;
    align(out)?;
    out.write_all(data)?;
    align(out)
}
fn align(out: &mut File) -> Result<()> {
    let pad = (4 - out.stream_position()? % 4) % 4;
    out.write_all(&[0; 3][..pad as usize])?;
    Ok(())
}
fn number(input: &mut &[u8]) -> Result<usize> {
    let mut bytes = [0; 4];
    input.read_exact(&mut bytes)?;
    Ok(u32::from_le_bytes(bytes) as usize)
}
fn source(out: &mut File, mut input: &[u8]) -> Result<()> {
    let size = number(&mut input)?;
    if !(8..=MAX_FILE as usize).contains(&size) {
        return Err(Error::Config);
    }
    let code = input.split_off(..size).ok_or(Error::Config)?;
    record(out, "src/lib.rs", 0o100444, code)?;
    let count = number(&mut input)?;
    if !(1..=MAX_INPUTS).contains(&count) {
        return Err(Error::Config);
    }
    let mut names = BTreeSet::new();
    let mut dirs = BTreeSet::new();
    let mut total = 0;
    for _ in 0..count {
        let length = number(&mut input)?;
        let len = number(&mut input)?;
        total += len;
        if length > 160 || len > MAX_FILE as usize || total > MAX_TOTAL as usize {
            return Err(Error::Config);
        }
        let path = std::str::from_utf8(input.split_off(..length).ok_or(Error::Config)?)
            .map_err(|_| Error::Config)?;
        if !rust_source(path)
            || !names.insert(path)
            || path.split('/').count() > 8
            || !path.split('/').all(|p| {
                !p.is_empty()
                    && !p.starts_with('.')
                    && p.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            })
        {
            return Err(Error::Config);
        }
        for (ix, _) in path.match_indices('/').skip(1) {
            if dirs.insert(&path[..ix]) {
                record(out, &path[..ix], 0o40755, &[])?;
            }
        }
        record(
            out,
            path,
            0o100444,
            input.split_off(..len).ok_or(Error::Config)?,
        )?;
    }
    if !input.is_empty() {
        return Err(Error::Config);
    }
    record(out, "TRAILER!!!", 0, &[])
}

/// Re-exec as the VM process so cancellation targets QEMU itself, including on node death.
pub fn launch() -> std::result::Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args().skip(2).collect();
    let [path, pin, parent] = args.as_slice() else {
        return Err("invalid invocation".into());
    };
    process::set_parent_process_death_signal(Some(process::Signal::KILL))?;
    if process::getppid().map(|p| p.as_raw_pid()) != Some(parent.parse()?) {
        return Err("owner unavailable".into());
    }
    let profile = Profile::open(path.into(), pin.clone())?;
    let dir = &profile.dir;
    let mut frame = Vec::new();
    io::stdin().take(335000).read_to_end(&mut frame)?;
    let mut ram = File::from(memfd_create("orange-guest", MemfdFlags::empty())?);
    io::copy(&mut File::open(dir.join("base.gz"))?, &mut ram)?;
    align(&mut ram)?;
    source(&mut ram, &frame)?;
    ram.rewind()?;
    let initrd = format!("/proc/self/fd/{}", ram.as_raw_fd());
    let error = Command::new(dir.join("qemu"))
        .current_dir(dir)
        .env_clear()
        .env("LD_LIBRARY_PATH", dir)
        .stdin(Stdio::null())
        .args([
            "-no-user-config",
            "-nodefaults",
            "-display",
            "none",
            "-serial",
            "stdio",
            "-monitor",
            "none",
            "-no-reboot",
            "-machine",
            "pc,accel=kvm",
            "-cpu",
            "host",
            "-m",
            "3072M",
            "-smp",
            "1",
            "-nic",
            "none",
            "-sandbox",
            "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny",
            "-bios",
            "bios",
            "-L",
            ".",
            "-kernel",
            "kernel",
            "-initrd",
            &initrd,
            "-append",
            "console=ttyS0,115200 quiet loglevel=1 rootfstype=ramfs panic=-1 init=/init",
        ])
        .exec();
    Err(error.into())
}
