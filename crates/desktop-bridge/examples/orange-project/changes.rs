use super::*;
use rustix::fs::{RenameFlags, renameat_with};

pub struct State {
    path: PathBuf,
    _lock: File,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    nonce: String,
    stage: String,
    report: Report,
    before: Files,
    after: Files,
}
impl Record {
    fn id(&self, root: &Path, undo: bool) -> Result<String> {
        let meta = root.metadata()?;
        if let Some(trace) = &self.report.coding {
            return Ok(digest(serde_json::to_vec(&(
                "orange-project-v2",
                meta.dev(),
                meta.ino(),
                undo,
                &self.nonce,
                &self.report.files,
                &self.report.diff,
                &self.before,
                &self.after,
                trace,
                &self.report.baseline,
                &self.report.verified,
            ))?));
        }
        Ok(digest(serde_json::to_vec(&(
            "orange-project-v1",
            meta.dev(),
            meta.ino(),
            undo,
            &self.nonce,
            &self.report.files,
            &self.report.diff,
            &self.before,
            &self.after,
        ))?))
    }
}

fn private_dir(path: &Path) -> Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)?;
    let meta = path.symlink_metadata()?;
    if !meta.is_dir()
        || meta.mode() & 0o077 != 0
        || meta.uid() != rustix::process::geteuid().as_raw()
    {
        return Err("private state directory required".into());
    }
    Ok(())
}
pub(super) fn save(path: &Path, data: &impl Serialize) -> Result<()> {
    let parent = path.parent().ok_or("missing parent")?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    serde_json::to_writer(&mut temp, data)?;
    temp.as_file().sync_all()?;
    temp.persist(path)?;
    File::open(parent)?.sync_all()?;
    Ok(())
}
fn git_diff(before: &Files, after: &Files) -> Result<String> {
    let tmp = tempfile::tempdir_in("/private/tmp")?;
    let base = tmp.path();
    materialize(&base.join("old"), before)?;
    materialize(&base.join("new"), after)?;
    let git = || {
        let mut git = Command::new("/usr/bin/git");
        git.env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", base)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CEILING_DIRECTORIES", base)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .current_dir(base);
        git
    };
    let out = git()
        .args([
            "--no-pager",
            "diff",
            "--no-index",
            "--no-ext-diff",
            "--no-textconv",
            "--no-color",
            "--",
            "old",
            "new",
        ])
        .output()?;
    if out.status.code() != Some(1) || out.stdout.is_empty() || out.stdout.len() > 32768 {
        return Err("no reviewable Git diff".into());
    }
    let patch = String::from_utf8(out.stdout)?;
    if patch.chars().any(|c| {
        c.is_control() && !matches!(c, '\t' | '\n' | '\r')
            || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
    }) {
        return Err("unsafe display characters in diff".into());
    }
    fs::write(base.join("review.patch"), &patch)?;
    for (side, reverse) in [("old", false), ("new", true)] {
        let mut cmd = git();
        cmd.current_dir(base.join(side))
            .args(["apply", "--check", "--no-index", "-p2"]);
        if reverse {
            cmd.arg("--reverse");
        }
        if !cmd.arg(base.join("review.patch")).status()?.success() {
            return Err("Git rejected patch or reversal".into());
        }
    }
    Ok(patch)
}

fn swap(root: &Path, name: &str, old: &str, new: &str) -> Result<()> {
    let dest = root.join(name);
    let directory = dest.parent().ok_or("missing parent")?;
    if dest.canonicalize()? != dest || read(&dest, FILE_LIMIT)? != old {
        return Err("source changed before write".into());
    }
    let metadata = dest.symlink_metadata()?;
    if metadata.uid() != rustix::process::geteuid().as_raw()
        || metadata.mode() & 0o7111 != 0
        || metadata.permissions().readonly()
    {
        return Err("not an editable, non-executable user source".into());
    }
    let dir = File::open(directory)?;
    let mut temp = tempfile::Builder::new()
        .prefix(".orange-swap-")
        .tempfile_in(directory)?;
    temp.write_all(new.as_bytes())?;
    temp.as_file()
        .set_permissions(fs::Permissions::from_mode(metadata.mode() & 0o777))?;
    temp.as_file().sync_all()?;
    let (_, backup) = temp.keep()?;
    let live = dest.file_name().ok_or("invalid destination")?;
    let prior = backup.file_name().ok_or("invalid temporary file")?;
    let exchange = || renameat_with(&dir, prior, &dir, live, RenameFlags::EXCHANGE);
    if let Err(e) = exchange() {
        fs::remove_file(&backup)?;
        return Err(e.into());
    }
    if !backup
        .symlink_metadata()
        .is_ok_and(|m| m.ino() == metadata.ino() && m.dev() == metadata.dev())
        || !read(&backup, FILE_LIMIT).is_ok_and(|s| s == old)
    {
        if read(&dest, FILE_LIMIT).is_ok_and(|s| s == new) {
            exchange()?;
        }
        return Err(format!("concurrent edit, retained file {backup:?}").into());
    }
    dir.sync_all()?;
    fs::remove_file(backup)?;
    Ok(())
}

impl State {
    pub fn open(root: &Path) -> Result<Self> {
        let base = PathBuf::from(env::var_os("HOME").ok_or("HOME required")?)
            .join(".local/state/orange-project");
        if !base.is_absolute() {
            return Err("absolute HOME required".into());
        }
        let dir = base.join(digest(root.as_os_str().as_encoded_bytes()));
        private_dir(&dir)?;
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .custom_flags(libc::O_NOFOLLOW)
            .mode(0o600)
            .open(dir.join("lock"))?;
        lock.try_lock()
            .map_err(|_| "another project operation is running")?;
        Ok(Self {
            path: dir.join("active.json"),
            _lock: lock,
        })
    }
    fn load(&self) -> Result<Record> {
        let r: Record = serde_json::from_str(&read(&self.path, 4 * 1024 * 1024)?)?;
        if !r.report.valid()
            || r.before.is_empty()
            || !r.before.keys().eq(r.after.keys())
            || !r.before.iter().all(|(k, b)| {
                supported(k, &r.report.language)
                    && coding::allows(&r.report, k, b, &r.after[k])
                    && r.report.files.get(k) == Some(&digest(b))
            })
        {
            return Err("invalid project journal".into());
        }
        Ok(r)
    }
    pub fn retire(&self, root: &Path, id: &str) -> Result<()> {
        let record = self.load()?;
        if !matches!(record.stage.as_str(), "applied" | "proposed")
            || record.id(root, record.stage == "applied")? != id
            || record.report.receipt.as_deref() != Some(id)
        {
            return Err("stale receipt or incomplete operation".into());
        }
        fs::remove_file(&self.path)?;
        Ok(())
    }
    pub fn status(&self) -> Result<()> {
        if !self.path.try_exists()? {
            println!("no active change");
            return Ok(());
        }
        let r = self.load()?;
        coding::describe(&r.report);
        println!(
            "{}\n{}\n{}",
            r.stage,
            r.report.diff,
            r.report.receipt.ok_or("no receipt")?
        );
        Ok(())
    }
    pub fn propose(
        &self,
        root: &Path,
        before: &Files,
        after: &Files,
        report: &mut Report,
    ) -> Result<()> {
        if self.path.try_exists()? && self.load()?.stage != "proposed" {
            return Err("retain pending rollback; inspect status first".into());
        }
        if read_tree(root, &report.language)? != *before {
            return Err("project changed during plan".into());
        }
        let mut prev = Files::new();
        let mut next = Files::new();
        for (k, old) in before {
            let new = after.get(k).ok_or("missing candidate")?;
            if old != new {
                if !coding::allows(report, k, old, new) {
                    return Err("tests and manifests are immutable".into());
                }
                prev.insert(k.clone(), old.clone());
                next.insert(k.clone(), new.clone());
            }
        }
        report.diff = git_diff(&prev, &next)?;
        report.phase = "proposed".into();
        let mut r = Record {
            nonce: uuid::Uuid::new_v4().to_string(),
            stage: "proposed".into(),
            report: report.clone(),
            before: prev,
            after: next,
        };
        report.receipt = Some(r.id(root, false)?);
        if !report.valid() {
            return Err("invalid proposal".into());
        }
        r.report = report.clone();
        save(&self.path, &r)
    }
    pub fn publish(&self, root: &Path, lang: &str, id: &str, undo: bool) -> Result<Report> {
        let mut r = self.load()?;
        if lang != r.report.language
            || r.id(root, undo)? != id
            || r.report.receipt.as_deref() != Some(id)
            || (undo && !matches!(r.stage.as_str(), "applying" | "applied" | "reverting"))
            || (!undo && r.stage != "proposed")
        {
            return Err("stale or unapproved operation".into());
        }
        let current = read_tree(root, lang)?;
        let mut original = current.clone();
        original.extend(r.before.clone());
        let mut candidate = original.clone();
        candidate.extend(r.after.clone());
        if hashes(&original) != r.report.files
            || current.len() != original.len()
            || current
                .iter()
                .any(|(k, v)| original.get(k) != Some(v) && candidate.get(k) != Some(v))
            || (!undo && current != original)
            || (r.stage == "applied" && current != candidate)
            || git_diff(&r.before, &r.after)? != r.report.diff
        {
            return Err("stale source, tests or patch; no changes applied".into());
        }
        if !undo {
            let test = runner::verify(&candidate, lang)?;
            coding::verify_suite(&r.report, &test)?;
            if !test.success() || test.passed != r.report.baseline.passed + r.report.baseline.failed
            {
                return Err("candidate no longer passes; refused".into());
            }
        }
        if read_tree(root, lang)? != current {
            return Err("project changed after review".into());
        }
        r.stage = if undo { "reverting" } else { "applying" }.into();
        let rollback_id = r.id(root, true)?;
        r.report.receipt = Some(rollback_id.clone());
        save(&self.path, &r)?;
        eprintln!("rollback digest: {rollback_id}");
        let target = if undo { &original } else { &candidate };
        for path in r.before.keys() {
            if current[path] != target[path] {
                swap(root, path, &current[path], &target[path])?;
            }
        }
        if read_tree(root, lang)? != *target {
            return Err("post-write version changed; inspect status".into());
        }
        let verified = runner::verify(target, lang)?;
        coding::verify_suite(&r.report, &verified)?;
        if read_tree(root, lang)? != *target {
            return Err("post-test version changed; inspect status".into());
        }
        let mut report = r.report.clone();
        report.files = hashes(target);
        report.verified = Some(verified);
        if undo {
            report.phase = "reverted".into();
            report.receipt = None;
            fs::remove_file(&self.path)?;
        } else {
            r.stage = "applied".into();
            save(&self.path, &r)?;
            if !report.verified.as_ref().is_some_and(|o| {
                o.success() && o.passed == report.baseline.passed + report.baseline.failed
            }) {
                return Err("post-write tests failed; inspect status and rollback".into());
            }
            report.phase = "applied".into();
        }
        Ok(report)
    }
}
