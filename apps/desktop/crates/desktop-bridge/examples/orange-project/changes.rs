use super::*;
mod create;
mod exchange;
pub(crate) use create::fresh_parent;
use rustix::fs::{RenameFlags, renameat_with};

pub struct State {
    path: PathBuf,
    _lock: File,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    flight: Option<exchange::Flight>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    created: BTreeMap<String, create::Creation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    goal: Option<String>,
    nonce: String,
    stage: String,
    report: Report,
    before: Files,
    after: Files,
}
impl Record {
    fn id(&self, root: &Path, undo: bool) -> Result<String> {
        let meta = root.metadata()?;
        if matches!(
            self.report.version,
            scope::VERSION | SOURCE_REPORT | BUILD_REPORT
        ) {
            return Ok(digest(serde_json::to_vec(&(
                if self.report.version == BUILD_REPORT {
                    "orange-project-v9"
                } else if self.report.version == SOURCE_REPORT {
                    "orange-project-v8"
                } else {
                    "orange-project-v6"
                },
                meta.dev(),
                meta.ino(),
                undo,
                &self.nonce,
                &self.goal,
                &self.report.files,
                &self.report.scoped_suite,
                &self.report.diff,
                &self.before,
                &self.after,
                &self.report.baseline,
                &self.report.verified,
            ))?));
        }
        if matches!(self.report.version, 4 | 5) {
            let parents = self
                .created
                .iter()
                .map(|(k, v)| (k, v.parent))
                .collect::<BTreeMap<_, _>>();
            return Ok(digest(serde_json::to_vec(&(
                if self.report.version == 5 {
                    "orange-project-v5"
                } else {
                    "orange-project-v4"
                },
                meta.dev(),
                meta.ino(),
                undo,
                &self.nonce,
                &self.goal,
                &self.report.files,
                &self.report.diff,
                &self.before,
                &self.after,
                &parents,
                &self.report.coding,
                &self.report.baseline,
                &self.report.verified,
            ))?));
        }
        if let Some(trace) = &self.report.coding {
            return Ok(digest(serde_json::to_vec(&(
                "orange-project-v2",
                meta.dev(),
                meta.ino(),
                undo,
                &self.nonce,
                &self.goal,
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
            &self.goal,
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
pub(super) fn git_diff(before: &Files, after: &Files) -> Result<String> {
    let tmp = tempfile::tempdir_in("/private/tmp")?;
    let base = tmp.path();
    fs::create_dir(base.join("old"))?;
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
            "--no-renames",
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

impl Record {
    fn resume_id(&self, root: &Path, files: &Files) -> Result<String> {
        Ok(digest(serde_json::to_vec(&(
            "resume-publication-v1",
            self.id(root, true)?,
            hashes(files),
            &self.flight,
        ))?))
    }
}
pub enum Action {
    Apply,
    Resume,
    Rollback,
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
            || (matches!(
                r.report.version,
                scope::VERSION | SOURCE_REPORT | BUILD_REPORT
            ) && (!r.created.is_empty() || r.after.len() > scope::MAX_EDITS))
            || r.after.is_empty()
            || r.before.len() + r.created.len() != r.after.len()
            || r.before
                .keys()
                .any(|k| !r.after.contains_key(k) || r.created.contains_key(k))
            || r.created.len() != r.report.coding.as_ref().map_or(0, |c| c.created.len())
            || !r
                .created
                .keys()
                .all(|k| r.after.get(k).is_some_and(|v| addition(&r.report, k, v)))
            || !r.before.iter().all(|(k, b)| {
                (if r.report.version == scope::VERSION {
                    scope::editable(k)
                } else {
                    supported(k, &r.report.language)
                }) && coding::allows(&r.report, k, b, &r.after[k])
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
        File::open(self.path.parent().ok_or("state directory")?)?.sync_all()?;
        Ok(())
    }
    // The on-disk journal is private. Only a matching, settled preview or
    // publication may be reviewed in a newly paired session.
    pub fn review(&self, root: &Path) -> Result<Report> {
        if !self.path.try_exists()? {
            return Err("no active change".into());
        }
        let r = self.load()?;
        if r.goal != desk::owner() {
            return Err("different goal".into());
        }
        let undo = r.stage == "applied";
        if (!undo && r.stage != "proposed") || r.flight.is_some() {
            return Err("incomplete operation".into());
        }
        let current = workset::current(root, &r.report)?;
        let (before, after) = Self::versions(&r, &current)?;
        r.check_created(root)?;
        if current != if undo { after } else { before }
            || r.report.receipt.as_ref() != Some(&r.id(root, undo)?)
        {
            return Err("stale change".into());
        }
        let mut report = r.report;
        report.phase = r.stage;
        report.files = hashes(&current);
        if !report.valid() {
            return Err("invalid review".into());
        }
        Ok(report)
    }
    pub fn status(&self, root: &Path) -> Result<()> {
        if !self.path.try_exists()? {
            println!("no active change");
            return Ok(());
        }
        let r = self.load()?;
        coding::describe(&r.report);
        println!("{}\n{}", r.stage, r.report.diff);
        let current = workset::current(root, &r.report)?;
        let (original, candidate) = Self::versions(&r, &current)?;
        let undo = r.stage != "proposed";
        let token = r.id(root, undo)?;
        if r.report.receipt.as_ref() != Some(&token) {
            return Err("project directory or receipt changed".into());
        }
        r.check_created(root)?;
        let count = r
            .after
            .keys()
            .filter(|k| current.get(*k) == candidate.get(*k))
            .count();
        println!("published files: {count}/{}", r.after.len());
        if let Some(f) = &r.flight {
            f.check(root, &r)?;
        }
        if (r.stage == "proposed" && current != original)
            || (r.stage == "applied" && current != candidate)
        {
            return Err("stale change".into());
        }
        if r.stage == "applying" {
            println!("resume digest: {}", r.resume_id(root, &current)?);
        }
        println!(
            "{} digest: {token}",
            if undo { "rollback" } else { "apply" }
        );
        Ok(())
    }
    fn versions(r: &Record, current: &Files) -> Result<(Files, Files)> {
        let mut original = current.clone();
        for name in r.created.keys() {
            original.remove(name);
        }
        original.extend(r.before.clone());
        let mut candidate = original.clone();
        candidate.extend(r.after.clone());
        if hashes(&original) != r.report.files
            || original.keys().any(|k| !current.contains_key(k))
            || candidate.len() > r.report.max_files()
            || candidate.values().map(String::len).sum::<usize>() > r.report.max_bytes()
            || current
                .iter()
                .any(|(k, v)| original.get(k) != Some(v) && candidate.get(k) != Some(v))
            || git_diff(&r.before, &r.after)? != r.report.diff
        {
            return Err("stale source, tests or patch; no changes applied".into());
        }
        Ok((original, candidate))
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
        if workset::current(root, report)? != *before {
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
        let mut created = BTreeMap::new();
        for (k, text) in after.iter().filter(|(k, _)| !before.contains_key(*k)) {
            if !addition(report, k, text) {
                return Err("unauthorized new file".into());
            }
            created.insert(k.clone(), create::Creation::new(root, k)?);
            next.insert(k.clone(), text.clone());
        }
        if created.len() != report.coding.as_ref().map_or(0, |c| c.created.len())
            || after.len() > report.max_files()
            || after.values().map(String::len).sum::<usize>() > report.max_bytes()
        {
            return Err("unbound creation or source budget".into());
        }
        if matches!(
            report.version,
            scope::VERSION | SOURCE_REPORT | BUILD_REPORT
        ) && (!created.is_empty() || next.len() > scope::MAX_EDITS)
        {
            return Err("scope change limit".into());
        }
        report.diff = git_diff(&prev, &next)?;
        report.phase = "proposed".into();
        let mut r = Record {
            flight: None,
            created,
            goal: desk::owner(),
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
        desk::guard()?;
        save(&self.path, &r)
    }
    pub fn publish(&self, root: &Path, lang: &str, id: &str, action: Action) -> Result<Report> {
        let mut r = self.load()?;
        let undo = matches!(action, Action::Rollback);
        let resume = matches!(action, Action::Resume);
        let current = workset::current(root, &r.report)?;
        let approved = r.id(root, undo || resume)?;
        if (lang != r.report.language && r.report.version != scope::VERSION)
            || r.report.receipt.as_ref() != Some(&approved)
            || (resume && (r.stage != "applying" || r.resume_id(root, &current)? != id))
            || (!resume
                && (approved != id
                    || (undo && !matches!(r.stage.as_str(), "applying" | "applied" | "reverting"))
                    || (!undo && r.stage != "proposed")))
        {
            return Err("stale or unapproved operation".into());
        }
        let (original, candidate) = Self::versions(&r, &current)?;
        r.check_created(root)?;
        if (!undo && !resume && current != original)
            || (r.stage == "applied" && current != candidate)
        {
            return Err("stale source, tests or patch; no changes applied".into());
        }
        if let Some(f) = &r.flight {
            f.check(root, &r)?;
        }
        if !undo {
            let test = workset::verify(&r.report, &candidate)?;
            coding::verify_suite(&r.report, &test)?;
            if !test.success() || test.passed != r.report.required_passes() {
                return Err("candidate no longer passes; refused".into());
            }
        }
        if workset::current(root, &r.report)? != current {
            return Err("project changed after review".into());
        }
        desk::guard()?;
        self.tidy(root, &mut r)?;
        r.stage = if undo { "reverting" } else { "applying" }.into();
        let rollback_id = r.id(root, true)?;
        r.report.receipt = Some(rollback_id.clone());
        save(&self.path, &r)?;
        eprintln!("rollback digest: {rollback_id}");
        let target = if undo { &original } else { &candidate };
        let mut expected = current.clone();
        let mut order = r
            .created
            .keys()
            .chain(r.before.keys())
            .cloned()
            .collect::<Vec<_>>();
        if undo {
            order.reverse();
        }
        for path in order {
            if current.get(&path) != target.get(&path) {
                if workset::current(root, &r.report)? != expected {
                    return Err("project changed during publication".into());
                }
                r.check_created(root)?;
                desk::guard()?;
                if r.created.contains_key(&path) {
                    self.create_or_retract(root, &mut r, &path)?;
                } else {
                    self.swap(root, &mut r, &path, &current[&path], &target[&path])?;
                }
                if let Some(body) = target.get(&path) {
                    expected.insert(path, body.clone());
                } else {
                    expected.remove(&path);
                }
            }
        }
        r.check_created(root)?;
        if workset::current(root, &r.report)? != *target {
            return Err("post-write version changed; inspect status".into());
        }
        let mut legacy_blocked = false;
        let verified = if undo && r.report.compilation_blocked() {
            let (out, issues) = runner::compiler::inspect(target, lang)?;
            if issues.is_empty() || out.diagnostics != r.report.baseline.diagnostics {
                return Err("restored bytes but original compiler diagnostics changed; keep rollback journal".into());
            }
            out
        } else if undo && lang == "dart" && matches!(r.report.version, 1 | 2 | 4) {
            // The old runner counted non-compiling scripts as failed tests.
            // Preserve its real baseline, label the restored state separately.
            let (out, issues) = runner::compiler::inspect(target, lang)?;
            if issues.is_empty() {
                coding::verify_suite(&r.report, &out)?;
            } else {
                legacy_blocked = true;
            }
            out
        } else {
            let out = workset::verify(&r.report, target)?;
            coding::verify_suite(&r.report, &out)?;
            out
        };
        if workset::current(root, &r.report)? != *target {
            return Err("post-test version changed; inspect status".into());
        }
        r.check_created(root)?;
        let mut report = r.report.clone();
        report.files = hashes(target);
        report.verified = Some(verified);
        if undo {
            report.phase = "reverted".into();
            if legacy_blocked {
                report.version = 5;
            }

            report.receipt = None;
            if !report.valid() {
                return Err("cannot confirm rollback report; journal retained".into());
            }
            fs::remove_file(&self.path)?;
            File::open(self.path.parent().ok_or("state directory")?)?.sync_all()?;
        } else {
            if !report
                .verified
                .as_ref()
                .is_some_and(|o| o.success() && o.passed == report.required_passes())
            {
                return Err("post-write tests failed; inspect status and rollback".into());
            }
            r.stage = "applied".into();
            save(&self.path, &r)?;
            report.phase = "applied".into();
        }
        Ok(report)
    }
}

#[cfg(test)]
mod tests;

fn addition(r: &Report, path: &str, text: &str) -> bool {
    matches!(r.version, 4 | 5)
        && !r.files.contains_key(path)
        && r.coding.as_ref().is_some_and(|c| {
            c.created.get(path) == Some(&digest(text))
                && coding::create::valid_file(path, text, &r.language, c)
        })
}
