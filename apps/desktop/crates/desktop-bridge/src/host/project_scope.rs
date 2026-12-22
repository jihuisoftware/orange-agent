//! Shared policy for a bounded, dependency-closed set inside an arbitrary-size checkout.
//! Paths are physical repository paths, never aliases in an extracted demo.
use std::collections::{BTreeMap, BTreeSet, VecDeque};

pub const VERSION: u8 = 6;
pub const MAX_TESTS: usize = 8;
// Only dependency reads may exceed the legacy limit. A writable source
// and every replacement must still fit the approval journal.
pub const INPUT_COUNT: usize = 384;
pub const INPUT_BYTES: usize = 12 * 1024 * 1024;
pub const INPUT_FILE: usize = 2 * 1024 * 1024;

#[derive(serde::Serialize, serde::Deserialize, Debug, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Patch {
    pub snapshot: String,
    pub edits: Vec<Replacement>,
}
#[derive(serde::Serialize, serde::Deserialize, Debug, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Replacement {
    pub key: String,
    pub before: String,
    pub after: String,
}
pub fn snapshot(files: &BTreeMap<String, String>) -> String {
    super::digest(serde_json::to_vec(files).expect("ordered string map"))
}
pub fn replace(
    files: &BTreeMap<String, String>,
    patch: &Patch,
) -> Option<BTreeMap<String, String>> {
    let mut next = files.clone();
    if !(1..=MAX_EDITS).contains(&patch.edits.len()) {
        return None;
    }
    let keys: BTreeMap<_, _> = files
        .keys()
        .filter(|name| editable(name))
        .map(|name| (super::digest(name), name))
        .collect();
    let mut touched = BTreeSet::new();
    for edit in &patch.edits {
        let name = *keys.get(&edit.key)?;
        let old = files.get(name)?;
        if old.len() > super::FILE_LIMIT
            || !touched.insert(name)
            || edit.before.trim().is_empty()
            || edit.before == edit.after
            || edit.before.len() + edit.after.len() > 8192
            || edit.after.contains('\0')
        {
            return None;
        }
        let at = old.find(&edit.before)?;
        if old.rfind(&edit.before) != Some(at) {
            return None;
        }
        let new = old.replacen(&edit.before, &edit.after, 1);
        if new.len() > super::FILE_LIMIT || directives(&new) != directives(old) {
            return None;
        }
        next.insert(name.clone(), new);
    }
    (next.values().map(String::len).sum::<usize>() <= INPUT_BYTES).then_some(next)
}
pub const MAX_EDITS: usize = 8;

fn valid(path: &str) -> bool {
    path.len() <= 220
        && path.split('/').all(|s| {
            !s.is_empty()
                && !s.starts_with('.')
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        })
}

pub fn package(path: &str) -> Option<&str> {
    if !valid(path) {
        return None;
    }
    if path.starts_with("test/")
        || path.starts_with("lib/")
        || matches!(path, "pubspec.yaml" | "pubspec.lock")
    {
        return Some("");
    }
    let mut parts = path.split('/');
    if !matches!(parts.next()?, "apps" | "packages") {
        return None;
    }
    let name = parts.next()?;
    parts.next()?;
    Some(&path[..path.split('/').next()?.len() + name.len() + 2])
}
pub fn source(path: &str) -> bool {
    package(path).is_some_and(|p| path[p.len()..].starts_with("lib/") && path.ends_with(".dart"))
}
pub fn editable(path: &str) -> bool {
    source(path)
        && !path.ends_with("_test.dart")
        && !path.ends_with(".g.dart")
        && !path.ends_with(".freezed.dart")
        && !path.contains("frb_generated")
        && !path.contains("/src/rust/")
        && !path.contains("/generated/")
}
pub fn test(path: &str) -> bool {
    package(path)
        .is_some_and(|p| path[p.len()..].starts_with("test/") && path.ends_with("_test.dart"))
}
pub fn supported(path: &str) -> bool {
    package(path).is_some_and(|p| {
        matches!(&path[p.len()..], "pubspec.yaml" | "pubspec.lock")
            || (path.ends_with(".dart") && (path[p.len()..].starts_with("test/") || source(path)))
    })
}

pub fn prefix<'a>(files: impl Iterator<Item = &'a String>) -> Option<&'a str> {
    let mut prefix = None;
    let mut tests = 0;
    let (mut yaml, mut lock, mut any) = (false, false, false);
    for file in files {
        let p = package(file)?;
        if !supported(file) || prefix.is_some_and(|v| v != p) {
            return None;
        }
        prefix = Some(p);
        tests += usize::from(test(file));
        any |= source(file);
        yaml |= &file[p.len()..] == "pubspec.yaml";
        lock |= &file[p.len()..] == "pubspec.lock";
    }
    if !yaml || !lock || !any || !(1..=MAX_TESTS).contains(&tests) {
        return None;
    }
    prefix
}

fn resolve(path: &str, package_name: &str, uri: &str) -> Option<String> {
    let root = package(path)?;
    if let Some(other) = uri.strip_prefix("package:") {
        let (name, file) = other.split_once('/')?;
        if name != package_name || !valid(file) {
            return None;
        }
        return Some(format!("{root}lib/{file}"));
    }
    let mut segments: Vec<_> = path[root.len()..].split('/').collect();
    segments.pop();
    for s in uri.split('/') {
        match s {
            ".." => {
                segments.pop()?;
            }
            "." => continue,
            _ if valid(s) => segments.push(s),
            _ => return None,
        }
    }
    let dest = format!("{root}{}", segments.join("/"));
    (supported(&dest) && dest.ends_with(".dart")).then_some(dest)
}

// This is an input collector, not a trust boundary. The isolated compiler
// sees only the resulting files and the fixed SDK/dependency allowlist.
pub fn directives(text: &str) -> Vec<&str> {
    let mut pending = false;
    let mut lines = Vec::new();
    for line in text.lines().map(str::trim) {
        if pending
            || ["import ", "export ", "part ", "library "]
                .iter()
                .any(|p| line.starts_with(p))
        {
            lines.push(line);
            pending = !line.contains(';');
        }
    }
    lines
}
pub fn imports(path: &str, text: &str, name: &str) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    for line in directives(text) {
        if line.starts_with("part of ") {
            continue;
        }
        let mut rest = line;
        while let Some(i) = rest.find(['\'', '"']) {
            let delim = rest.as_bytes()[i] as char;
            let Some((uri, tail)) = rest[i + 1..].split_once(delim) else {
                break;
            };
            if let Some(dest) = resolve(path, name, uri) {
                out.insert(dest);
            }
            rest = tail;
        }
    }
    out
}

pub fn app_name(yaml: &str) -> Option<&str> {
    let mut names = yaml
        .lines()
        .filter_map(|s| s.strip_prefix("name:"))
        .map(str::trim);
    let name = names.next()?;
    (names.next().is_none()
        && !name.is_empty()
        && name.len() <= 80
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_'))
    .then_some(name)
}

pub fn collect<E>(
    tests: &[String],
    mut read: impl FnMut(&str) -> Result<String, E>,
    invalid: impl Fn() -> E,
) -> Result<BTreeMap<String, String>, E> {
    if !(1..=MAX_TESTS).contains(&tests.len()) || !tests.iter().all(|s| test(s)) {
        return Err(invalid());
    }
    if tests.iter().collect::<BTreeSet<_>>().len() != tests.len() {
        return Err(invalid());
    }
    let root = package(&tests[0]).ok_or_else(&invalid)?;
    if tests.iter().any(|p| package(p) != Some(root)) {
        return Err(invalid());
    }
    let mut result = BTreeMap::new();
    let mut remaining = INPUT_BYTES;
    let mut queue = VecDeque::from([format!("{root}pubspec.yaml"), format!("{root}pubspec.lock")]);
    queue.extend(tests.iter().cloned());
    let mut name = String::new();
    while let Some(path) = queue.pop_front() {
        if result.contains_key(&path) {
            continue;
        }
        if result.len() >= INPUT_COUNT || !supported(&path) || package(&path) != Some(root) {
            return Err(invalid());
        }
        let text = read(&path)?;
        if text.len() > INPUT_FILE || text.contains('\0') {
            return Err(invalid());
        }
        remaining = remaining.checked_sub(text.len()).ok_or_else(&invalid)?;
        if path.ends_with("pubspec.yaml") {
            name = app_name(&text).ok_or_else(&invalid)?.to_owned();
        }
        if path.ends_with(".dart") {
            for dep in imports(&path, &text, &name) {
                if test(&dep) && !tests.contains(&dep) {
                    return Err(invalid());
                }
                if !queue.contains(&dep) && !result.contains_key(&dep) {
                    queue.push_back(dep);
                }
                if queue.len() > INPUT_COUNT {
                    return Err(invalid());
                }
            }
        }
        result.insert(path, text);
    }
    if prefix(result.keys()).is_none() {
        return Err(invalid());
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn closes_only_local_inputs() {
        let files = collect(
            &["apps/app/test/example_test.dart".into()],
            |p| {
                Ok(match p {
                    "apps/app/pubspec.yaml" => "name: sample",
                    "apps/app/pubspec.lock" => "lock",
                    "apps/app/test/example_test.dart" => {
                        "import 'package:sample/foo.dart';\nimport 'dart:math';"
                    }
                    "apps/app/lib/foo.dart" => "export 'sub/bar.dart';",
                    "apps/app/lib/sub/bar.dart" => "import '../foo.dart';",
                    _ => return Err(()),
                }
                .to_string())
            },
            || (),
        )
        .unwrap();
        assert_eq!(files.len(), 5);
        assert_eq!(prefix(files.keys()), Some("apps/app/"));
        for p in [
            "apps/.x/lib/a.dart",
            "lib/../lib/a.dart",
            "lib/generated/a.dart",
            "lib/src/rust/api/host.dart",
            "test/foo_test.dart",
            "apps/app/lib/a.g.dart",
            "apps/app/lib/foo_test.dart",
            "/lib/x.dart",
        ] {
            assert!(!editable(p), "{p}");
        }
        assert_eq!(
            resolve(
                "apps/app/test/a_test.dart",
                "sample",
                "../../evil/lib/a.dart"
            ),
            None
        );
    }
}
