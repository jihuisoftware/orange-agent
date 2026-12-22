//! The CLI snapshot and the read-only desktop verifier use the same workspace
//! boundaries. Cargo remains the resolver and checks the frozen dependency graph.
use std::collections::{BTreeMap, BTreeSet};
use toml::{Table, Value};

type Check<T> = Result<T, &'static str>;
const REGISTRY: &str = "registry+https://github.com/rust-lang/crates.io-index";
const MAX_PACKAGES: usize = 16;

fn component(s: &str) -> bool {
    !s.is_empty()
        && !s.starts_with('.')
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}
fn member_path(path: &str) -> bool {
    !path.is_empty()
        && path.len() <= 120
        && path.split('/').count() <= 5
        && path.split('/').all(|s| {
            component(s)
                && !matches!(
                    s,
                    "src" | "tests" | "target" | "out" | "cargo" | "vendor" | "pubcache"
                )
        })
}
pub fn relative(path: &str) -> Option<&str> {
    if matches!(path, "Cargo.toml" | "Cargo.lock") {
        return Some(path);
    }
    let mut rest = path;
    loop {
        if rest.starts_with("src/") || rest.starts_with("tests/") || rest == "Cargo.toml" {
            return Some(rest);
        }
        let (head, next) = rest.split_once('/')?;
        if !member_path(head) {
            return None;
        }
        rest = next;
    }
}
pub fn source(path: &str) -> bool {
    relative(path).is_some_and(|s| s.starts_with("src/") && s.ends_with(".rs"))
}

pub struct Layout {
    pub packages: BTreeSet<String>,
    pub groups: BTreeSet<String>,
}
impl Layout {
    pub fn parse(root: &str) -> Check<Self> {
        let table = root
            .parse::<Table>()
            .map_err(|_| "invalid root Cargo.toml")?;
        let mut layout = Layout {
            packages: BTreeSet::new(),
            groups: BTreeSet::new(),
        };
        if table.contains_key("package") {
            layout.packages.insert(String::new());
        }
        if let Some(ws) = table.get("workspace") {
            let ws = ws.as_table().ok_or("invalid workspace")?;
            if ws.contains_key("exclude") {
                return Err("workspace excludes are not supported");
            }
            if let Some(members) = ws.get("members") {
                for v in members.as_array().ok_or("invalid members")? {
                    let s = v.as_str().ok_or("invalid member")?;
                    if s == "." && table.contains_key("package") {
                        continue;
                    }
                    if let Some(prefix) = s.strip_suffix("/*") {
                        if !member_path(prefix)
                            || !layout.groups.insert(prefix.into())
                            || layout.groups.len() > MAX_PACKAGES
                        {
                            return Err("unsupported workspace glob");
                        }
                    } else {
                        layout.add(s)?;
                    }
                }
            }
        }
        if layout.packages.is_empty() && layout.groups.is_empty() {
            return Err("empty Cargo workspace");
        }
        Ok(layout)
    }
    fn add(&mut self, path: &str) -> Check<()> {
        if !member_path(path)
            || self
                .packages
                .iter()
                .any(|k| k.trim_end_matches('/').eq_ignore_ascii_case(path))
            || self.packages.len() >= MAX_PACKAGES
        {
            return Err("invalid, duplicate or excess workspace member");
        }
        self.packages.insert(format!("{path}/"));
        Ok(())
    }
    pub fn expand(&mut self, prefix: &str, children: Vec<String>) -> Check<()> {
        if !self.groups.remove(prefix) || children.is_empty() {
            return Err("empty member group");
        }
        for child in children {
            if !component(&child) {
                return Err("invalid member directory");
            }
            self.add(&format!("{prefix}/{child}"))?;
        }
        Ok(())
    }
}

#[derive(Debug)]
pub struct Archive {
    pub name: String,
    pub checksum: String,
}
fn dependency(prefix: &str, dep: &Value, packages: &BTreeSet<String>) -> Check<()> {
    if let Some(t) = dep.as_table() {
        if ["git", "registry", "registry-index", "artifact"]
            .iter()
            .any(|k| t.contains_key(*k))
        {
            return Err("only workspace paths and locked crates.io packages are supported");
        }
        if let Some(p) = t.get("path") {
            let mut stack: Vec<_> = prefix.split_terminator('/').collect();
            for part in p.as_str().ok_or("invalid dependency path")?.split('/') {
                match part {
                    "." => (),
                    ".." => {
                        stack.pop().ok_or("dependency outside project")?;
                    }
                    s if component(s) => stack.push(s),
                    _ => return Err("invalid dependency path"),
                }
            }
            let dest = stack.iter().map(|s| format!("{s}/")).collect::<String>();
            if !packages.contains(&dest) {
                return Err("dependency must be an explicit workspace member");
            }
        }
    }
    Ok(())
}
fn check_dependencies(prefix: &str, t: &Table, packages: &BTreeSet<String>) -> Check<()> {
    for key in [
        "dependencies",
        "dev-dependencies",
        "dev_dependencies",
        "build-dependencies",
        "build_dependencies",
    ] {
        if let Some(values) = t.get(key) {
            for v in values.as_table().ok_or("invalid dependencies")?.values() {
                dependency(prefix, v, packages)?;
            }
        }
    }
    Ok(())
}

pub fn validate(layout: &Layout, files: &BTreeMap<String, String>) -> Check<Vec<Archive>> {
    if !layout.groups.is_empty() {
        return Err("unexpanded member group");
    }
    let mut names = BTreeSet::new();
    for prefix in layout
        .packages
        .iter()
        .map(String::as_str)
        .chain(std::iter::once("").filter(|_| !layout.packages.contains("")))
    {
        let manifest = files
            .get(&format!("{prefix}Cargo.toml"))
            .ok_or("member manifest missing")?;
        let t = manifest
            .parse::<Table>()
            .map_err(|_| "invalid member Cargo.toml")?;
        if t.contains_key("patch")
            || t.contains_key("replace")
            || t.contains_key("include")
            || (!prefix.is_empty() && t.contains_key("workspace"))
        {
            return Err("unsupported dependency override or nested workspace");
        }
        if let Some(ws) = t.get("workspace").and_then(Value::as_table) {
            check_dependencies("", ws, &layout.packages)?;
        }
        check_dependencies(prefix, &t, &layout.packages)?;
        if let Some(targets) = t.get("target") {
            for target in targets.as_table().ok_or("invalid target")?.values() {
                check_dependencies(
                    prefix,
                    target.as_table().ok_or("invalid target dependencies")?,
                    &layout.packages,
                )?;
            }
        }
        if !layout.packages.contains(prefix) {
            continue;
        }
        let package = t
            .get("package")
            .and_then(Value::as_table)
            .ok_or("missing package")?;
        let name = package
            .get("name")
            .and_then(Value::as_str)
            .ok_or("missing package name")?;
        if !component(name) || !names.insert(name.to_owned()) {
            return Err("duplicate or invalid package name");
        }
        if package.contains_key("workspace")
            || package
                .get("autotests")
                .is_some_and(|v| v.as_bool() != Some(true))
            || package
                .get("build")
                .is_some_and(|v| v.as_bool() != Some(false))
            || package
                .get("autolib")
                .is_some_and(|v| v.as_bool() == Some(false))
            || ["bin", "bench", "example", "test"]
                .iter()
                .any(|k| t.contains_key(*k))
        {
            return Err("unsupported custom target, workspace redirect or build script");
        }
        if let Some(lib) = t.get("lib").and_then(Value::as_table)
            && (lib
                .get("path")
                .is_some_and(|p| p.as_str() != Some("src/lib.rs"))
                || lib.get("test").is_some_and(|v| v.as_bool() != Some(true))
                || lib
                    .get("harness")
                    .is_some_and(|v| v.as_bool() != Some(true))
                || lib.contains_key("proc-macro")
                || lib.contains_key("proc_macro")
                || lib.contains_key("crate-type"))
        {
            return Err("unsupported library or test harness");
        }
        let lib = files.contains_key(&format!("{prefix}src/lib.rs"));
        let app = files.contains_key(&format!("{prefix}src/main.rs"));
        if (!lib && !app)
            || (!lib && t.contains_key("lib"))
            || package
                .get("autobins")
                .is_some_and(|v| v.as_bool() != Some(true))
            || files
                .keys()
                .any(|p| p.starts_with(&format!("{prefix}src/bin/")))
        {
            return Err("expected a default library or executable without extra binary targets");
        }
    }
    let (local, crates) = locked(files.get("Cargo.lock").ok_or("Cargo.lock required")?)?;
    if local != names {
        return Err("Cargo.lock does not cover exactly the workspace packages");
    }
    Ok(crates)
}
pub fn locked(body: &str) -> Check<(BTreeSet<String>, Vec<Archive>)> {
    let lock = body.parse::<Table>().map_err(|_| "invalid Cargo.lock")?;
    let mut crates = Vec::new();
    let mut local = BTreeSet::new();
    for package in lock
        .get("package")
        .and_then(Value::as_array)
        .ok_or("empty lockfile")?
    {
        let name = package
            .get("name")
            .and_then(Value::as_str)
            .ok_or("missing locked package")?;
        let version = package
            .get("version")
            .and_then(Value::as_str)
            .ok_or("missing locked version")?;
        if !component(name)
            || !version
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".+-".contains(&b))
            || version.is_empty()
        {
            return Err("unsafe package identifier");
        }
        match package.get("source") {
            None => {
                if !local.insert(name.to_string()) {
                    return Err("ambiguous local dependency");
                }
            }
            Some(s) if s.as_str() == Some(REGISTRY) => {
                let checksum = package
                    .get("checksum")
                    .and_then(Value::as_str)
                    .ok_or("missing registry checksum")?;
                if checksum.len() != 64
                    || !checksum
                        .bytes()
                        .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
                    || crates.len() >= 64
                {
                    return Err("unverified or excessive registry dependencies");
                }
                crates.push(Archive {
                    name: format!("{name}-{version}"),
                    checksum: checksum.into(),
                });
            }
            _ => return Err("unsupported lock source"),
        }
    }
    let mut verified = BTreeMap::new();
    for dep in &crates {
        if verified
            .insert(dep.name.to_ascii_lowercase(), &dep.checksum)
            .is_some()
        {
            return Err("duplicate locked archive");
        }
    }
    Ok((local, crates))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn frozen_library_binary_and_mixed_packages() {
        let root = "[package]\nname='app'\nversion='1.0.0'\n";
        let layout = Layout::parse(root).expect("root");
        let mut files = BTreeMap::from([
            ("Cargo.toml".to_owned(), root.to_owned()),
            (
                "Cargo.lock".to_owned(),
                "version=4\n[[package]]\nname='app'\nversion='1.0.0'".to_owned(),
            ),
        ]);
        assert!(validate(&layout, &files).is_err());
        files.insert("src/main.rs".into(), "fn main() {}".into());
        assert!(validate(&layout, &files).is_ok());
        files.insert("src/lib.rs".into(), "pub fn value() {}".into());
        assert!(validate(&layout, &files).is_ok());
        for extra in [
            "autobins=false",
            "[[bin]]\npath='../other.rs'",
            "build='script.rs'",
        ] {
            files.insert("Cargo.toml".into(), format!("{root}{extra}"));
            assert!(validate(&layout, &files).is_err());
        }
        files.insert("Cargo.toml".into(), root.into());
        files.insert("src/bin/extra.rs".into(), "fn main(){}".into());
        assert!(validate(&layout, &files).is_err());
    }
    #[test]
    fn reject_aliases_globs_and_escapes() {
        for name in [
            "../nested",
            "nested/../crate",
            "src/extra",
            "tests/sample",
            "target",
            "/absolute",
            "**",
            "a/*/b",
            "a//b",
            ".cargo",
            "out",
            "src",
        ] {
            assert!(
                Layout::parse(&format!("[workspace]\nmembers=['{name}']")).is_err(),
                "{name}"
            );
        }
        let mut l = Layout::parse("[workspace]\nmembers=['crates/*']").expect("glob");
        l.expand("crates", vec!["one".into(), "two".into()])
            .expect("members");
        assert!(l.add("Crates/One").is_err());
        for p in [
            "crates/one/tests/src/fake.rs",
            "crates/one/Cargo.toml",
            "tests/a.rs",
            "src.txt",
        ] {
            assert!(!source(p));
        }
        assert!(source("crates/one/src/helpers.rs"));
        for path in [
            "../../../secret",
            "/Users/me",
            "../omitted",
            "file://untrusted",
            "../../.cargo",
        ] {
            let v = Value::Table(Table::from_iter([(
                "path".to_owned(),
                Value::String(path.into()),
            )]));
            assert!(dependency("crates/two/", &v, &l.packages).is_err());
        }
        let v = Value::Table(Table::from_iter([(
            "path".to_owned(),
            Value::String("../one".into()),
        )]));
        assert!(dependency("crates/two/", &v, &l.packages).is_ok());
    }

    #[test]
    fn registry_requires_one_verified_archive_per_version() {
        let text = format!(
            "[[package]]\nname='itoa'\nversion='1.0.18'\nsource='{REGISTRY}'\nchecksum='{}'\n",
            "a".repeat(64)
        );
        assert_eq!(locked(&text).expect("archive").1.len(), 1);
        for bad in [
            text.repeat(2),
            text.replace(REGISTRY, "git+ssh://example"),
            text.replace(&"a".repeat(64), "unknown"),
            text.replace("itoa", "../itoa"),
        ] {
            assert!(locked(&bad).is_err());
        }
    }
}
