//! Compare the approved, extant files only. Never point Git at the checkout:
//! a throwaway bare repository uses only the local object database. No index,
//! project config, filters, hooks, history traversal or remote fallback.
use super::*;
use rustix::fs::{Mode, OFlags, openat};
use std::{
    io::{ErrorKind, Seek},
    process::Stdio,
    time::{Duration, Instant},
};

fn oid(value: &str) -> bool {
    value.len() == 40 && value.bytes().all(|b| b.is_ascii_hexdigit())
}
fn metadata(dir: &File, path: &str, limit: usize) -> Result<Option<String>> {
    let mut parent = dir.try_clone()?;
    let mut names = path.split('/').peekable();
    while let Some(name) = names.next() {
        if name.is_empty()
            || name.starts_with('.')
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        {
            return Err("unsupported git ref".into());
        }
        let mut flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK;
        if names.peek().is_some() {
            flags |= OFlags::DIRECTORY
        }
        parent = match openat(&parent, name, flags, Mode::empty()) {
            Ok(fd) => File::from(fd),
            Err(rustix::io::Errno::NOENT) => return Ok(None),
            Err(e) => return Err(e.into()),
        }
    }
    let m = parent.metadata()?;
    if !m.is_file() || m.nlink() != 1 || m.len() > limit as u64 {
        return Err("unsupported git metadata".into());
    }
    let mut text = String::new();
    parent.take(limit as u64 + 1).read_to_string(&mut text)?;
    if text.len() > limit || text.contains('\0') {
        return Err("bad git metadata".into());
    }
    Ok(Some(text))
}
fn head(git: &Path) -> Result<String> {
    let git = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
        .open(git)?;
    let raw = metadata(&git, "HEAD", 1024)?.ok_or("missing HEAD")?;
    let value = raw.trim_end();
    if oid(value) {
        return Ok(value.to_owned());
    }
    let name = value
        .strip_prefix("ref: ")
        .filter(|n| n.starts_with("refs/heads/"))
        .ok_or("unsupported HEAD")?;
    let hash = match metadata(&git, name, 64)? {
        Some(id) => id.trim_end().to_owned(),
        None => metadata(&git, "packed-refs", TOTAL_LIMIT)?
            .ok_or("unborn branch")?
            .lines()
            .find_map(|row| {
                row.split_once(' ')
                    .filter(|(_, n)| *n == name)
                    .map(|(id, _)| id.to_owned())
            })
            .ok_or("missing branch")?,
    };
    if !oid(&hash) {
        return Err("unsupported object id".into());
    }
    Ok(hash)
}

struct Store {
    bare: tempfile::TempDir,
    bin: PathBuf,
    objects: PathBuf,
    profile: String,
    start: Instant,
}
impl Store {
    fn open(objects: &Path) -> Result<Self> {
        if !cfg!(target_os = "macos") {
            return Err("Git sandbox unavailable".into());
        }
        let bin = runner::xcrun(&["--find", "git"])?;
        if !bin.starts_with("/Applications/Xcode.app/Contents/Developer/usr/bin")
            && !bin.starts_with("/Library/Developer/CommandLineTools/usr/bin")
        {
            return Err("unexpected Git tool".into());
        }
        let bare = tempfile::tempdir_in("/private/tmp")?;
        fs::create_dir(bare.path().join("refs"))?;
        fs::write(bare.path().join("HEAD"), "ref: refs/heads/unused\n")?;
        let profile = format!(
            r#"(version 1)
(deny default)
(import "system.sb")
(allow syscall* mach-bootstrap file-map-executable sysctl-read file-read-metadata)
(deny network* process-fork)
(allow process-exec (literal {}))
(allow file-read* (subpath "/usr") (subpath "/System") (subpath "/Library/Developer") (subpath "/Applications/Xcode.app") (literal "/dev/null") (literal "/dev/urandom") (literal "/dev/random") (subpath {}) (subpath {}))
"#,
            serde_json::to_string(&bin)?,
            serde_json::to_string(bare.path())?,
            serde_json::to_string(objects)?
        );
        Ok(Self {
            bare,
            bin,
            profile,
            objects: objects.into(),
            start: Instant::now(),
        })
    }
    fn run(&self, args: &[&str], input: &[u8], limit: usize) -> Result<Vec<u8>> {
        desk::guard()?;
        let mut stdin = tempfile::tempfile()?;
        stdin.write_all(input)?;
        stdin.rewind()?;
        let mut child = Command::new("/usr/bin/sandbox-exec")
            .arg("-p")
            .arg(&self.profile)
            .arg(&self.bin)
            .args([
                "--no-pager",
                "--literal-pathspecs",
                "--no-replace-objects",
                "--git-dir=.",
                "-c",
                "protocol.allow=never",
                "-c",
                "core.hooksPath=/dev/null",
            ])
            .args(args)
            .env_clear()
            .env("HOME", self.bare.path())
            .env("PATH", "/usr/bin:/bin")
            .env("LANG", "C")
            .env("GIT_OBJECT_DIRECTORY", &self.objects)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_OPTIONAL_LOCKS", "0")
            .env("GIT_NO_LAZY_FETCH", "1")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_ALLOW_PROTOCOL", "")
            .current_dir(self.bare.path())
            .stdin(stdin)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let pipe = child.stdout.take().ok_or("no Git pipe")?;
        let mut bytes = Vec::new();
        let status = std::thread::scope(|scope| -> Result<_> {
            let reader = scope.spawn(|| pipe.take(limit as u64 + 1).read_to_end(&mut bytes));
            let mut pulse = Instant::now();
            let result = (|| -> Result<_> {
                loop {
                    if let Some(status) = child.try_wait()? {
                        return Ok(status);
                    }
                    if self.start.elapsed() > Duration::from_secs(12) {
                        return Err("Git budget".into());
                    }
                    if pulse.elapsed() > Duration::from_millis(300) {
                        desk::guard()?;
                        pulse = Instant::now()
                    }
                    std::thread::sleep(Duration::from_millis(10));
                }
            })();
            if result.is_err() {
                let _ = child.kill();
                child.wait()?;
            }
            reader.join().map_err(|_| "Git reader stopped")??;
            result
        })?;
        if bytes.len() > limit {
            return Err("Git budget".into());
        }
        if !status.success() {
            return Err("cannot read local Git objects".into());
        }
        Ok(bytes)
    }
    fn previous(&self, base: &str, files: &Files) -> Result<Files> {
        if self.run(&["cat-file", "-t", base], b"", 32)? != b"commit\n" {
            return Err("expected Git commit".into());
        }
        let mut args = vec!["ls-tree", "-lz", "--full-tree", base, "--"];
        args.extend(files.keys().map(String::as_str));
        let raw = self.run(&args, b"", MAX_FILES * 384)?;
        let mut wanted = BTreeMap::new();
        let mut size = 0;
        for row in std::str::from_utf8(&raw)?.split_terminator('\0') {
            let (meta, path) = row.split_once('\t').ok_or("bad tree")?;
            let fields = meta.split_ascii_whitespace().collect::<Vec<_>>();
            let ["100644" | "100755", "blob", id, len] = fields.as_slice() else {
                return Err("unsupported HEAD entry".into());
            };
            let len = len.parse::<usize>()?;
            if len > FILE_LIMIT || size + len > TOTAL_LIMIT {
                return Err("Git budget".into());
            }
            size += len;
            if !oid(id) || !files.contains_key(path) || wanted.insert(path, (*id, len)).is_some() {
                return Err("unexpected tree".into());
            }
        }
        let mut old = Files::new();
        if wanted.is_empty() {
            return Ok(old);
        }
        let input: String = wanted.values().map(|(id, _)| format!("{id}\n")).collect();
        let batch = self.run(
            &["cat-file", "--batch"],
            input.as_bytes(),
            size + MAX_FILES * 80,
        )?;
        let mut data = batch.as_slice();
        for (path, (id, n)) in wanted {
            data = data
                .strip_prefix(format!("{id} blob {n}\n").as_bytes())
                .ok_or("unexpected blob")?;
            let (body, tail) = data.split_at_checked(n).ok_or("short blob")?;
            data = tail.strip_prefix(b"\n").ok_or("short batch")?;
            if body.contains(&0) {
                return Err("binary content".into());
            }
            old.insert(path.into(), std::str::from_utf8(body)?.to_owned());
        }
        if !data.is_empty() {
            return Err("extra blob".into());
        }
        Ok(old)
    }
}

type GitStamp = ((Vec<u8>, Vec<u8>), String);
fn stamp(git: &Path, objects: &Path) -> Result<GitStamp> {
    let ids = (wire::identity(git)?, wire::identity(objects)?);
    let info = objects.join("info");
    if info.try_exists()? {
        wire::identity(&info)?;
    }
    for file in ["alternates", "http-alternates"] {
        if !info
            .join(file)
            .symlink_metadata()
            .is_err_and(|e| e.kind() == ErrorKind::NotFound)
        {
            return Err("external objects disabled".into());
        }
    }
    Ok((ids, head(git)?))
}

// Only object IDs parsed from the sandboxed tree may be passed to cat-file.
// If HEAD changes or a read fails, never report the missing values as additions.
pub(super) fn indexed(root: &Path, keys: &[String]) -> Result<(String, Vec<Option<String>>)> {
    use std::collections::HashMap;
    if keys.is_empty()
        || keys.len() > 4096
        || keys.iter().any(|s| !orange_protocol::valid_digest(s))
    {
        return Err("Git budget".into());
    }
    let wanted: HashMap<_, _> = keys
        .iter()
        .enumerate()
        .map(|(i, k)| (k.as_str(), i))
        .collect();
    if wanted.len() != keys.len() {
        return Err("duplicate keys".into());
    }
    desk::guard()?;
    let git = root.join(".git");
    let objects = git.join("objects");
    let original = stamp(&git, &objects)?;
    let store = Store::open(&objects)?;
    let raw = store.run(
        &["ls-tree", "-rz", "--full-tree", &original.1],
        b"",
        8 * 1024 * 1024,
    )?;
    let mut matches = vec![];
    for row in raw.split(|b| *b == 0).filter(|r| !r.is_empty()) {
        let split = row.iter().position(|b| *b == b'\t').ok_or("bad Git tree")?;
        let path = &row[split + 1..];
        if ![b".rs".as_slice(), b".dart", b".py", b".ts"]
            .iter()
            .any(|extension| path.ends_with(extension))
        {
            continue;
        }
        let Some(&i) = wanted.get(digest(path).as_str()) else {
            continue;
        };
        let fields = std::str::from_utf8(&row[..split])?
            .split_ascii_whitespace()
            .collect::<Vec<_>>();
        let ["100644" | "100755", "blob", id] = fields.as_slice() else {
            return Err("unexpected blob".into());
        };
        if !oid(id) {
            return Err("invalid object".into());
        }
        matches.push((i, *id));
    }
    let mut versions = vec![None; keys.len()];
    let mut remaining = 64 * 1024 * 1024;
    for group in matches.chunks(256) {
        let input: String = group.iter().map(|(_, id)| format!("{id}\n")).collect();
        let batch = store.run(&["cat-file", "--batch"], input.as_bytes(), remaining)?;
        remaining -= batch.len();
        let mut data = batch.as_slice();
        for &(i, id) in group {
            let raw = data
                .strip_prefix(format!("{id} blob ").as_bytes())
                .ok_or("bad Git reply")?;
            let n = raw
                .iter()
                .take(16)
                .position(|c| *c == b'\n')
                .ok_or("bad blob length")?;
            let size = std::str::from_utf8(&raw[..n])?.parse::<usize>()?;
            let (body, tail) = raw[n + 1..]
                .split_at_checked(size)
                .ok_or("truncated Git reply")?;
            if versions[i].replace(digest(body)).is_some() {
                return Err("duplicate object".into());
            }
            data = tail.strip_prefix(b"\n").ok_or("bad Git terminator")?;
        }
        if !data.is_empty() {
            return Err("extra Git data".into());
        }
    }
    desk::guard()?;
    if original != stamp(&git, &objects)? {
        return Err("stale change".into());
    }
    Ok((original.1, versions))
}

pub(super) fn compare(root: &Path, lang: &str) -> Result<wire::Comparison> {
    desk::guard()?;
    let git = root.join(".git");
    let objects = git.join("objects");
    let stamp = || stamp(&git, &objects);
    let original = stamp()?;
    let current = read_tree(root, lang)?;
    let previous = Store::open(&objects)?.previous(&original.1, &current)?;
    desk::guard()?;
    let patch = if previous == current {
        String::new()
    } else {
        changes::git_diff(&previous, &current)?
    };
    if original != stamp()? || current != read_tree(root, lang)? {
        return Err("stale change".into());
    }
    let view = wire::Comparison {
        head: original.1,
        files: hashes(&current),
        patch,
    };
    if !view.valid() {
        return Err("unsupported Git diff".into());
    }
    desk::guard()?;
    Ok(view)
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    fn fixture() -> Result<tempfile::TempDir> {
        let tmp = tempfile::tempdir_in("/private/tmp")?;
        let root = tmp.path();
        fs::create_dir(root.join("test"))?;
        fs::create_dir(root.join("lib"))?;
        fs::write(root.join("pubspec.yaml"), "name: sample\n")?;
        fs::write(root.join("lib/main.dart"), "int value = 1;\n")?;
        fs::write(root.join("test/value_test.dart"), "void main() {}\n")?;
        fs::write(root.join("private.txt"), "private data\n")?;
        git(root, &["init", "-q"])?;
        git(root, &["add", "."])?;
        git(root, &["commit", "-qm", "local comparison fixture"])?;
        Ok(tmp)
    }
    fn git(root: &Path, args: &[&str]) -> Result<()> {
        let out = Command::new("/usr/bin/git")
            .current_dir(root)
            .args([
                "-c",
                "core.hooksPath=/dev/null",
                "-c",
                "commit.gpgSign=false",
                "-c",
                "core.fsmonitor=false",
            ])
            .args(args)
            .output()?;
        if !out.status.success() {
            return Err(format!("fixture git {}", args[0]).into());
        }
        Ok(())
    }
    #[test]
    fn current_content_only_and_no_repository_programs() -> Result<()> {
        let tmp = fixture()?;
        let root = tmp.path();
        let view = compare(root, "dart")?;
        assert!(view.patch.is_empty());
        assert_eq!(view.files.len(), 3);
        git(root, &["pack-refs", "--all"])?;
        git(root, &["repack", "-ad"])?;
        fs::write(root.join("lib/main.dart"), "int value = 2;\n")?;
        git(root, &["add", "lib/main.dart"])?;
        let index = fs::read(root.join(".git/index"))?;
        fs::write(root.join("lib/main.dart"), "int value = 3;\n")?;
        fs::write(root.join("lib/new.dart"), "int added = 4;\n")?;
        fs::remove_file(root.join("private.txt"))?;
        fs::write(root.join(".gitattributes"), "*.dart diff=custom\n")?;
        git(root, &["config", "diff.custom.textconv", "touch did-run"])?;
        git(root, &["config", "core.fsmonitor", "touch did-run"])?;
        let changed = compare(root, "dart")?;
        assert_eq!(view.head, changed.head);
        assert!(
            changed.patch.contains("-int value = 1;")
                && changed.patch.contains("+int value = 3;")
                && changed.patch.contains("+int added = 4;")
        );
        assert!(!changed.patch.contains("private") && !changed.patch.contains("value = 2;"));
        assert!(!root.join("did-run").exists());
        assert_eq!(index, fs::read(root.join(".git/index"))?);
        git(root, &["checkout", "--detach", "-q", "HEAD"])?;
        assert_eq!(compare(root, "dart")?.patch, changed.patch);
        Ok(())
    }
    #[test]
    fn compare_four_index_languages_without_treating_script_files_as_additions() -> Result<()> {
        let tmp = fixture()?;
        let root = tmp.path();
        let inputs = [
            ("price.py", "def price(): return 7"),
            ("total.ts", "export const total = 9;"),
            ("lib/main.dart", "int value = 1;\n"),
            ("tax.rs", "fn tax() {}"),
        ];
        for (file, text) in inputs {
            fs::write(root.join(file), text)?;
        }
        git(root, &["add", "price.py", "total.ts", "tax.rs"])?;
        git(root, &["commit", "-qm", "local index fixture"])?;
        let index = fs::read(root.join(".git/index"))?;
        fs::write(root.join("price.py"), "def price(): return 42")?;
        let mut keys = inputs
            .iter()
            .map(|(path, _)| digest(path))
            .collect::<Vec<_>>();
        keys.push(digest("new.ts"));
        let (_, versions) = indexed(root, &keys)?;
        let mut expected = inputs
            .iter()
            .map(|(_, text)| Some(digest(text)))
            .collect::<Vec<_>>();
        expected.push(None);
        assert_eq!(versions, expected);
        assert_eq!(index, fs::read(root.join(".git/index"))?);
        Ok(())
    }
    #[test]
    fn reject_external_object_store_and_refs() -> Result<()> {
        use std::os::unix::fs::symlink;
        let tmp = fixture()?;
        let root = tmp.path();
        let pointer = root.join(".git/objects/info/alternates");
        symlink(root.join("absent"), &pointer)?;
        assert!(compare(root, "dart").is_err());
        fs::remove_file(pointer)?;
        fs::remove_file(root.join(".git/HEAD"))?;
        symlink(root.join("private.txt"), root.join(".git/HEAD"))?;
        assert!(compare(root, "dart").is_err());
        fs::remove_file(root.join(".git/HEAD"))?;
        fs::write(
            root.join(".git/HEAD"),
            "ref: refs/heads/../../../private.txt\n",
        )?;
        assert!(compare(root, "dart").is_err());
        Ok(())
    }
}
