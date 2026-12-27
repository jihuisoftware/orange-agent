//! The compiler and declarations come from pinned archives, never a project's
//! node_modules, package scripts, editor plugins or compiler configuration.
use super::*;
use flate2::read::GzDecoder;

#[derive(Deserialize)]
struct Package {
    archive: String,
    sha256: String,
    root: String,
    name: String,
    version: String,
}

fn prepare(modules: &Path) -> Result<()> {
    let folder =
        PathBuf::from(env::var_os("ORANGE_TYPESCRIPT_DIR").ok_or("missing TypeScript toolchain")?);
    if !folder.is_absolute() || folder.canonicalize()? != folder || !folder.is_dir() {
        return Err("invalid TypeScript toolchain path".into());
    }
    let packages: Vec<Package> = serde_json::from_str(include_str!("typescript.lock.json"))?;
    let mut left = 32 * 1024 * 1024usize;
    for package in packages {
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(folder.join(&package.archive))?;
        let m = file.metadata()?;
        const MAX: u64 = 8 * 1024 * 1024;
        if !m.is_file() || m.nlink() != 1 || m.len() > MAX {
            return Err("invalid TypeScript archive".into());
        }
        let mut data = vec![];
        file.take(MAX + 1).read_to_end(&mut data)?;
        if data.len() as u64 != m.len() || digest(&data) != package.sha256 {
            return Err("modified TypeScript archive".into());
        }
        let root = modules.join(&package.name);
        let mut archive = tar::Archive::new(GzDecoder::new(data.as_slice()).take(48 * 1024 * 1024));
        for entry in archive.entries()? {
            let mut entry = entry?;
            let path = entry.path()?.strip_prefix(&package.root)?.to_owned();
            let rel = path.to_str().ok_or("non-UTF8 toolchain filename")?;
            if rel != "package.json"
                && !rel.ends_with(".d.ts")
                && !(package.name == "typescript" && rel == "lib/_tsc.js")
            {
                continue;
            }
            if !entry.header().entry_type().is_file()
                || path
                    .components()
                    .any(|p| !matches!(p, std::path::Component::Normal(_)))
            {
                return Err("unexpected TypeScript archive member".into());
            }
            left = left
                .checked_sub(usize::try_from(entry.size())?)
                .ok_or("TypeScript toolchain limit")?;
            let target = root.join(path);
            fs::create_dir_all(target.parent().ok_or("invalid toolchain member")?)?;
            let mut output = File::create_new(target)?;
            let size = entry.size();
            if std::io::copy(&mut entry, &mut output)? != size {
                return Err("truncated TypeScript archive".into());
            }
        }
        let info: serde_json::Value =
            serde_json::from_slice(&fs::read(root.join("package.json"))?)?;
        if info["name"] != package.name || info["version"] != package.version {
            return Err("TypeScript metadata changed".into());
        }
    }
    Ok(())
}

fn issue(line: &str, files: &Files) -> Option<compiler::Issue> {
    let (location, detail) = line.split_once("): error TS")?;
    let (path, coords) = location.rsplit_once('(')?;
    let (row, col) = coords.split_once(',')?;
    let (code, message) = detail.split_once(": ")?;
    if !path.ends_with(".ts") || !files.contains_key(path) || code.parse::<u32>().is_err() {
        return None;
    }
    scripts::diagnostic(
        path,
        row.parse().ok()?,
        col.parse().ok()?,
        &format!("TS{code}"),
        message,
        files,
    )
}

pub(super) fn check(work: &Path, node: &Path, files: &Files) -> Result<()> {
    let modules = work.join("node_modules");
    fs::create_dir(&modules)?;
    prepare(&modules).map_err(|_| "unverified TypeScript toolchain")?;
    let mut args = vec![
        "--no-warnings",
        "node_modules/typescript/lib/_tsc.js",
        "--ignoreConfig",
        "--noEmit",
        "--strict",
        "--pretty",
        "false",
        "--target",
        "ES2022",
        "--lib",
        "ES2022",
        "--module",
        "NodeNext",
        "--types",
        "node",
        "--allowImportingTsExtensions",
        "--erasableSyntaxOnly",
    ];
    args.extend(
        files
            .keys()
            .filter(|p| p.ends_with(".ts"))
            .map(String::as_str),
    );
    let result = run(work, node, &args, false)?;
    // The project tests get their own code and the interpreter only.
    fs::remove_dir_all(&modules)?;
    if read_tree(work, "typescript")? != *files {
        return Err("compiler changed selected input".into());
    }
    if result.ok && result.log.trim().is_empty() {
        return Ok(());
    }
    let issues: Vec<_> = result
        .log
        .lines()
        .filter_map(|l| issue(l, files))
        .take(64)
        .collect();
    if !matches!(result.status, Some(1 | 2)) || issues.is_empty() {
        return Err(format!("TypeScript check unavailable: {}", summarize(&result.log)).into());
    }
    Err(Box::new(compiler::Failure(
        issues,
        "typescript compilation failed",
    )))
}
