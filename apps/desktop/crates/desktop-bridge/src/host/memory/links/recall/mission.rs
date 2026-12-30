//! A checklist can be used only on the desktop under a fresh memory grant.
//! Never construct an outbound prompt or transfer a grant to the daemon.
use super::*;
use crate::api::studio::StudioMissionCheck;

pub(in crate::host) struct Selection {
    review: StudioMissionCheck,
    guard: crate::actor::memory::ReplyGuard,
}

pub(in crate::host) struct Verified {
    pub project: String,
    pub question: String,
    pub versions: Vec<String>,
    workspace: Option<workspace::WorkspaceGrant>,
    expires: Option<i64>,
    guard: crate::actor::memory::ReplyGuard,
}

impl Verified {
    pub(in crate::host) fn live(&self) -> Result<()> {
        self.guard.check()?;
        live(&self.workspace)?;
        ensure_live(self.expires)
    }
}

impl Selection {
    pub(in crate::host) fn capture(handle: &str, review: StudioMissionCheck) -> Result<Self> {
        if !(1..=3).contains(&review.receipts.len()) || review.query.question.len() > 600 {
            return Err(denied());
        }
        let guard = crate::actor::memory::capture(handle, &review.query.selection)?;
        Ok(Self { review, guard })
    }

    pub(in crate::host) fn verify(self, host: &Host, rt: &Runtime) -> Result<Verified> {
        self.guard.check()?;
        let StudioMissionCheck { query, receipts } = self.review;
        let ctx = candidates(host, rt, &query)?;
        let mut versions = BTreeSet::new();
        for id in &receipts {
            let reference = ctx
                .hits
                .iter()
                .find(|hit| &hit.receipt == id)
                .and_then(|hit| hit.mission_reference.clone())
                .ok_or_else(stale)?;
            if !versions.insert(reference) {
                return Err(stale());
            }
        }
        verify_declarations(host, rt, &query, &ctx, &receipts, false)?;
        let checked = Verified {
            project: query.project_id,
            question: query.question,
            versions: versions.into_iter().collect(),
            workspace: ctx.workspace,
            expires: ctx.expires,
            guard: self.guard,
        };
        checked.live()?;
        Ok(checked)
    }
}
