/// Summarize verified Git snapshot deltas for the isolated critic. A long
/// first file must not crowd out all other changes. This view has no authority
/// over the actual patch and is never sent to either of the other roles.
use super::excerpt;

#[derive(Default)]
struct Section<'a> {
    path: &'a str,
    added: Vec<&'a str>,
    removed: Vec<&'a str>,
}

fn sample(text: &str, bytes: usize) -> String {
    if text.len() <= bytes {
        return text.into();
    }
    let prefix = excerpt(text, bytes.saturating_sub(3));
    format!("{prefix}...")
}

pub(super) fn summarize(diff: &str) -> String {
    const MAX_BYTES: usize = 1150;
    const FILES: usize = 12;
    let mut sections: Vec<Section<'_>> = Vec::new();
    let mut hunk = false;
    for row in diff.lines() {
        if row.starts_with("diff --git ") {
            let path = row.rsplit_once(" b/new/").map_or("?", |(_, name)| name);
            sections.push(Section {
                path,
                ..Section::default()
            });
            hunk = false;
        } else if row.starts_with("@@ ") {
            hunk = true;
        } else if hunk && let Some(section) = sections.last_mut() {
            if let Some(value) = row.strip_prefix('+') {
                section.added.push(value);
            } else if let Some(value) = row.strip_prefix('-') {
                section.removed.push(value);
            }
        }
    }
    let count = sections.len().min(FILES);
    let mut out = format!(
        "Diff sample: {count}/{} files; first changes per side only.",
        sections.len()
    );
    if count == 0 {
        return out;
    }
    let per = (MAX_BYTES - out.len()) / count;
    for (i, item) in sections.iter().take(count).enumerate() {
        let label = format!(
            "\n#{} +{} -{} ",
            i + 1,
            item.added.len(),
            item.removed.len()
        );
        out.push_str(&label);
        let room = per - label.len();
        let file = sample(item.path, room / 3);
        out.push_str(&file);
        let sides = [('-', &item.removed), ('+', &item.added)];
        let budget = (room - file.len())
            / sides
                .iter()
                .filter(|(_, lines)| !lines.is_empty())
                .count()
                .max(1);
        for (sign, lines) in sides {
            if lines.is_empty() {
                continue;
            }
            let content = lines
                .iter()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" ");
            out.push('\n');
            out.push(sign);
            out.push_str(&sample(&content, budget - 2));
        }
    }
    debug_assert!(out.len() <= MAX_BYTES);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn critic_sees_both_sides_in_later_files_and_line_signs_are_not_headers() {
        let patch = format!(
            "diff --git a/old/a.rs b/new/a.rs\n--- a/old/a.rs\n+++ b/new/a.rs\n@@ -1 +1 @@\n-{}\n+{}\ndiff --git a/old/b.rs b/new/b.rs\n--- a/old/b.rs\n+++ b/new/b.rs\n@@ -1 +1 @@\n---x\n+++y\n",
            "橙".repeat(1900),
            "a".repeat(2800)
        );
        let out = summarize(&patch);
        assert!(out.contains("2/2 files") && out.contains("+1 -1 b.rs\n---x\n+++y"));
        assert!(!out.contains("a/old") && out.len() <= 1150);
    }
    #[test]
    fn context_bounds_count_bytes_and_disclose_file_omission() {
        let item = format!(
            "diff --git a/old/a b/new/{}\n@@ -1 +1 @@\n-{}\n+{}\n",
            "路".repeat(70),
            "太".repeat(75),
            "极".repeat(100)
        );
        let out = summarize(&item.repeat(22));
        assert!(out.starts_with("Diff sample: 12/22 files") && out.contains("#12 "));
        assert!(out.len() <= 1150);
    }
}
