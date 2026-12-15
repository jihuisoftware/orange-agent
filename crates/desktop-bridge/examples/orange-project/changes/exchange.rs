//! One durable intent per exchange. The private staging area is outside
//! source directories so a crash cannot make the normal source scan fail.
use super::*;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Flight {
    pub(super) name: String,
    pub(super) slot: [u8; 16],
    pub(super) reversing: bool,
    pub(super) previous: u64,
    pub(super) replacement: Option<u64>,
    pub(super) mode: u32,
    pub(super) prepared: bool,
}

#[cfg(test)]
pub(super) fn checkpoint(point: &str) {
    if env::var("OA_TEST_PROJECT_CRASH").as_deref() == Ok(point) {
        std::process::exit(71)
    }
}
#[cfg(not(test))]
pub(super) fn checkpoint(_: &str) {}

pub(super) fn source(root: &Path, name: &str) -> Result<fs::Metadata> {
    let path = root.join(name);
    let m = path.symlink_metadata()?;
    if path.canonicalize()? != path
        || m.dev() != root.metadata()?.dev()
        || !m.is_file()
        || m.nlink() != 1
        || m.uid() != rustix::process::geteuid().as_raw()
        || m.mode() & 0o7111 != 0
        || m.permissions().readonly()
    {
        return Err("expected editable private source on the project volume".into());
    }
    Ok(m)
}
impl Flight {
    pub(super) fn dir(&self, root: &Path) -> PathBuf {
        root.join(format!(".orange-swap-{}", hex::encode(self.slot)))
    }
    pub(super) fn check(&self, root: &Path, r: &Record) -> Result<()> {
        if let Some(c) = r.created.get(&self.name) {
            return c.check(root, &self.name, r);
        }
        let old = r.before.get(&self.name).ok_or("unknown journal source")?;
        let new = &r.after[&self.name];
        let (old, new) = if self.reversing {
            (new, old)
        } else {
            (old, new)
        };
        let live = source(root, &self.name)?;
        if self.reversing != (r.stage == "reverting") || live.mode() & 0o777 != self.mode {
            return Err("publication stage or permissions changed".into());
        }
        let before = live.ino() == self.previous;
        if !(before || (self.prepared && Some(live.ino()) == self.replacement))
            || read(&root.join(&self.name), FILE_LIMIT)? != *if before { old } else { new }
        {
            return Err("concurrent edit: live source identity or contents changed".into());
        }
        let dir = self.dir(root);
        match dir.symlink_metadata() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
            Ok(meta)
                if !meta.is_dir()
                    || meta.uid() != live.uid()
                    || meta.mode() & 0o077 != 0
                    || dir.canonicalize()? != dir =>
            {
                return Err("untrusted exchange directory".into());
            }
            _ => (),
        }
        for file in fs::read_dir(&dir)? {
            if file?.file_name() != "piece" {
                return Err("unrecognized file in exchange directory".into());
            }
        }
        let path = dir.join("piece");
        let staged = match OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&path)
        {
            Ok(f) => f,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        let m = staged.metadata()?;
        let expected = if before { new } else { old };
        if !m.is_file()
            || m.uid() != live.uid()
            || m.nlink() != 1
            || m.dev() != live.dev()
            || m.len() > expected.len() as u64
            || m.mode() & 0o7111 != 0
            || (self.prepared && m.mode() & 0o777 != self.mode)
            || if before {
                self.replacement.map_or(m.len() != 0, |id| id != m.ino())
            } else {
                m.ino() != self.previous
            }
        {
            return Err("unexpected retained file, keep the journal for manual inspection".into());
        }
        let mut bytes = Vec::new();
        staged.take(FILE_LIMIT as u64 + 1).read_to_end(&mut bytes)?;
        if (self.prepared && bytes != expected.as_bytes())
            || !expected.as_bytes().starts_with(&bytes)
        {
            return Err("retained file was edited, recovery refused".into());
        }
        Ok(())
    }
}

impl State {
    pub(super) fn tidy(&self, root: &Path, r: &mut Record) -> Result<()> {
        let Some(f) = &r.flight else { return Ok(()) };
        f.check(root, r)?;
        let dir = f.dir(root);
        let name = f.name.clone();
        self.mark_cleanup(root, r, &name)?;
        r.check_created(root)?;
        if dir.try_exists()? {
            match fs::remove_file(dir.join("piece")) {
                Ok(()) => File::open(&dir)?.sync_all()?,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
                Err(e) => return Err(e.into()),
            }
            fs::remove_dir(dir)?;
            File::open(root)?.sync_all()?;
        }
        if r.created.contains_key(&name) {
            checkpoint("create-retired");
        }
        Self::settle_created(root, r, &name)?;
        r.flight = None;
        save(&self.path, r)
    }
    pub(super) fn swap(
        &self,
        root: &Path,
        r: &mut Record,
        name: &str,
        old: &str,
        new: &str,
    ) -> Result<()> {
        let dest = root.join(name);
        let directory = dest.parent().ok_or("missing parent")?;
        let meta = source(root, name)?;
        if read(&dest, FILE_LIMIT)? != old {
            return Err("source changed before write".into());
        }
        let intent = Flight {
            name: name.into(),
            slot: *uuid::Uuid::new_v4().as_bytes(),
            reversing: r.stage == "reverting",
            previous: meta.ino(),
            replacement: None,
            mode: meta.mode() & 0o777,
            prepared: false,
        };
        let dir = intent.dir(root);
        if dir.try_exists()? {
            return Err("exchange directory collision".into());
        }
        r.flight = Some(intent);
        save(&self.path, r)?;
        checkpoint("intent");
        fs::DirBuilder::new().mode(0o700).create(&dir)?;
        File::open(root)?.sync_all()?;
        let area = File::open(&dir)?;
        let parent = File::open(directory)?;
        let mut file = OpenOptions::new()
            .write(true)
            .mode(0o600)
            .create_new(true)
            .open(dir.join("piece"))?;
        r.flight.as_mut().ok_or("lost intent")?.replacement = Some(file.metadata()?.ino());
        save(&self.path, r)?;
        let cut = new.len() / 2;
        file.write_all(&new.as_bytes()[..cut])?;
        checkpoint("partial");
        file.write_all(&new.as_bytes()[cut..])?;
        file.set_permissions(fs::Permissions::from_mode(meta.mode() & 0o777))?;
        file.sync_all()?;
        area.sync_all()?;
        r.flight.as_mut().ok_or("lost intent")?.prepared = true;
        save(&self.path, r)?;
        checkpoint("prepared");
        let f = r.flight.as_ref().ok_or("lost intent")?;
        f.check(root, r)?;
        let live = dest.file_name().ok_or("invalid destination")?;
        let exchange = || renameat_with(&area, "piece", &parent, live, RenameFlags::EXCHANGE);
        exchange()?;
        checkpoint("exchanged");
        if let Err(e) = f.check(root, r) {
            // Put a concurrent edit back only if the replacement is still ours.
            if source(root, name).is_ok_and(|m| Some(m.ino()) == f.replacement)
                && read(&dest, FILE_LIMIT).is_ok_and(|body| body == new)
            {
                exchange()?;
                parent.sync_all()?;
                area.sync_all()?;
            }
            return Err(e);
        }
        parent.sync_all()?;
        area.sync_all()?;
        checkpoint("synced");
        self.tidy(root, r)?;
        checkpoint("between");
        Ok(())
    }
}
