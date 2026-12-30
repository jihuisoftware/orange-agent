//! Foreground work is driven by observations, not by a saved permission.
//! A step stores only its identity and the digest of a verified result.
//! No SQLite transaction survives a network read, a calculation or a dialog.
use super::*;
use sha2::{Digest, Sha256};
use std::collections::HashSet;

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch(
        "CREATE TABLE IF NOT EXISTS studio_work_v1(
           project TEXT NOT NULL REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
           session TEXT REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
           scope TEXT NOT NULL, tool TEXT NOT NULL, input TEXT NOT NULL,
           ticket TEXT NOT NULL PRIMARY KEY, state TEXT NOT NULL
             CHECK(state IN ('pending','verified','rejected')), output TEXT,
           CHECK((state='verified')=(output IS NOT NULL)));
         CREATE UNIQUE INDEX IF NOT EXISTS studio_work_input_v1
           ON studio_work_v1(project,coalesce(session,''),tool,input);",
    )
    .map_err(storage)
}

pub(super) fn digest(bytes: impl AsRef<[u8]>) -> String {
    hex::encode(Sha256::digest(bytes.as_ref()))
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Tool {
    Page,
    Table,
    Aggregate,
    #[cfg(target_os = "macos")]
    Retest,
}

impl Tool {
    fn name(self) -> &'static str {
        match self {
            Self::Page => "research.page.v1",
            Self::Table => "sales.check.v1",
            Self::Aggregate => "sales.aggregate.v1",
            #[cfg(target_os = "macos")]
            Self::Retest => "project.retest.v1",
        }
    }
    fn limit(self) -> usize {
        match self {
            Self::Page => 3,
            Self::Table => 8,
            Self::Aggregate => 1,
            #[cfg(target_os = "macos")]
            Self::Retest => 1,
        }
    }
}

#[derive(serde::Serialize)]
struct Receipt {
    ticket: String,
    state: String,
    output: Option<String>,
    scope: String,
}

pub(super) struct Batch {
    tool: Tool,
    inputs: Vec<String>,
}

pub(super) struct Decision {
    pub step: StudioWorkStep,
    pub verified: Vec<Option<String>>,
}

fn stamp(scope: &StudioToolScope) -> Result<String> {
    Ok(digest(serde_json::to_vec(scope).map_err(storage)?))
}

impl Batch {
    pub(super) fn len(&self) -> usize {
        self.inputs.len()
    }
    pub(super) fn new(tool: Tool, inputs: Vec<String>) -> Result<Self> {
        if inputs.is_empty()
            || inputs.len() > tool.limit()
            || inputs.iter().any(|s| !orange_protocol::valid_digest(s))
            || inputs.iter().collect::<HashSet<_>>().len() != inputs.len()
        {
            return Err(invalid());
        }
        Ok(Self { tool, inputs })
    }

    // Every candidate is tied to its actual input, never to a UI row index.
    // Changed mappings invalidate only their own proof. A missing external
    // snapshot requires a new, visible approval, even if a digest survives.
    pub(super) fn decide(
        &self,
        c: &Connection,
        scope: &StudioToolScope,
        snapshots: &[String],
    ) -> Result<Decision> {
        let tag = stamp(scope)?;
        if self.tool == Tool::Page
            && (scope.session_id.is_none() || snapshots.len() != self.inputs.len())
        {
            return Err(invalid());
        }
        let mut stmt = c
            .prepare(
                "SELECT ticket,state,output,scope FROM studio_work_v1
             WHERE project=? AND session IS ? AND tool=? AND input=?",
            )
            .map_err(storage)?;
        let mut receipts = Vec::new();
        let mut verified = Vec::new();
        let mut missing = Vec::new();
        let mut restore = Vec::new();
        let mut pending = None;
        for (i, input) in self.inputs.iter().enumerate() {
            let row = stmt
                .query_row(
                    params![scope.project_id, scope.session_id, self.tool.name(), input],
                    |r| {
                        Ok(Receipt {
                            ticket: r.get(0)?,
                            state: r.get(1)?,
                            output: r.get(2)?,
                            scope: r.get(3)?,
                        })
                    },
                )
                .optional()
                .map_err(storage)?;
            let known = row
                .as_ref()
                .filter(|r| r.scope == tag && r.state == "verified")
                .and_then(|r| r.output.clone());
            if known
                .as_deref()
                .is_some_and(|s| !orange_protocol::valid_digest(s))
            {
                return Err(changed());
            }
            // An ambiguous external operation remains fenced across draft
            // edits and list reordering. Pure local checks can be recomputed.
            if !matches!(self.tool, Tool::Table | Tool::Aggregate)
                && row.as_ref().is_some_and(|r| r.state == "pending")
            {
                pending.get_or_insert(i);
            } else if self.tool == Tool::Page && !snapshots[i].is_empty() {
                if known.as_deref() != Some(&snapshots[i]) {
                    return Err(changed());
                }
            } else if known.is_none() || self.tool == Tool::Aggregate {
                missing.push(i);
            } else if self.tool == Tool::Page {
                restore.push(i);
            }
            verified.push(known);
            receipts.push(row);
        }
        let revision = digest(
            serde_json::to_vec(&(&tag, self.tool.name(), &self.inputs, snapshots, receipts))
                .map_err(storage)?,
        );
        let (action, slot) = if let Some(i) = pending {
            ("unknown", i)
        } else if let Some(&i) = restore.first() {
            ("restore", i)
        } else if let Some(&i) = missing.first() {
            (
                match self.tool {
                    Tool::Page => "visit",
                    Tool::Table => "check",
                    Tool::Aggregate => "aggregate",
                    #[cfg(target_os = "macos")]
                    Tool::Retest => "retest",
                },
                i,
            )
        } else {
            ("review", self.inputs.len())
        };
        let remaining = if pending.is_some() {
            0
        } else {
            (missing.len() + restore.len()) as u32
        };
        Ok(Decision {
            step: StudioWorkStep {
                action: action.into(),
                slot: slot as u32,
                remaining,
                revision,
            },
            verified,
        })
    }

    pub(super) fn claim(
        &self,
        c: &Connection,
        scope: &StudioToolScope,
        step: &StudioWorkStep,
    ) -> Result<String> {
        let input = self.inputs.get(step.slot as usize).ok_or_else(changed)?;
        if step.remaining == 0 || step.remaining as usize > self.tool.limit() {
            return Err(changed());
        }
        let token = key();
        // Keep a bounded set of completed proofs. Never evict an unresolved
        // external request in order to make room for another request.
        let identity = (
            scope.project_id.as_str(),
            scope.session_id.as_deref(),
            self.tool.name(),
        );
        let keep = serde_json::to_string(&self.inputs).map_err(storage)?;
        c.execute(
            "DELETE FROM studio_work_v1 WHERE rowid IN (
                SELECT rowid FROM studio_work_v1
                WHERE project=? AND session IS ? AND tool=?
                  AND (state!='pending' OR tool IN ('sales.check.v1','sales.aggregate.v1'))
                  AND input NOT IN (SELECT value FROM json_each(?))
                ORDER BY rowid DESC LIMIT -1 OFFSET 56
             )",
            params![identity.0, identity.1, identity.2, keep],
        )
        .map_err(storage)?;
        if self.tool == Tool::Page {
            let pending: i64 = c
                .query_row(
                    "SELECT count(*) FROM studio_work_v1
                 WHERE project=? AND session IS ? AND tool=? AND state='pending'",
                    identity,
                    |r| r.get(0),
                )
                .map_err(storage)?;
            // Three is the per-list budget. A different list can still
            // proceed when an earlier list has unanswered visits.
            if pending >= 64 {
                return Err(failure("WORK_UNCONFIRMED"));
            }
        }
        let changed = c
            .execute(
                "INSERT INTO studio_work_v1(project,session,scope,tool,input,ticket,state)
             VALUES(?,?,?,?,?,?,'pending')
             ON CONFLICT(project,coalesce(session,''),tool,input)
             DO UPDATE SET scope=excluded.scope,ticket=excluded.ticket,state='pending',output=NULL
             WHERE studio_work_v1.state!='pending' OR ?",
                params![
                    scope.project_id,
                    scope.session_id,
                    stamp(scope)?,
                    self.tool.name(),
                    input,
                    token,
                    matches!(self.tool, Tool::Table | Tool::Aggregate)
                ],
            )
            .map_err(storage)?;
        ensure(changed)?;
        Ok(token)
    }
}

pub(super) fn settle(
    c: &Connection,
    scope: &StudioToolScope,
    tool: Tool,
    input: &str,
    ticket: &str,
    output: Option<&str>,
) -> Result<()> {
    if output.is_some_and(|v| !orange_protocol::valid_digest(v))
        || (tool == Tool::Page && output.is_none())
    {
        return Err(invalid());
    }
    let state = if output.is_some() {
        "verified"
    } else {
        "rejected"
    };
    let changed = c
        .execute(
            "UPDATE studio_work_v1 SET state=?,output=?
         WHERE project=? AND session IS ? AND scope=? AND tool=?
           AND input=? AND ticket=? AND state='pending'",
            params![
                state,
                output,
                scope.project_id,
                scope.session_id,
                stamp(scope)?,
                tool.name(),
                input,
                ticket
            ],
        )
        .map_err(storage)?;
    ensure(changed)
}

pub(crate) async fn plan(
    handle: String,
    scope: StudioToolScope,
    targets: Vec<String>,
    snapshots: Vec<String>,
) -> Result<StudioWorkStep> {
    let batch = Batch::new(Tool::Page, targets)?;
    local(handle, move |h, c| {
        let auth = tools::ToolAuthority::capture(h, c, Some(scope.clone()))?;
        let step = batch.decide(c, &scope, &snapshots)?.step;
        auth.check(h, c)?;
        Ok(step)
    })
    .await
}

pub(crate) async fn reserve(
    handle: String,
    scope: StudioToolScope,
    targets: Vec<String>,
    snapshots: Vec<String>,
    revision: String,
    approved: String,
) -> Result<String> {
    let batch = Batch::new(Tool::Page, targets)?;
    local(handle, move |h, c| {
        let auth = tools::ToolAuthority::capture(h, c, Some(scope.clone()))?;
        let step = batch.decide(c, &scope, &snapshots)?.step;
        if step.action == "unknown" {
            return Err(failure("WORK_UNCONFIRMED"));
        }
        if step.revision != revision || batch.inputs.get(step.slot as usize) != Some(&approved) {
            return Err(changed());
        }
        let ticket = batch.claim(c, &scope, &step)?;
        auth.check(h, c)?;
        Ok(ticket)
    })
    .await
}

pub(crate) async fn observe(
    handle: String,
    scope: StudioToolScope,
    ticket: String,
    target: String,
    observed: String,
) -> Result<()> {
    local(handle, move |h, c| {
        let auth = tools::ToolAuthority::capture(h, c, Some(scope.clone()))?;
        settle(c, &scope, Tool::Page, &target, &ticket, Some(&observed))?;
        auth.check(h, c)
    })
    .await
}

/// A single-use reservation for an isolated retest group. Only a matching
/// completion can close it. The caller also binds its device task in this tx.
#[cfg(target_os = "macos")]
pub(in crate::host) struct Retest {
    origin: StudioToolScope,
    authority: tools::ToolAuthority,
    input: String,
    token: String,
}

#[cfg(target_os = "macos")]
impl Retest {
    pub(in crate::host) fn start(
        h: &Host,
        c: &Connection,
        origin: StudioToolScope,
        input: String,
    ) -> Result<Self> {
        install(c)?;
        let authority = tools::ToolAuthority::capture(h, c, Some(origin.clone()))?;
        let batch = Batch::new(Tool::Retest, vec![input.clone()])?;
        let next = batch.decide(c, &origin, &[])?.step;
        if next.action != "retest" || next.remaining != 1 {
            return Err(changed());
        }
        let token = batch.claim(c, &origin, &next)?;
        authority.check(h, c)?;
        Ok(Self {
            origin,
            authority,
            input,
            token,
        })
    }

    pub(in crate::host) fn finish(self, h: &Host, c: &Connection, output: &str) -> Result<()> {
        self.authority.check(h, c)?;
        settle(
            c,
            &self.origin,
            Tool::Retest,
            &self.input,
            &self.token,
            Some(output),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn budget_is_per_goal_and_duplicate_inputs_do_not_create_more_slots() {
        for tool in [Tool::Page, Tool::Table, Tool::Aggregate] {
            let keys: Vec<_> = (0..tool.limit()).map(|n| digest([n as u8])).collect();
            assert!(Batch::new(tool, keys.clone()).is_ok());
            let mut excess = keys;
            excess.push(digest("extra"));
            assert!(Batch::new(tool, excess).is_err());
            assert!(Batch::new(tool, vec![]).is_err());
            assert!(Batch::new(tool, vec!["file:///not-a-digest".into()]).is_err());
            assert!(Batch::new(tool, vec![digest("a"), digest("a")]).is_err());
        }
    }

    #[test]
    fn completed_proofs_are_bounded_and_orphans_never_reopen_after_reordering() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let c = db(&root).unwrap();
        let id = insert(&c, "personal", "steps").unwrap();
        let scope = StudioToolScope {
            project_id: "personal".into(),
            project_revision: "r".into(),
            session_id: Some(id.clone()),
            session_revision: Some("v".into()),
        };
        let keys = vec![digest("first"), digest("missing"), digest("last")];
        let pages = Batch::new(Tool::Page, keys.clone()).unwrap();
        let mut snapshots = vec![String::new(); 3];
        let next = pages.decide(&c, &scope, &snapshots).unwrap().step;
        assert_eq!(next.remaining, 3);
        let token = pages.claim(&c, &scope, &next).unwrap();
        assert!(pages.claim(&c, &scope, &next).is_err());
        snapshots[0] = digest("result");
        settle(
            &c,
            &scope,
            Tool::Page,
            &keys[0],
            &token,
            Some(&snapshots[0]),
        )
        .unwrap();
        let second = pages.decide(&c, &scope, &snapshots).unwrap().step;
        assert_eq!((second.slot, second.remaining), (1, 2));
        pages.claim(&c, &scope, &second).unwrap();
        drop(c);
        let c = db(&root).unwrap();
        for n in 0u8..70 {
            let input = digest([n]);
            let page = Batch::new(Tool::Page, vec![input.clone()]).unwrap();
            let next = page.decide(&c, &scope, &[String::new()]).unwrap().step;
            let ticket = page.claim(&c, &scope, &next).unwrap();
            settle(
                &c,
                &scope,
                Tool::Page,
                &input,
                &ticket,
                Some(&digest("proof")),
            )
            .unwrap();
        }
        let size = || {
            c.query_row("SELECT count(*) FROM studio_work_v1", [], |r| {
                r.get::<_, i64>(0)
            })
            .unwrap()
        };
        assert!(size() <= 64);
        let reordered = Batch::new(Tool::Page, vec![keys[2].clone(), keys[1].clone()]).unwrap();
        let blocked = reordered
            .decide(&c, &scope, &[String::new(), String::new()])
            .unwrap()
            .step;
        assert_eq!(blocked.action, "unknown");
        assert!(reordered.claim(&c, &scope, &blocked).is_err());
        c.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [id])
            .unwrap();
        assert_eq!(size(), 0);
    }
}
