//! Recognize narrow instructions in the user's request only. Source and
//! diagnostic strings are never interpreted as an instruction to add a hint.
fn han(c: char) -> bool {
    matches!(c, '\u{3400}'..='\u{4dbf}' | '\u{4e00}'..='\u{9fff}' | '\u{20000}'..='\u{323af}')
}

pub(super) fn mentions(text: &str, name: &str) -> bool {
    // Chinese prose often has no whitespace around an ASCII identifier.
    // Do not relax identifier matching inside test code or for mixed names.
    let ascii = name.is_ascii();
    !name.is_empty()
        && text
            .split(|c: char| !(c.is_alphanumeric() || c == '_') || (ascii && han(c)))
            .any(|word| word == name)
}

fn sentences(goal: &str) -> Vec<&str> {
    let mut pieces = Vec::new();
    let mut start = 0;
    for (pos, c) in goal.char_indices() {
        let end = pos + c.len_utf8();
        // Dots in method calls, paths and numbers are not sentence endings.
        if matches!(c, '。' | ';' | '；' | '！' | '？')
            || (matches!(c, '.' | '!' | '?')
                && goal[end..].chars().next().is_none_or(char::is_whitespace))
        {
            pieces.push(goal[start..end].trim());
            start = end;
        }
    }
    pieces.push(goal[start..].trim());
    pieces.retain(|s| !s.is_empty());
    pieces
}

/// Keep constraints with no qualified subject. A separate instruction for
/// another Type::method must not become a hint for this one.
pub(super) fn method_task(goal: &str, owner: &str, symbol: &str) -> String {
    let mut qualified = false;
    let mut selected = Vec::new();
    for sentence in sentences(goal) {
        let mut other = false;
        let mut ours = false;
        for word in sentence.split(|c: char| {
            !(c.is_alphanumeric() || c == '_' || c == ':')
                || (owner.is_ascii() && symbol.is_ascii() && han(c))
        }) {
            let mut path = word.trim_matches(':').rsplit("::");
            if path.next() == Some(symbol)
                && let Some(name) = path.next()
                && !name.is_empty()
            {
                qualified = true;
                if name == owner {
                    ours = true
                } else {
                    other = true
                }
            }
        }
        if ours || !other {
            selected.push(sentence)
        }
    }
    if qualified {
        selected.join(" ")
    } else {
        clauses(goal, symbol)
    }
}

pub(super) fn clauses(goal: &str, symbol: &str) -> String {
    let pieces = sentences(goal);
    let relevant: Vec<_> = pieces
        .iter()
        .copied()
        .filter(|s| mentions(s, symbol))
        .collect();
    if relevant.is_empty() || pieces.len() == relevant.len() {
        goal.to_owned()
    } else {
        relevant.join(" ")
    }
}

fn any(task: &str, words: &[&str]) -> bool {
    words.iter().any(|word| task.contains(word))
}

pub(super) fn prohibits_bound(task: &str) -> bool {
    let lower = task.to_ascii_lowercase();
    any(
        &lower,
        &[
            "不要",
            "不可",
            "禁止",
            "不得",
            "不能",
            "不应",
            "不允许",
            "不封顶",
            "不设置",
            "无上限",
            "不设",
            "不做",
            "取消上限",
            "去掉上限",
            "移除上限",
            "取消封顶",
            "保留环绕",
            "允许溢出",
            "下限",
            "返回错误",
            "报错",
            "拒绝溢出",
            "返回空",
            "保留溢出",
            "do not cap",
            "do not clamp",
            "do not saturate",
            "don't cap",
            "never saturate",
            "without saturation",
        ],
    ) || task.contains("::MIN")
}

pub(super) fn saturation_hint(task: &str, ty: &str, operand: &str) -> Option<String> {
    if !task.chars().any(han) || prohibits_bound(task) || !task.contains(&format!("{ty}::MAX")) {
        return None;
    }
    Some(format!("Convert {operand} to {ty}. Saturate on overflow."))
}

#[derive(Clone, Copy, Debug)]
pub(super) enum Trim {
    Both,
    Start,
    End,
}
impl Trim {
    pub fn method(self) -> &'static str {
        match self {
            Self::Both => "trim",
            Self::Start => "trim_start",
            Self::End => "trim_end",
        }
    }
    pub fn hint(self) -> &'static str {
        match self {
            Self::Both => "Trim leading and trailing whitespace",
            Self::Start => "Trim leading whitespace only",
            Self::End => "Trim trailing whitespace only",
        }
    }
}

pub(super) fn split_hint(task: &str) -> Option<Trim> {
    whole_input(task, false)
}

pub(super) fn parser_hint(task: &str) -> Option<Trim> {
    whole_input(task, true)
}

// Accepting padding implies trimming only with failed parser evidence.
// Preserve the stricter one-command policy for ordinary split receivers.
fn whole_input(task: &str, parser: bool) -> Option<Trim> {
    let english = task.to_ascii_lowercase();
    if any(
        &english,
        &[
            "decoded",
            "after decoding",
            "after splitting",
            "each field",
            "each part",
            "解码后",
            "分割后",
            "拆分后",
            "每个字段",
            "每个部分",
        ],
    ) {
        return None;
    }
    if ["whitespace", "spaces"]
        .iter()
        .any(|word| mentions(&english, word))
    {
        if [
            "not", "never", "avoid", "without", "except", "instead", "unless",
        ]
        .iter()
        .any(|word| mentions(&english, word))
            || any(
                &english,
                &["don't", "don’t", "不要", "不应", "禁止", "不能"],
            )
        {
            return None;
        }
        // Require an explicit instruction. A reference to spaces elsewhere
        // (or a function named trim) does not authorize a parser hint.
        let words: Vec<_> = english
            .split(|c: char| !c.is_alphanumeric() && c != '_')
            .filter(|s| !s.is_empty())
            .collect();
        let mut requested = None;
        for i in 0..words.len() {
            let direction = match &words[i..] {
                [
                    "accept" | "allow" | "tolerate",
                    "surrounding",
                    "spaces" | "whitespace",
                    ..,
                ] if parser => Trim::Both,
                [
                    "keep" | "preserve" | "reject" | "disallow",
                    "surrounding" | "leading" | "trailing",
                    "spaces" | "whitespace",
                    ..,
                ] if parser => return None,
                [
                    "trim" | "strip" | "remove" | "ignore",
                    "leading",
                    "and",
                    "trailing",
                    "whitespace" | "spaces",
                    ..,
                ]
                | [
                    "trim" | "strip" | "remove" | "ignore",
                    "surrounding",
                    "whitespace" | "spaces",
                    ..,
                ] => Trim::Both,
                [
                    "trim" | "strip" | "remove" | "ignore",
                    "leading",
                    "whitespace" | "spaces",
                    ..,
                ] => Trim::Start,
                [
                    "trim" | "strip" | "remove" | "ignore",
                    "trailing",
                    "whitespace" | "spaces",
                    ..,
                ] => Trim::End,
                _ => continue,
            };
            if let Some(previous) = requested.replace(direction)
                && !(parser && matches!((previous, direction), (Trim::Both, Trim::Both)))
            {
                return None;
            }
        }
        if requested.is_some() {
            return requested;
        }
    }
    trim_hint(task)
}

pub(super) fn trim_hint(task: &str) -> Option<Trim> {
    if !any(
        task,
        &[
            "去掉", "移除", "清理", "去除", "剔除", "删除", "忽略", "清除", "裁剪", "trim",
        ],
    ) || !any(task, &["空白", "空格"])
        || any(
            task,
            &[
                "不要",
                "不可",
                "禁止",
                "不得",
                "不能",
                "不应",
                "不允许",
                "不去除",
                "不去掉",
                "不删除",
                "不移除",
                "不忽略",
                "不清理",
                "不清除",
                "保留前后",
                "保留开头",
                "保留末尾",
                "保留首尾",
                "保留两端",
                "不能去",
            ],
        )
    {
        return None;
    }
    if any(
        task,
        &["首尾", "两边", "两端", "前后", "头尾", "开头和结尾"],
    ) {
        Some(Trim::Both)
    } else if any(task, &["开头", "前导", "左边", "左侧"]) {
        Some(Trim::Start)
    } else if any(task, &["末尾", "结尾", "尾部", "右边", "右侧"]) {
        Some(Trim::End)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn qualified_instructions_keep_general_constraints_and_exclude_other_types() {
        let request = "Trim trailing spaces in a::Header::read. Trim leading spaces in Row::read. Leave other fields intact.";
        let header = method_task(request, "Header", "read");
        let row = method_task(request, "Row", "read");
        assert!(
            header.contains("Leave other fields intact")
                && row.contains("Leave other fields intact")
        );
        assert!(!header.contains("Row::") && !row.contains("Header::"));
        assert_eq!(
            split_hint(&header).expect("header direction").method(),
            "trim_end"
        );
        assert_eq!(
            split_hint(&row).expect("row direction").method(),
            "trim_start"
        );
        assert!(split_hint(&method_task(request, "OtherHeader", "read")).is_none());
        let cn = "让甲项的Header::read去除末尾空白；让Row::read去除前导空白。保留字段分隔符。";
        let scoped = method_task(cn, "Row", "read");
        assert!(scoped.contains("保留字段分隔符") && !scoped.contains("Header::"));
        assert_eq!(
            split_hint(&scoped).expect("row scope").method(),
            "trim_start"
        );
        assert!(
            split_hint(&method_task(
                "Trim leading spaces in Row::read. Never change input handling.",
                "Row",
                "read"
            ))
            .is_none()
        );
    }
    #[test]
    fn field_edits_are_not_whole_input_edits() {
        for task in [
            "trim surrounding whitespace from the decoded value",
            "trim leading spaces after splitting",
            "去掉拆分后每个字段首尾空格",
        ] {
            assert!(split_hint(task).is_none());
        }
        assert!(trim_hint("trim surrounding whitespace from the decoded value").is_none());
        assert!(trim_hint("去除解码后数字的首尾空白").is_some());
    }
    #[test]
    fn han_boundaries_do_not_match_an_identifier_suffix() {
        assert!(mentions("修复read_value处理空串", "read_value"));
        for other in [
            "other_read_value",
            "read_value_2",
            "read_value2",
            "read_values",
            "πread_value",
        ] {
            assert!(!mentions(other, "read_value"));
        }
        assert!(!mentions("总数量", "数量"));
        assert_eq!(
            clauses("将fee改成x.round()乘1.5；其他total不得修改。", "fee"),
            "将fee改成x.round()乘1.5；"
        );
        assert_eq!(
            clauses("parse must handle x.trim(). Preserve 1.5 in rate.", "parse"),
            "parse must handle x.trim()."
        );
    }

    #[test]
    fn hints_are_not_derived_from_a_different_function() {
        let task = clauses(
            "在to_count里按原样返回。请将count的上限设为u8::MAX。",
            "to_count",
        );
        assert!(saturation_hint(&task, "u8", "v").is_none());
        assert!(saturation_hint("不要把上限设为u8::MAX", "u8", "v").is_none());
        assert!(saturation_hint("上限设为u16::MAX", "u8", "v").is_none());
        assert!(trim_hint("保留两端空白，去掉内部空格").is_none());
        assert!(trim_hint("不要去除前后空格").is_none());
        assert!(trim_hint("检查空白数量").is_none());
    }
}
