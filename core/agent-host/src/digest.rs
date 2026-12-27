//! User-reviewed personal file summaries. The whole finite calendar is
//! approved at once, avoiding timezone drift and missed-run catch-up bursts.
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

pub const MAX_FILES: usize = 8;
pub const MAX_SLOTS: usize = 30;
pub const HORIZON: i64 = 31 * 86_400;
pub const MAX_DELAY: i64 = 900;
pub const MAX_PROMPT: usize = 3000;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    /// The approved files together, once.
    Bundle,
    /// The ith approved file is the only input to the ith occurrence.
    Series,
    /// Local-only, check the same names each time and skip identical content.
    Changes,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Schedule {
    pub target: String,
    pub instruction: String,
    pub mode: Mode,
    pub files: Vec<String>,
    pub times: Vec<i64>,
    pub limit: u32,
}

pub fn supported(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 120
        && name == name.trim()
        && !name.starts_with(['.', '~'])
        && !name.contains(['/', '\\', ':'])
        && !name
            .chars()
            .any(|c| c.is_control() || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
        && name.rsplit_once('.').is_some_and(|(_, ext)| {
            matches!(ext.to_ascii_lowercase().as_str(), "md" | "txt" | "csv")
        })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Window {
    Waiting,
    Due { deadline: i64 },
    Missed,
    Finished,
}

impl Schedule {
    pub fn valid(&self) -> bool {
        let Some((kind, hash)) = self.target.split_once('-') else {
            return false;
        };
        if !matches!(kind, "local" | "peer")
            || hash.len() != 64
            || !hash
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        {
            return false;
        }
        let instruction = self.instruction.trim();
        if !matches!(self.limit, 64 | 128 | 256 | 512)
            || instruction.is_empty()
            || instruction.len() > 600
            || instruction != self.instruction
            || instruction.chars().any(|c| c.is_control() && c != '\n')
            || !(1..=MAX_FILES).contains(&self.files.len())
            || !(1..=MAX_SLOTS).contains(&self.times.len())
            || self.files.iter().any(|n| !supported(n))
            || self
                .files
                .iter()
                .map(|n| n.to_lowercase())
                .collect::<BTreeSet<_>>()
                .len()
                != self.files.len()
            || self.times.iter().any(|&t| t <= 0 || t > 253_402_300_799)
            || self.times.windows(2).any(|p| p[1] - p[0] < 60)
            || self.times[self.times.len() - 1] - self.times[0] > HORIZON
        {
            return false;
        }
        match self.mode {
            Mode::Series => self.files.len() == self.times.len(),
            Mode::Bundle => self.times.len() == 1,
            Mode::Changes => kind == "local",
        }
    }

    pub fn approvable(&self, now: i64) -> bool {
        self.valid()
            && self.times[0] > now
            && self.times[self.times.len() - 1] <= now.saturating_add(HORIZON)
    }

    pub fn budget(&self) -> u32 {
        self.limit.saturating_mul(self.times.len() as u32)
    }

    pub fn window(&self, slot: usize, now: i64) -> Window {
        let Some(&time) = self.times.get(slot) else {
            return Window::Finished;
        };
        if now < time {
            return Window::Waiting;
        }
        let end = time.saturating_add(MAX_DELAY);
        let deadline = self.times.get(slot + 1).copied().unwrap_or(end).min(end);
        if now >= deadline {
            Window::Missed
        } else {
            Window::Due { deadline }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn schedule() -> Schedule {
        Schedule {
            target: format!("peer-{}", "a".repeat(64)),
            instruction: "提取要点".into(),
            files: vec!["one.md".into(), "two.txt".into()],
            times: vec![110, 170],
            limit: 128,
            mode: Mode::Series,
        }
    }
    #[test]
    fn no_unseen_upload_or_unbounded_calendar() {
        let mut s = schedule();
        assert!(s.approvable(100));
        assert_eq!(s.budget(), 256);
        assert!(!s.approvable(110));
        s.mode = Mode::Changes;
        assert!(!s.valid());
        s.target = format!("local-{}", "b".repeat(64));
        assert!(s.valid());
        s.times = vec![110, 169];
        assert!(!s.valid());
        s.times = vec![110, 110 + HORIZON];
        assert!(!s.approvable(100));
        s.times = (0..31).map(|i| 110 + i * 60).collect();
        assert!(!s.valid());
        for name in [
            ".env.txt",
            "../data.csv",
            "a/b.md",
            "summary.sh",
            "\u{202e}doc.md",
            "file.txt\n",
        ] {
            assert!(!supported(name));
        }
    }
    #[test]
    fn windows_are_disjoint_and_late_jobs_do_not_accumulate() {
        let s = schedule();
        assert_eq!(s.window(0, 109), Window::Waiting);
        assert_eq!(s.window(0, 110), Window::Due { deadline: 170 });
        assert_eq!(s.window(0, 170), Window::Missed);
        assert_eq!(s.window(1, 170), Window::Due { deadline: 1070 });
        assert_eq!(s.window(1, 1070), Window::Missed);
        assert_eq!(s.window(2, 1070), Window::Finished);
    }
}
