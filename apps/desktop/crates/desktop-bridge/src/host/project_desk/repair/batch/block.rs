//! A narrow Dart fragment: one primitive-valued return, no statements,
//! annotations, comments, strings or named/default parameters. The model only
//! sees an expression form; never use its output as the replacement block.
use super::*;

pub(super) struct Block<'a> {
    signature: &'a str,
    value: &'a str,
    prefix: &'a str,
    tail: &'a str,
}
impl Block<'_> {
    fn arrow(&self) -> String {
        let value = self
            .value
            .lines()
            .map(str::trim)
            .collect::<Vec<_>>()
            .join(" ");
        format!("{} => {value};", self.signature)
    }
    pub(super) fn replace(&self, expr: &str) -> Option<String> {
        let body = expr.trim().strip_suffix(';')?.trim();
        if body == self.value || body.is_empty() {
            return None;
        }
        Some(format!("{}{}{}", self.prefix, body, self.tail))
    }
}

pub(super) fn ident(v: &str) -> bool {
    v.as_bytes()
        .first()
        .is_some_and(|c| c.is_ascii_alphabetic() || *c == b'_')
        && v.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
}

pub(super) fn parse(source: &str) -> Option<Block<'_>> {
    if source.len() > 512
        || source.trim() != source
        || !source.is_ascii()
        || sensitive(source)
        || !source.lines().all(safe_text)
    {
        return None;
    }
    let (header, rest) = source.split_once('{')?;
    let signature = header.trim_end();
    let (head, params) = signature.strip_suffix(')')?.split_once('(')?;
    let (kind, name) = head.split_once(' ')?;
    if !safe_text(signature)
        || !matches!(kind, "bool" | "int" | "num" | "double")
        || !ident(name)
        || (!params.trim().is_empty()
            && params.split(',').any(|p| {
                !p.trim().split_once(' ').is_some_and(|(t, n)| {
                    matches!(t, "bool" | "int" | "num" | "double") && ident(n)
                })
            }))
    {
        return None;
    }
    let returned = rest.trim_start().strip_prefix("return")?;
    if !returned.starts_with(char::is_whitespace) {
        return None;
    }
    let remainder = returned.trim_start();
    let value = remainder
        .strip_suffix('}')?
        .trim_end()
        .strip_suffix(';')?
        .trim_end();
    if value.is_empty() || value.contains([';', '{', '}']) {
        return None;
    }
    let prefix = &source[..source.len() - remainder.len()];
    let tail = remainder.strip_prefix(value)?;
    let block = Block {
        signature,
        value,
        prefix,
        tail,
    };
    agent::bounded(signature, &block.arrow()).then_some(block)
}

pub(super) fn canonical(line: &str) -> std::borrow::Cow<'_, str> {
    match parse(line) {
        Some(b) => std::borrow::Cow::Owned(b.arrow()),
        None => std::borrow::Cow::Borrowed(line),
    }
}

pub(super) fn targets(file: &str) -> Vec<&str> {
    let mut result = Vec::new();
    let mut rest = file;
    while !rest.is_empty() {
        let at = file.len() - rest.len();
        if at >= 1800 {
            break;
        }
        let mut lines = rest.split_inclusive('\n');
        let Some(first) = lines.next() else { break };
        rest = &rest[first.len()..];
        // Do not guess whether a fragment is code inside a multiline comment
        // or string. Ambiguous contexts require the manual patch editor.
        if first.contains("/*") || first.contains("'''") || first.contains("\"\"\"") {
            break;
        }
        if !first.contains('{') || first.len() > 258 {
            continue;
        }
        let mut len = first.len();
        if !first.contains('}') {
            // The first closing brace is the only possible end. Parsing
            // below excludes nested blocks, extra statements and comments.
            for line in lines {
                len += line.len();
                if line.contains('}') || len > 258 || at + len > 1802 {
                    break;
                }
            }
        }
        let snippet = file[at..at + len].trim_end();
        let text = snippet.trim_start();
        if text.len() <= 256
            && at + snippet.len() <= 1800
            && parse(text).is_some()
            && file.find(text) == file.rfind(text)
        {
            result.push(text);
        }
    }
    result
}
