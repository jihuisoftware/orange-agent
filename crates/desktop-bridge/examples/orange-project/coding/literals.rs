//! If the model repeats a function verbatim, try a single integer token
//! actually observed in a calling test. Never rewrite a string or a comment.
use super::*;
use std::ops::Range;
use syn::visit::Visit;

#[derive(Default)]
struct Integers(Vec<(Range<usize>, u64)>);
impl<'ast> Visit<'ast> for Integers {
    fn visit_lit_int(&mut self, num: &syn::LitInt) {
        if self.0.len() < 24
            && num.suffix().is_empty()
            && num
                .to_string()
                .bytes()
                .all(|c| c.is_ascii_digit() || c == b'_')
            && let Ok(n) = num.base10_parse::<u64>()
        {
            self.0.push((num.span().byte_range(), n));
        }
    }
}
fn tokens(s: &str) -> impl Iterator<Item = &str> {
    s.split(|c: char| !c.is_alphanumeric() && c != '_')
        .filter(|s| !s.is_empty())
}

pub(super) fn replacements(body: &str, tests: &str, goal: &str) -> Vec<String> {
    let Ok(block) = syn::parse_str::<syn::Block>(body) else {
        return vec![];
    };
    let mut literals = Integers::default();
    literals.visit_block(&block);
    let mut choices = Vec::new();
    for (range, old) in literals.0 {
        let line = body[..range.start].rsplit('\n').next().unwrap_or_default();
        let mut score = BTreeMap::<u64, usize>::new();
        for test in tests.lines() {
            let shared = tokens(line.split_once("=>").map_or("", |(pattern, _)| pattern))
                .filter(|s| s.len() > 2 && tokens(test).any(|v| v == *s))
                .count();
            for n in tokens(test).filter_map(|s| s.replace('_', "").parse::<u64>().ok()) {
                if n != old {
                    let mentioned = tokens(goal).any(|s| s.replace('_', "") == n.to_string());
                    *score.entry(n).or_default() += 1 + shared * 50 + usize::from(mentioned) * 20;
                }
            }
        }
        for (n, points) in score {
            // A number already demonstrated in the tests is less suspicious
            // than an unexplained threshold, all other evidence being equal.
            let supported = tokens(tests).any(|v| v.replace('_', "").parse::<u64>() == Ok(old));
            choices.push((
                std::cmp::Reverse(points),
                supported,
                old.abs_diff(n),
                range.clone(),
                n,
            ));
        }
    }
    choices.sort_by_key(|item| (item.0, item.1, item.2));
    choices
        .into_iter()
        .take(6)
        .map(|(_, _, _, range, n)| {
            let mut next = body.to_string();
            next.replace_range(range, &n.to_string());
            next
        })
        .collect()
}

#[test]
fn production_literal_only() {
    let values = replacements(
        "{ let s=\"99\"; if v >= 9 { 0 } else { v } }",
        "assert_eq!(check(8), Err(Limit));",
        "boundary 8",
    );
    assert_eq!(values[0], "{ let s=\"99\"; if v >= 8 { 0 } else { v } }");
    assert!(replacements("{ x + 1 }", "assert!(check(x));", "").is_empty());
}

#[test]
fn favors_an_unexplained_threshold_over_a_tested_count() {
    let code = "{ if value > 15 { None } else { Some(value + 1) } }";
    let tests =
        "assert_eq!(step(10), None); assert_eq!(step(10),None); assert_eq!(step(0),Some(1));";
    assert_eq!(replacements(code, tests, "")[0], code.replace("15", "10"));
}
