//! Only explicit, finite categories are stored. No preference value, title,
//! keyword index or copy of a memory ever enters the project database.
use super::*;
use std::collections::{BTreeMap, BTreeSet};

pub(super) fn keywords(value: &str) -> Option<&'static str> {
    match value {
        "experience" => Some("经验 教训 复盘 lesson lessons experience"),
        "language" => Some("偏好 语言 语种 language locale preference"),
        "style" => Some("偏好 风格 语气 详略 篇幅 style tone length verbosity preference"),
        "format" => Some("偏好 格式 排版 输出 format layout preference"),
        "units" => Some("偏好 单位 计量 度量 units measurement preference"),
        "coding" => Some("偏好 编程 代码 规范 coding convention preference"),
        _ => None,
    }
}

pub(super) fn valid(label: Option<&str>) -> bool {
    label.is_none_or(|v| keywords(v).is_some())
}

pub(super) fn preference(label: Option<&str>) -> Option<&str> {
    label.filter(|v| *v != "experience" && keywords(v).is_some())
}

#[derive(Default)]
pub(super) struct Group {
    pub(super) rank: (bool, usize),
    members: BTreeSet<(String, String)>,
    values: BTreeSet<String>,
    pub(super) earliest: Option<i64>,
}

impl Group {
    pub(super) fn alternatives(&self) -> u32 {
        self.values.len().saturating_sub(1) as u32
    }
    pub(super) fn proof(&self) -> Result<String> {
        Ok(hash(serde_json::to_vec(&self.members).map_err(storage)?))
    }
}

/// Call only after checking project, intent, entry, revision and delivery
/// grants. Never group revoked material or deduce a conflict from metadata.
pub(super) fn observe(groups: &mut BTreeMap<String, Group>, link: &Link, weight: usize) {
    let Some(kind) = preference(link.purpose.as_deref()) else {
        return;
    };
    let group = groups.entry(kind.to_owned()).or_default();
    group.rank = group.rank.max((link.pinned, weight));
    group.members.insert((link.id.clone(), link.digest.clone()));
    group.values.insert(link.digest.clone());
    if let Some(deadline) = link.expires {
        group.earliest = Some(group.earliest.map_or(deadline, |old| old.min(deadline)));
    }
}
