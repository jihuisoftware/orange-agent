//! One foreground approval covers a bounded, read-only diagnosis. Persist
//! the claimed state before calling a tool. An interrupted claim has no
//! transition back to a runnable step. Publication is a separate protocol.
use serde::{Deserialize, Serialize};

pub const MAX_TRIALS: u32 = 24;
pub const MAX_REVISIONS: u32 = 1;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Step {
    Check,
    CompilerPatch,
    Search,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Stage {
    Ready(Step),
    Pending(Step),
    Passed,
    Review,
    Manual,
    Cancelled,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Diagnosis {
    stage: Stage,
    pub passed: u32,
    pub failed: u32,
    pub trials: u32,
    pub steps: u32,
}

impl Default for Diagnosis {
    fn default() -> Self {
        Self {
            stage: Stage::Ready(Step::Check),
            passed: 0,
            failed: 0,
            trials: 0,
            steps: 0,
        }
    }
}

impl Diagnosis {
    pub fn stage(&self) -> &Stage {
        &self.stage
    }

    pub fn claim(&mut self) -> Option<Step> {
        let Stage::Ready(next) = self.stage else {
            return None;
        };
        if !matches!(
            (self.steps, next),
            (0, Step::Check) | (1, Step::Search | Step::CompilerPatch)
        ) {
            return None;
        }
        self.steps += 1;
        self.stage = Stage::Pending(next);
        Some(next)
    }

    pub fn cancel(&mut self) -> bool {
        if !matches!(self.stage, Stage::Ready(_)) {
            return false;
        }
        self.stage = Stage::Cancelled;
        true
    }

    pub fn checked(&mut self, passed: u32, failed: u32, compile_error: bool) -> bool {
        if self.stage != Stage::Pending(Step::Check)
            || (compile_error && (passed != 0 || failed != 0))
        {
            return false;
        }
        self.passed = passed;
        self.failed = failed;
        self.stage = if compile_error {
            Stage::Ready(Step::CompilerPatch)
        } else if failed != 0 {
            Stage::Ready(Step::Search)
        } else if passed != 0 {
            Stage::Passed
        } else {
            Stage::Manual
        };
        true
    }

    /// Only the helper can attest suite identity. Independently verify its
    /// counts here. No known failure or empty suite may enter review.
    pub fn evaluated(&mut self, trials: u32, proposed: bool, passed: u32, failed: u32) -> bool {
        let Stage::Pending(step @ (Step::Search | Step::CompilerPatch)) = self.stage else {
            return false;
        };
        if trials > MAX_TRIALS
            || (step == Step::CompilerPatch && trials != 1)
            || (proposed
                && (trials == 0
                    || passed == 0
                    || failed != 0
                    || (step == Step::Search
                        && self.passed.checked_add(self.failed) != Some(passed))))
        {
            return false;
        }
        self.trials = trials;
        self.stage = if proposed {
            Stage::Review
        } else {
            Stage::Manual
        };
        true
    }
}

/// Isolated search tries multiple substitutions in one round. Only a strict
/// improvement without a regression may seed one follow-up round. Both rounds
/// draw from the same trial counter.
#[derive(Debug, Default)]
pub struct TrialBudget {
    trials: u32,
    revisions: u32,
}

impl TrialBudget {
    pub fn take_trial(&mut self) -> bool {
        if self.trials >= MAX_TRIALS {
            return false;
        }
        self.trials += 1;
        true
    }

    pub fn revise(&mut self, before: u32, after: u32, preserved: bool) -> bool {
        if !preserved
            || after <= before
            || self.trials == 0
            || self.trials >= MAX_TRIALS
            || self.revisions >= MAX_REVISIONS
        {
            return false;
        }
        self.revisions += 1;
        true
    }
}

/// Conservative allowance for an approved text turn. Account for the actual
/// UTF-8 envelope and reserve the output before selecting complete excerpts.
pub fn excerpt_budget(context: u32, output: u32, overhead: usize) -> usize {
    if !matches!(output, 64 | 128 | 256 | 512) {
        return 0;
    }
    (context.saturating_sub(output + 448).min(3000) as usize).saturating_sub(overhead)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn persisted_claim_never_replays_or_skips_review() {
        let mut d = Diagnosis::default();
        assert_eq!(d.claim(), Some(Step::Check));
        let mut reopened: Diagnosis =
            serde_json::from_str(&serde_json::to_string(&d).unwrap()).unwrap();
        assert_eq!(reopened.claim(), None);
        assert!(!reopened.cancel());
        assert!(d.checked(1, 2, false));
        assert_eq!(d.claim(), Some(Step::Search));
        assert!(!d.evaluated(25, true, 3, 0));
        assert!(!d.evaluated(1, true, 2, 0));
        assert!(!d.evaluated(1, true, 2, 1));
        assert!(d.evaluated(9, true, 3, 0));
        assert_eq!(d.stage(), &Stage::Review);
        assert_eq!(d.claim(), None);
    }

    #[test]
    fn no_false_pass_or_implicit_retry() {
        for (passed, compiler, expected) in [
            (0, false, Stage::Manual),
            (1, false, Stage::Passed),
            (0, true, Stage::Ready(Step::CompilerPatch)),
        ] {
            let mut d = Diagnosis::default();
            d.claim();
            assert!(d.checked(passed, 0, compiler));
            assert_eq!(d.stage(), &expected);
            if compiler {
                assert_eq!(d.claim(), Some(Step::CompilerPatch));
                assert!(d.evaluated(1, false, 0, 0));
            }
            assert_eq!(d.claim(), None);
        }
        let mut d = Diagnosis::default();
        assert!(d.cancel());
        assert_eq!(d.claim(), None);
    }

    #[test]
    fn one_improvement_shares_the_original_limits() {
        let mut b = TrialBudget::default();
        assert!(b.take_trial());
        assert!(!b.revise(1, 1, true));
        assert!(!b.revise(1, 2, false));
        assert!(b.revise(1, 2, true));
        assert!(!b.revise(2, 3, true));
        for _ in 1..MAX_TRIALS {
            assert!(b.take_trial());
        }
        assert!(!b.take_trial());
        assert_eq!(excerpt_budget(4096, 512, 512), 2488);
        assert_eq!(excerpt_budget(1024, 256, 200), 120);
        assert_eq!(excerpt_budget(1024, 512, 600), 0);
    }
}
