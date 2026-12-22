//! Publish by exclusive rename into the reviewed directory. Rollback takes
//! the exact file back into private staging before it can ever be unlinked.
use super::exchange::{Flight, checkpoint, source};
use super::*;

#[derive(Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Stamp {
    inode: u64,
    mtime: i64,
    nanos: i64,
}
impl Stamp {
    fn of(m: &fs::Metadata) -> Self {
        Self {
            inode: m.ino(),
            mtime: m.mtime(),
            nanos: m.mtime_nsec(),
        }
    }
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Creation {
    pub parent: (u64, u64),
    published: Option<Stamp>,
    staged: Option<Stamp>,
    cleanup_live: Option<bool>,
}
fn meta(path: &Path) -> Result<Option<fs::Metadata>> {
    match path.symlink_metadata() {
        Ok(m) => Ok(Some(m)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}
fn directory(root: &Path, name: &str) -> Result<(u64, u64)> {
    let dest = root.join(name);
    let dir = dest.parent().ok_or("invalid directory")?;
    let m = dir.symlink_metadata()?;
    if !dir.starts_with(root)
        || !dir.is_absolute()
        || dir.canonicalize()? != dir
        || !m.is_dir()
        || m.uid() != rustix::process::geteuid().as_raw()
        || m.dev() != root.metadata()?.dev()
        || m.mode() & 0o022 != 0
    {
        return Err("new module needs a canonical owner-controlled directory".into());
    }
    Ok((m.dev(), m.ino()))
}
pub(crate) fn fresh_parent(root: &Path, name: &str) -> Result<(u64, u64)> {
    let parent = directory(root, name)?;
    if meta(&root.join(name))?.is_some() {
        return Err("creation target already exists".into());
    }
    Ok(parent)
}
impl Creation {
    pub(super) fn new(root: &Path, name: &str) -> Result<Self> {
        Ok(Self {
            parent: fresh_parent(root, name)?,
            published: None,
            staged: None,
            cleanup_live: None,
        })
    }
    fn stamp(&self, root: &Path, name: &str, text: &str) -> Result<Option<Stamp>> {
        if directory(root, name)? != self.parent {
            return Err("new file directory changed".into());
        }
        let path = root.join(name);
        if meta(&path)?.is_none() {
            return Ok(None);
        }
        let m = source(root, name)?;
        if m.mode() & 0o777 != 0o600 || read(&path, FILE_LIMIT)? != text {
            return Err("new file changed; refuse to replace or remove it".into());
        }
        Ok(Some(Stamp::of(&m)))
    }
    pub(super) fn check(&self, root: &Path, name: &str, r: &Record) -> Result<()> {
        let live = self.stamp(root, name, &r.after[name])?;
        if let Some(f) = &r.flight
            && f.name == name
        {
            if f.reversing != (r.stage == "reverting") || f.mode != 0o600 {
                return Err("invalid creation phase".into());
            }
            let staged_path = f.dir(root).join("piece");
            let area = f.dir(root);
            if let Some(d) = meta(&area)? {
                if !d.is_dir()
                    || d.mode() & 0o077 != 0
                    || d.uid() != rustix::process::geteuid().as_raw()
                    || d.dev() != self.parent.0
                    || area.canonicalize()? != area
                {
                    return Err("unexpected staging directory".into());
                }
                for e in fs::read_dir(&area)? {
                    if e?.file_name() != "piece" {
                        return Err("unexpected staging content".into());
                    }
                }
            }
            let piece = meta(&staged_path)?;
            if self.cleanup_live.is_some_and(|v| v != live.is_some())
                || (self.cleanup_live.is_none()
                    && live.is_none()
                    && piece.is_none()
                    && (f.reversing || f.replacement.is_some()))
            {
                return Err("missing or changed creation during recovery".into());
            }
            if live.is_some() && piece.is_some() {
                return Err("creation collision".into());
            }
            if f.reversing {
                let old = self.published.ok_or("missing rollback identity")?;
                if f.previous != old.inode || live.is_some_and(|s| s != old) {
                    return Err("rollback identity differs".into());
                }
            } else if live.is_some() && (!f.prepared || live != self.staged) {
                return Err("unrelated file appeared".into());
            }
            if let Some(m) = piece {
                let text = &r.after[name];
                if !m.is_file()
                    || m.nlink() != 1
                    || m.uid() != rustix::process::geteuid().as_raw()
                    || m.mode() & 0o7777 != 0o600
                    || m.dev() != self.parent.0
                    || m.len() > text.len() as u64
                {
                    return Err("untrusted staged module".into());
                }
                let expected = if f.reversing {
                    self.published
                } else {
                    self.staged
                };
                if f.prepared && Some(Stamp::of(&m)) != expected
                    || !f.prepared && f.replacement.map_or(m.len() != 0, |ino| m.ino() != ino)
                {
                    return Err("staged identity changed".into());
                }
                let bytes = fs::read(&staged_path)?;
                if !text.as_bytes().starts_with(&bytes) || f.prepared && bytes != text.as_bytes() {
                    return Err("staged bytes changed".into());
                }
            }
        } else if live != self.published || self.staged.is_some() || self.cleanup_live.is_some() {
            return Err("creation target identity or existence changed".into());
        }
        Ok(())
    }
}
impl Record {
    pub(super) fn check_created(&self, root: &Path) -> Result<()> {
        for (name, c) in &self.created {
            c.check(root, name, self)?;
        }
        Ok(())
    }
}
impl State {
    pub(super) fn mark_cleanup(&self, root: &Path, r: &mut Record, name: &str) -> Result<()> {
        if let Some(c) = r.created.get_mut(name)
            && c.cleanup_live.is_none()
        {
            c.cleanup_live = Some(c.stamp(root, name, &r.after[name])?.is_some());
            save(&self.path, r)?;
            checkpoint("create-cleanup");
        }
        Ok(())
    }
    pub(super) fn settle_created(root: &Path, r: &mut Record, name: &str) -> Result<()> {
        if let Some(c) = r.created.get_mut(name) {
            let current = c.stamp(root, name, &r.after[name])?;
            if c.cleanup_live != Some(current.is_some())
                || (current.is_some() && current != c.staged.or(c.published))
            {
                return Err("changed destination during cleanup".into());
            }
            c.published = current;
            c.cleanup_live = None;
            c.staged = None;
        }
        Ok(())
    }
    pub(super) fn create_or_retract(&self, root: &Path, r: &mut Record, name: &str) -> Result<()> {
        r.check_created(root)?;
        let c = &r.created[name];
        let reverse = r.stage == "reverting";
        if reverse != c.published.is_some() {
            return Err("wrong creation direction".into());
        }
        let dest = root.join(name);
        let parent = File::open(dest.parent().ok_or("no parent")?)?;
        let m = parent.metadata()?;
        if (m.dev(), m.ino()) != c.parent {
            return Err("parent replaced".into());
        }
        let intent = Flight {
            name: name.into(),
            slot: *uuid::Uuid::new_v4().as_bytes(),
            reversing: reverse,
            previous: c.published.map_or(0, |v| v.inode),
            replacement: None,
            mode: 0o600,
            prepared: reverse,
        };
        let dir = intent.dir(root);
        if meta(&dir)?.is_some() {
            return Err("staging collision".into());
        }
        r.flight = Some(intent);
        save(&self.path, r)?;
        checkpoint("create-intent");
        fs::DirBuilder::new().mode(0o700).create(&dir)?;
        File::open(root)?.sync_all()?;
        let area = File::open(&dir)?;
        if !reverse {
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(dir.join("piece"))?;
            let f = r.flight.as_mut().ok_or("intent lost")?;
            f.replacement = Some(file.metadata()?.ino());
            save(&self.path, r)?;
            let text = r.after[name].as_bytes();
            let (a, b) = text.split_at(text.len() / 2);
            file.write_all(a)?;
            checkpoint("create-partial");
            file.write_all(b)?;
            file.sync_all()?;
            area.sync_all()?;
            r.created.get_mut(name).ok_or("creation missing")?.staged =
                Some(Stamp::of(&file.metadata()?));
            r.flight.as_mut().ok_or("intent lost")?.prepared = true;
            save(&self.path, r)?;
        }
        checkpoint("create-prepared");
        r.check_created(root)?;
        let leaf = dest.file_name().ok_or("no leaf")?;
        let publish = || renameat_with(&area, "piece", &parent, leaf, RenameFlags::NOREPLACE);
        if reverse {
            renameat_with(&parent, leaf, &area, "piece", RenameFlags::NOREPLACE)?;
        } else {
            publish()?;
        }
        checkpoint("create-moved");
        if let Err(e) = r.check_created(root) {
            // A concurrent replacement must never be deleted as our output.
            if reverse {
                publish()?;
                area.sync_all()?;
                parent.sync_all()?;
            }
            return Err(e);
        }
        parent.sync_all()?;
        area.sync_all()?;
        checkpoint("create-synced");
        self.tidy(root, r)?;
        checkpoint("create-between");
        Ok(())
    }
}
