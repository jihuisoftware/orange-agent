pub(crate) mod compiler;
mod dart;
pub(super) mod flutter;
mod registry;
mod scripts;
mod typescript;
use super::*;
use rustix::process::{Pid, Signal, kill_process_group};
use std::{
    os::unix::process::CommandExt,
    process::Stdio,
    thread,
    time::{Duration, Instant},
};

// Trusted developer projects only. The profile is inherited by build and test
// processes. Never fall back to running on the actual checkout.
fn profile(work: &Path, tools: &Path) -> Result<String> {
    let literal = |p: &Path| -> Result<String> {
        Ok(serde_json::to_string(
            p.to_str().ok_or("non-UTF8 tool path")?,
        )?)
    };
    if !cfg!(target_os = "macos") {
        return Err("macOS isolation unavailable".into());
    }
    Ok(format!(
        r#"(version 1)
(deny default)
(import "system.sb")
(allow syscall* mach-bootstrap file-map-executable process-fork process-exec sysctl-read file-read-metadata)
(deny network*)
(allow file-read* (subpath "/usr") (subpath "/System") (subpath "/Library/Developer") (subpath "/Applications/Xcode.app") (subpath "/private/etc") (literal "/dev/null") (literal "/dev/urandom") (literal "/dev/random") (subpath {}))
(allow file-read* file-write* (subpath {}) (literal "/dev/null"))
"#,
        literal(tools)?,
        literal(work)?
    ))
}
pub(super) fn xcrun(args: &[&str]) -> Result<PathBuf> {
    let out = Command::new("/usr/bin/xcrun")
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .args(args)
        .output()?;
    if !out.status.success() {
        return Err("Xcode SDK unavailable".into());
    }
    Ok(PathBuf::from(String::from_utf8(out.stdout)?.trim()).canonicalize()?)
}
struct Run {
    status: Option<i32>,
    ok: bool,
    log: String,
}
fn run(work: &Path, tool: &Path, args: &[&str], rust: bool) -> Result<Run> {
    run_scoped(work, tool, args, rust, None)
}
fn run_scoped(
    work: &Path,
    tool: &Path,
    args: &[&str],
    rust: bool,
    flutter: Option<&[PathBuf]>,
) -> Result<Run> {
    let tools = tool
        .parent()
        .and_then(Path::parent)
        .ok_or("invalid compiler path")?;
    if tools.parent().is_none() || !tools.is_dir() {
        return Err("invalid tool directory".into());
    }
    if matches!(
        tool.file_name().and_then(|s| s.to_str()),
        Some("python3.12" | "node")
    ) {
        if tool
            .parent()
            .and_then(Path::file_name)
            .is_none_or(|s| s != "bin")
            || work.starts_with(tools)
            || tools.parent() == Some(Path::new("/"))
            || env::var_os("HOME").is_some_and(|h| Path::new(&h).starts_with(tools))
        {
            return Err("invalid standalone interpreter root".into());
        }
    }
    let mut cmd = Command::new("/usr/bin/sandbox-exec");
    let log = tempfile::tempfile()?;
    let mut policy = profile(work, tools)?;
    if matches!(
        tool.file_name().and_then(|s| s.to_str()),
        Some("python3.12" | "node")
    ) {
        for name in ["src", "tests", "package.json", "pyproject.toml"] {
            policy.push_str(&format!(
                "(deny file-write* (subpath {}))\n",
                serde_json::to_string(&work.join(name))?
            ));
        }
    }
    if let Some(extra) = flutter {
        for name in [
            "lib",
            "test",
            "pubspec.yaml",
            "pubspec.lock",
            "packages.json",
            "entry.dart",
        ] {
            policy.push_str(&format!(
                "(deny file-write* (subpath {}))
",
                serde_json::to_string(&work.join(name))?
            ));
        }
        for path in extra {
            policy.push_str(&format!(
                "(allow file-read* (subpath {}))\n",
                serde_json::to_string(path)?
            ));
        }
    }
    cmd.args(["-p", &policy])
        .arg(tool)
        .args(args)
        .current_dir(work)
        .env_clear()
        .env("HOME", work)
        .env("TMPDIR", work)
        .env("PATH", "/usr/bin:/bin")
        .env("DART_SUPPRESS_ANALYTICS", "true")
        .env("PUB_CACHE", work.join("pubcache"))
        .stdin(Stdio::null())
        .stdout(Stdio::from(log.try_clone()?))
        .stderr(Stdio::from(log.try_clone()?))
        .process_group(0);
    if flutter.is_some() {
        cmd.env("FLUTTER_TEST", "true");
    }
    if rust {
        cmd.env("RUSTC", tools.join("bin/rustc"))
            .env("CARGO_HOME", work.join("cargo"))
            .env("CARGO_TARGET_DIR", work.join("out"))
            .env("CARGO_BUILD_JOBS", "2")
            .env("CARGO_PROFILE_TEST_DEBUG", "0")
            .env("CARGO_PROFILE_TEST_STRIP", "none")
            .env("CARGO_INCREMENTAL", "0")
            .env("SDKROOT", xcrun(&["--sdk", "macosx", "--show-sdk-path"])?)
            .env(
                "RUSTFLAGS",
                format!("-C linker={}", xcrun(&["-f", "clang"])?.display()),
            );
    }
    super::desk::guard()?;
    let mut child = cmd.spawn()?;
    let pid = Pid::from_raw(child.id() as i32).ok_or("no child PID")?;
    let start = Instant::now();
    let mut pulse = Instant::now();
    let result = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if pulse.elapsed() >= Duration::from_secs(1) {
            if let Err(error) = super::desk::guard() {
                let _ = kill_process_group(pid, Signal::KILL);
                let _ = child.kill();
                child.wait()?;
                return Err(error);
            }
            pulse = Instant::now();
        }
        if start.elapsed() > Duration::from_secs(35) || log.metadata()?.len() > 512 * 1024 {
            let _ = kill_process_group(pid, Signal::KILL);
            let _ = child.kill();
            child.wait()?;
            return Err("test exceeded time or output budget".into());
        }
        thread::sleep(Duration::from_millis(25));
    };
    let _ = kill_process_group(pid, Signal::KILL);
    if log.metadata()?.len() > 512 * 1024 {
        return Err("output limit exceeded".into());
    }
    use std::io::{Seek, SeekFrom};
    let mut log = log;
    log.seek(SeekFrom::Start(0))?;
    let mut data = Vec::new();
    log.take(512 * 1024).read_to_end(&mut data)?;
    let text = String::from_utf8_lossy(&data)
        .replace(&*work.to_string_lossy(), "<project>")
        .replace(&*tools.to_string_lossy(), "<toolchain>");
    Ok(Run {
        status: result.code(),
        ok: result.success(),
        log: text
            .chars()
            .filter(|c| !c.is_control() || matches!(c, '\n' | '\t'))
            .collect(),
    })
}
fn summarize(text: &str) -> String {
    let mut out = String::new();
    for line in text
        .lines()
        .filter(|line| !line.trim().is_empty() && !line.trim_start().starts_with("Compiling "))
    {
        if out.len() + line.len() > 5500 {
            break;
        }
        out.push_str(line);
        out.push('\n');
    }
    out
}

// Cargo's human "Running tests/name.rs" header is package-relative.
// The JSON artifact maps its transient executable to the root-relative source.
// Discard artifact messages before summarizing, and never use a binary path as a test ID.
fn rust_output(run: Run, files: &Files) -> Result<Run> {
    let mut targets = BTreeMap::new();
    let mut built = false;
    let mut log = String::new();
    for line in run.log.lines() {
        if !built
            && line.starts_with('{')
            && let Ok(value) = serde_json::from_str::<serde_json::Value>(line)
        {
            if value["reason"] == "compiler-artifact"
                && value["profile"]["test"] == true
                && let Some(binary) = value["executable"].as_str()
            {
                let name = value["target"]["src_path"]
                    .as_str()
                    .and_then(|s| s.strip_prefix("<project>/"))
                    .ok_or("foreign test target")?;
                let exe = binary
                    .strip_prefix("<project>/out/debug/deps/")
                    .ok_or("unexpected test location")?;
                if !files.contains_key(name)
                    || exe.contains('/')
                    || targets.insert(exe.to_owned(), name.to_owned()).is_some()
                {
                    return Err("ambiguous Cargo test executable".into());
                }
            }
            if value["reason"] == "build-finished" {
                built = true;
            }
            if value["reason"] == "compiler-message"
                && let Some(rendered) = value["message"]["rendered"].as_str()
            {
                log.push_str(rendered);
            }
            continue;
        }
        if let Some(heading) = line.trim_start().strip_prefix("Running ") {
            let (_, executable) = heading.rsplit_once(" (").ok_or("unknown Cargo target")?;
            let exe = executable
                .strip_suffix(')')
                .and_then(|p| p.rsplit('/').next())
                .ok_or("invalid Cargo target")?;
            let src = targets.remove(exe).ok_or("unidentified Cargo test")?;
            let kind = if heading.starts_with("unittests ") {
                "unittests "
            } else {
                ""
            };
            log.push_str(&format!("     Running {kind}{src}\n"));
        } else {
            log.push_str(line);
            log.push('\n');
        }
    }
    if run.ok && (!built || !targets.is_empty()) {
        return Err("unfinished Cargo suite".into());
    }
    Ok(Run {
        log,
        status: run.status,
        ok: run.ok,
    })
}
fn rust_result(r: Run) -> Result<Outcome> {
    let mut passed = 0u32;
    let mut failed = 0u32;
    for line in r
        .log
        .lines()
        .filter(|line| line.starts_with("test result: "))
    {
        let words: Vec<_> = line.split_whitespace().collect();
        if let [_, _, _, p, "passed;", f, "failed;", ..] = words.as_slice() {
            if !line.contains(" 0 ignored; 0 measured; 0 filtered out;") {
                return Err("incomplete Rust test suite".into());
            }
            passed = passed.checked_add(p.parse()?).ok_or("count overflow")?;
            failed = failed.checked_add(f.parse()?).ok_or("count overflow")?;
        }
    }
    if !r.ok && failed == 0 {
        return Err(format!(
            "cargo compilation or execution failed\n{}",
            summarize(&r.log)
        )
        .into());
    }
    if passed > 10000 || failed > 10000 || passed + failed == 0 || r.ok != (failed == 0) {
        return Err("no tests or inconsistent Rust results".into());
    }
    let mut cases = Vec::new();
    let mut target = "";
    for line in r.log.lines() {
        if let Some(name) = line.trim_start().strip_prefix("Running ") {
            target = name.split(" (").next().unwrap_or_default();
        } else if let Some((name, status)) = line
            .strip_prefix("test ")
            .and_then(|s| s.rsplit_once(" ... "))
            && matches!(status, "ok" | "FAILED")
        {
            cases.push((format!("{target}::{name}"), status == "ok"));
        }
    }
    if cases.len() != (passed + failed) as usize
        || cases.iter().any(|(name, _)| name.starts_with("::"))
    {
        return Err("incomplete Rust test inventory".into());
    }
    Ok(Outcome {
        cases,
        passed,
        failed,
        diagnostics: summarize(&r.log),
    })
}

pub fn verify(files: &Files, language: &str) -> Result<Outcome> {
    let dir = tempfile::Builder::new()
        .prefix("orange-source-")
        .tempdir_in("/private/tmp")?;
    let work = dir.path();
    materialize(work, files)?;
    if script_manifest(language).is_some() {
        return scripts::test(work, files, language);
    }
    if language == "rust" {
        let cargo = tool("ORANGE_CARGO", "cargo")?;
        registry::prepare(work, files)?;
        let run_result = run(
            work,
            &cargo,
            &[
                "test",
                "--workspace",
                "--offline",
                "--frozen",
                "--tests",
                "--no-fail-fast",
                "--message-format=json",
                "--",
                "--test-threads=1",
            ],
            true,
        )?;
        if read_tree(work, language)? != *files {
            return Err("test changed source snapshot".into());
        }
        let parsed = rust_result(rust_output(run_result, files)?);
        if let Err(e) = &parsed
            && e.to_string()
                .starts_with("cargo compilation or execution failed")
            && let Some(fault) = compiler::diagnose(work, &cargo, files)?
        {
            return Err(Box::new(fault));
        }
        return parsed;
    }
    let dart = tool("ORANGE_DART", "dart")?;
    let entries: Vec<_> = files
        .keys()
        .filter(|k| k.starts_with("test/") && k.ends_with("_test.dart"))
        .collect();
    if entries.is_empty() || entries.len() > 8 {
        return Err("expected 1–8 Dart test entrypoints".into());
    }
    let packages = run(
        work,
        &dart,
        &["pub", "get", "--offline", "--no-precompile"],
        false,
    )?;
    if !packages.ok {
        return Err(format!(
            "Dart dependencies unavailable\n{}",
            summarize(&packages.log)
        )
        .into());
    }
    dart::preflight(work, &dart, &entries, files)?;
    let mut result = Outcome {
        passed: 0,
        failed: 0,
        diagnostics: String::new(),
        cases: Vec::new(),
    };
    for name in entries {
        let r = run(work, &dart, &["--enable-asserts", name], false)?;
        result.cases.push((name.to_string(), r.ok));
        if r.ok {
            result.passed += 1;
        } else {
            result.failed += 1;
        }
        result.diagnostics.push_str(&format!(
            "{} {}\n{}",
            if r.ok { "PASS" } else { "FAIL" },
            name,
            r.log
        ));
        if read_tree(work, language)? != *files {
            return Err("test changed its source snapshot".into());
        }
    }
    result.diagnostics = summarize(&result.diagnostics);
    Ok(result)
}
fn tool(var: &str, default: &str) -> Result<PathBuf> {
    let configured = env::var_os(var);
    #[cfg(test)]
    let configured = configured
        .or_else(|| (default == "cargo").then(|| std::ffi::OsString::from(env!("CARGO"))));
    let p = PathBuf::from(
        configured.ok_or_else(|| format!("{var} must identify the installed {default} binary"))?,
    );
    let tool = p.canonicalize()?;
    if !p.is_absolute()
        || tool.file_name().and_then(|s| s.to_str()) != Some(default)
        || !tool.is_file()
    {
        return Err("invalid compiler selection".into());
    }
    Ok(tool)
}
