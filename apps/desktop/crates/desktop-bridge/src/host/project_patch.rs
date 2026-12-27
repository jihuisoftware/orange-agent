//! Both peers reconstruct the requested patch independently from the checked
//! sources. All coordinates refer to the original text, never to a prior edit.
use super::{scope, *};

type Sources = BTreeMap<String, String>;

pub fn eligible(language: &str, path: &str) -> bool {
    if !supported(path, language)
        || path.split('/').any(|p| {
            matches!(
                p,
                "generated" | "vendor" | "tests" | "test" | "__tests__" | "fixtures"
            )
        })
        || path.ends_with(".d.ts")
        || path.ends_with("_test.py")
        || path.ends_with("_test.rs")
    {
        return false;
    }
    match language {
        "python" | "typescript" => script_source(path),
        "rust" => cargo_layout::source(path),
        "dart" => scope::editable(path),
        _ => false,
    }
}

// Preserve declaration and dependency lines that could change how tests
// are discovered. This check supplements, never replaces, runner isolation
// and an exact comparison of the original test identities.
fn protected<'a>(language: &str, body: &'a str) -> Vec<&'a str> {
    body.lines()
        .filter(|line| {
            let s = line.trim_start();
            let tokens = s
                .split(|c: char| !(c.is_alphanumeric() || c == '_'))
                .filter(|s| !s.is_empty());
            match language {
                "rust" => {
                    s.starts_with('#')
                        || tokens.clone().any(|w| {
                            matches!(
                                w,
                                "mod"
                                    | "use"
                                    | "extern"
                                    | "include"
                                    | "include_bytes"
                                    | "include_str"
                                    | "unsafe"
                                    | "cfg"
                                    | "test"
                                    | "macro_rules"
                                    | "assert"
                                    | "assert_eq"
                                    | "assert_ne"
                            )
                        })
                }
                "python" => {
                    s.starts_with('@')
                        || tokens.clone().any(|w| {
                            matches!(
                                w,
                                "import" | "__import__" | "assert" | "unittest" | "pytest"
                            )
                        })
                        || s.starts_with("def test_")
                        || s.starts_with("async def test_")
                }
                "typescript" => {
                    s.starts_with("export {")
                        || s.starts_with("export *")
                        || tokens.clone().any(|w| {
                            matches!(
                                w,
                                "from"
                                    | "require"
                                    | "import"
                                    | "describe"
                                    | "test"
                                    | "it"
                                    | "assert"
                                    | "expect"
                            )
                        })
                }
                "dart" => tokens.clone().any(|w| {
                    matches!(
                        w,
                        "import"
                            | "export"
                            | "library"
                            | "part"
                            | "test"
                            | "testWidgets"
                            | "assert"
                            | "expect"
                    )
                }),
                _ => true,
            }
        })
        .collect()
}

pub fn allowed(language: &str, path: &str, old: &str, new: &str) -> bool {
    eligible(language, path)
        && !new.trim().is_empty()
        && new != old
        && new.len() <= FILE_LIMIT
        && !new.contains('\0')
        && protected(language, old) == protected(language, new)
}

pub fn replace(inputs: &Sources, language: &str, items: &[scope::Replacement]) -> Option<Sources> {
    if !(1..=scope::MAX_EDITS).contains(&items.len()) {
        return None;
    }
    let mut ranges = BTreeMap::<&String, Vec<(usize, usize, &str)>>::new();
    let keys: BTreeMap<_, _> = inputs
        .keys()
        .filter(|p| eligible(language, p))
        .map(|p| (digest(p), p))
        .collect();
    let mut budget = 16_000usize;
    for item in items {
        let path = *keys.get(&item.key)?;
        let source = inputs.get(path)?;
        let size = item.before.len() + item.after.len();
        budget = budget.checked_sub(size)?;
        if size > 8192
            || item.before.trim().is_empty()
            || item.before == item.after
            || item.after.contains('\0')
        {
            return None;
        }
        let start = source.find(&item.before)?;
        if source.rfind(&item.before) != Some(start) {
            return None;
        }
        ranges
            .entry(path)
            .or_default()
            .push((start, start + item.before.len(), &item.after));
    }
    let mut next = inputs.clone();
    for (path, mut changes) in ranges {
        changes.sort_unstable();
        let original = &inputs[path];
        let mut boundary = original.len();
        let body = next.get_mut(path)?;
        for (start, end, value) in changes.into_iter().rev() {
            if end > boundary {
                return None;
            }
            body.replace_range(start..end, value);
            boundary = start;
        }
        if !allowed(language, path, original, body) {
            return None;
        }
    }
    (next.values().map(String::len).sum::<usize>() <= TOTAL_LIMIT).then_some(next)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn replacements_are_original_disjoint_and_only_touch_production_inputs() {
        let src = "src/price.py";
        let test = "tests/test_price.py";
        let original = "from tax import rate\ndef price(n):\n    subtotal = n * 10\n    return subtotal - rate\n";
        let files = Sources::from([
            (src.into(), original.into()),
            (test.into(), "assert price(1)==9".into()),
        ]);
        let edit = |path: &str, b: &str, a: &str| scope::Replacement {
            key: digest(path),
            before: b.into(),
            after: a.into(),
        };
        let patch = |args: &[scope::Replacement]| replace(&files, "python", args);
        let updated = patch(&[edit(src, "10", "1000"), edit(src, "- rate", "+ rate")]).unwrap();
        assert!(updated[src].contains("n * 1000\n    return subtotal + rate"));
        assert!(patch(&[edit(src, "subtotal", "value")]).is_none());
        assert!(patch(&[edit(src, "10", "5"), edit(src, "n * 10", "7")]).is_none());
        assert!(patch(&[edit(src, "tax", "another")]).is_none());
        assert!(patch(&[edit(test, "9", "10")]).is_none());
        assert!(patch(&[edit(src, "10", "1000"), edit(src, "1000", "20")]).is_none());
        assert_eq!(files[src], original);
    }
}
