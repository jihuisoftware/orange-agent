//! Offline companion for trusted projects, including selected Flutter suites.
//! No listener, shell command input, repository hooks or implicit write approval.
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    env, fs,
    fs::{File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
};
#[path = "../../src/host/project_schema.rs"]
mod schema;
use schema as project_schema;
use schema::*;
mod changes;
// The offline companion links only the pure step and budget policy, never
// the desktop Runtime's storage or grant implementations.
mod coding;
mod desk;
#[path = "../../../../../../core/agent-runtime/src/engine/diagnosis.rs"]
#[allow(dead_code)]
mod diagnosis_policy;
mod git;
mod runner;
#[path = "../../src/host/project_wire.rs"]
mod wire;
mod workset;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
type Files = BTreeMap<String, String>;

fn read(path: &Path, limit: usize) -> Result<String> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 || meta.len() > limit as u64 {
        return Err("not a bounded, unlinked regular file".into());
    }
    let mut text = String::new();
    file.take(limit as u64 + 1).read_to_string(&mut text)?;
    if text.len() > limit || text.contains('\0') {
        return Err("invalid or oversized text".into());
    }
    Ok(text)
}
fn scan(
    root: &Path,
    relative: &str,
    lang: &str,
    out: &mut Files,
    budget: &mut usize,
) -> Result<()> {
    if relative.split('/').count() > 10 {
        return Err("directory depth limit".into());
    }
    let path = root.join(relative);
    let m = path.symlink_metadata()?;
    if m.is_symlink() || path.canonicalize()? != path {
        return Err("non-canonical source path".into());
    }
    if m.is_dir() {
        for row in fs::read_dir(path)? {
            *budget = budget.checked_sub(1).ok_or("too many entries")?;
            let name = row?.file_name().into_string().map_err(|_| "invalid name")?;
            scan(root, &format!("{relative}/{name}"), lang, out, budget)?;
        }
    } else {
        if !supported(relative, lang) || out.len() >= MAX_FILES {
            return Err(format!("unsupported source or entry count: {relative:?}").into());
        }
        out.insert(relative.into(), read(&path, FILE_LIMIT)?);
        if out.values().map(String::len).sum::<usize>() > TOTAL_LIMIT {
            return Err("source budget exceeded".into());
        }
    }
    Ok(())
}
fn read_tree(root: &Path, lang: &str) -> Result<Files> {
    let mut out = Files::new();
    let mut budget = 256;
    if let Some(manifest) = script_manifest(lang) {
        for path in [manifest, "src", "tests"] {
            scan(root, path, lang, &mut out, &mut budget)?;
        }
        if !out.keys().any(|k| script_source(k)) {
            return Err("missing source files".into());
        }
        if lang == "typescript"
            && serde_json::from_str::<serde_json::Value>(&out[manifest])?["type"] != "module"
        {
            return Err("expected a TypeScript ES module package".into());
        }
    } else if lang == "rust" {
        for path in ["Cargo.toml", "Cargo.lock"] {
            scan(root, path, lang, &mut out, &mut budget)?;
        }
        let mut layout = cargo_layout::Layout::parse(&out["Cargo.toml"])?;
        for group in layout.groups.clone() {
            let dir = root.join(&group);
            if dir.canonicalize()? != dir || !dir.is_dir() {
                return Err("invalid member directory".into());
            }
            let mut dirs = Vec::new();
            for row in fs::read_dir(&dir)? {
                budget = budget.checked_sub(1).ok_or("too many entries")?;
                let row = row?;
                if !row.file_type()?.is_dir() {
                    return Err("workspace globs must contain only member directories".into());
                }
                dirs.push(
                    row.file_name()
                        .into_string()
                        .map_err(|_| "invalid member directory")?,
                );
            }
            layout.expand(&group, dirs)?;
        }
        for prefix in &layout.packages {
            if !prefix.is_empty() {
                scan(
                    root,
                    &format!("{prefix}Cargo.toml"),
                    lang,
                    &mut out,
                    &mut budget,
                )?;
            }
            if root
                .join(format!("{prefix}build.rs"))
                .symlink_metadata()
                .is_ok()
            {
                return Err("project build.rs not supported".into());
            }
            for dir in ["src", "tests"] {
                let name = format!("{prefix}{dir}");
                if dir == "tests"
                    && root
                        .join(&name)
                        .symlink_metadata()
                        .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
                {
                    continue;
                }
                scan(root, &name, lang, &mut out, &mut budget)?;
            }
        }
        cargo_layout::validate(&layout, &out)?;
    } else {
        for path in ["pubspec.yaml", "lib", "test"] {
            scan(root, path, lang, &mut out, &mut budget)?;
        }
    }
    Ok(out)
}
fn hashes(files: &Files) -> BTreeMap<String, String> {
    files
        .iter()
        .map(|(name, body)| (name.clone(), digest(body)))
        .collect()
}
fn materialize(root: &Path, files: &Files) -> Result<()> {
    for (name, body) in files {
        let path = root.join(name);
        fs::create_dir_all(path.parent().ok_or("missing directory")?)?;
        File::create_new(path)?.write_all(body.as_bytes())?;
    }
    Ok(())
}

fn language(root: &Path) -> Result<&'static str> {
    match (
        root.join("Cargo.toml").try_exists()?,
        root.join("pubspec.yaml").try_exists()?,
    ) {
        (true, false) => Ok("rust"),
        (false, true) => Ok("dart"),
        (false, false) => match (
            root.join("pyproject.toml").try_exists()?,
            root.join("package.json").try_exists()?,
        ) {
            (true, false) => Ok("python"),
            (false, true) => Ok("typescript"),
            (false, false) if workset::desktop_layout(root) => Ok("dart"),
            _ => Err("select a supported package or Flutter desktop workspace".into()),
        },
        _ => Err("select one package with Cargo.toml or pubspec.yaml".into()),
    }
}

fn is_editable(name: &str, body: &str) -> bool {
    (script_source(name)
        || cargo_layout::source(name)
        || (name.starts_with("lib/") && name.ends_with(".dart")))
        && !name.ends_with("_test.dart")
        && !body.contains("#[test]")
        && !body.contains("cfg(test)")
        && !body.contains("assert!")
        && !body.contains("assert_eq!")
}

mod repair;
use repair::search;

fn main() {
    match execute() {
        Ok(true) => (),
        Ok(false) => std::process::exit(1),
        Err(e) => {
            eprintln!("orange-project: {e}");
            std::process::exit(2);
        }
    }
}
fn execute() -> Result<bool> {
    let args: Vec<_> = env::args().skip(1).collect();
    let [action, dir, rest @ ..] = args.as_slice() else {
        return Err(
            "usage: orange-project desk|check|check-set|patch-set|plan|code|create|apply|resume|rollback|status|retire PROJECT [DIGEST]"
                .into(),
        );
    };
    let root = Path::new(dir).canonicalize()?;
    if root.parent().is_none() || !root.is_dir() || Path::new(dir).is_symlink() {
        return Err("select a real project directory".into());
    }
    let lang = language(&root)?;
    if action == "desk" && rest.is_empty() {
        desk::serve(&root, lang)?;
        return Ok(true);
    }
    let state = changes::State::open(&root)?;
    let report = match (action.as_str(), rest) {
        ("check-set", tests) if lang == "dart" => workset::check(&root, tests)?,
        ("patch-set", tests) if lang == "dart" => {
            let mut data = Vec::new();
            std::io::stdin()
                .take(24 * 1024 + 1)
                .read_to_end(&mut data)?;
            if data.len() > 24 * 1024 {
                return Err("patch input limit".into());
            }
            workset::propose(&root, &state, tests, serde_json::from_slice(&data)?)?
        }
        ("status", []) => {
            state.status(&root)?;
            return Ok(true);
        }
        ("retire", [id]) => {
            state.retire(&root, id)?;
            println!("Local review and rollback data retired. Source unchanged.");
            return Ok(true);
        }
        ("apply", [id]) => state.publish(&root, lang, id, changes::Action::Apply)?,
        ("resume", [id]) => state.publish(&root, lang, id, changes::Action::Resume)?,
        ("rollback", [id]) => state.publish(&root, lang, id, changes::Action::Rollback)?,
        ("check" | "plan" | "code" | "create", []) => {
            let mut request = coding::create::Request::new();
            let goal = if action == "create" {
                let (input, req) = coding::create::input()?;
                request = req;
                Some(input)
            } else if action == "code" {
                Some(coding::read_goal()?)
            } else {
                None
            };
            preview(&root, lang, &state, action, goal, request)?
        }
        _ => return Err("invalid command or missing explicit digest".into()),
    };
    if !report.valid() {
        return Err("inconsistent report; no export".into());
    }
    if hashes(&workset::current(&root, &report)?) != report.files {
        return Err("project changed during verification; discard report".into());
    }
    println!(
        "{} {}    passed={} failed={} trials={}",
        report.language,
        report.phase,
        report.baseline.passed,
        report.baseline.failed,
        report.attempts
    );
    if report.compilation_blocked() {
        println!("baseline compilation blocked; no tests ran");
    }
    if report.version == scope::VERSION {
        println!("scope digest: {}", scope::snapshot(&report.files));
        for path in report.files.keys().filter(|p| scope::editable(p)) {
            println!("{}  {path}", digest(path));
        }
    }
    coding::describe(&report);
    println!("{}", report.baseline.diagnostics);
    if !report.diff.is_empty() {
        println!("{}", report.diff);
    }
    if let Some(after) = &report.verified {
        if report.phase == "reverted" && after.passed + after.failed == 0 {
            println!("rollback restored the original compilation error");
        } else {
            println!("recheck passed={} failed={}", after.passed, after.failed);
        }
    }
    if let Some(id) = &report.receipt {
        println!(
            "{} digest: {id}",
            if report.phase == "proposed" {
                "apply"
            } else {
                "rollback"
            }
        );
    }
    if env::var_os("ORANGE_EXPORT_REPORT").is_some_and(|s| s == "1") {
        let dest = root.join(REPORT);
        if dest.try_exists()? {
            let old: Report = serde_json::from_str(&read(&dest, 256 * 1024)?)?;
            if !old.valid() {
                return Err("unrecognized existing report".into());
            }
        }
        changes::save(&dest, &report)?;
    }
    Ok(report.phase == "reverted"
        || report
            .verified
            .as_ref()
            .unwrap_or(&report.baseline)
            .success())
}

fn preview(
    root: &Path,
    lang: &str,
    state: &changes::State,
    action: &str,
    goal: Option<String>,
    mut request: coding::create::Request,
) -> Result<Report> {
    let initial = read_tree(root, lang)?;
    desk::before_test(&initial)?;
    let (baseline, issues) = runner::compiler::inspect(&initial, lang)?;
    let blocked = !issues.is_empty();
    if script_manifest(lang).is_some() && goal.is_some() {
        return Err("unsupported script operation".into());
    }
    let blocked_version = if lang == "dart" { 5 } else { 3 };
    let mut report = Report {
        scoped_suite: if script_manifest(lang).is_some() && !blocked {
            Some(coding::suite(&baseline)?)
        } else {
            None
        },
        version: if script_manifest(lang).is_some() && blocked {
            BUILD_REPORT
        } else if script_manifest(lang).is_some() {
            SCRIPT_REPORT
        } else if blocked {
            blocked_version
        } else {
            1
        },
        coding: None,
        phase: "checked".into(),
        language: lang.into(),
        files: hashes(&initial),
        baseline,
        attempts: 0,
        verified: None,
        diff: String::new(),
        receipt: None,
    };
    if let Some(goal) = goal {
        desk::compare_suite(&report.baseline)?;
        if report.baseline.success() {
            return Err("provide failing acceptance tests for the requested change first".into());
        }
        if request.is_empty() && lang == "rust" && blocked {
            request = coding::create::inferred(&initial, &issues);
        }
        if request.is_empty() && lang == "dart" && blocked {
            request = coding::infer_dart(&initial, &issues);
        }
        if !request.is_empty() {
            let (candidate, trace, out) =
                coding::create::solve(root, &initial, lang, &report.baseline, goal, request)?;
            report.version = if blocked && lang == "dart" { 5 } else { 4 };
            report.attempts = trace.steps.len() as u32;
            report.coding = Some(trace);
            report.verified = Some(out);
            state.propose(root, &initial, &candidate, &mut report)?;
        } else {
            let (candidate, trace, verified) =
                coding::solve(root, &initial, lang, &report.baseline, goal, issues)?;
            report.version = if blocked { blocked_version } else { 2 };
            report.attempts = trace.steps.len() as u32;
            report.coding = Some(trace);
            if let Some(v) = verified {
                report.verified = Some(v);
                state.propose(root, &initial, &candidate, &mut report)?;
            } else {
                report.phase = "unresolved".into();
            }
        }
    } else if action == "plan" && blocked {
        return Err(format!(
            "{}Use code with a requirement to repair a compiler error",
            report.baseline.diagnostics
        )
        .into());
    } else if action == "plan" && !report.baseline.success() {
        let (candidate, count, outcome) = search(&initial, lang, &report.baseline)?;
        report.attempts = count;
        if let Some(validated) = outcome {
            report.verified = Some(validated);
            state.propose(root, &initial, &candidate, &mut report)?;
        } else {
            report.phase = "unresolved".into();
        }
    }
    Ok(report)
}
