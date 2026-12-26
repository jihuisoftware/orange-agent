//! Each approved step sends just one selected declaration and one instruction.
//! The owned-task intent and the repair reservation commit in the same transaction.
use super::*;
use crate::api::owned_node::OwnedTask;
use crate::host::{gateway, owned_node, studio};
use orange_agent_adapter::Engine;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Binding {
    pub(super) peer: String,
    pub(super) pending: Option<Claim>,
}

#[derive(Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(super) struct Claim {
    index: usize,
    pub(super) task: String,
    proof: String,
    question_hash: String,
}

impl Binding {
    pub(super) fn new(peer: &str) -> Self {
        Self {
            peer: peer.into(),
            pending: None,
        }
    }
    pub(super) fn validate(&self, steps: &[Item]) -> Result<()> {
        let mut uncertain = steps
            .iter()
            .enumerate()
            .filter(|(_, s)| matches!(s.phase, Phase::Unconfirmed));
        let index = uncertain.next().map(|(i, _)| i);
        if Uuid::parse_str(&self.peer).is_err()
            || uncertain.next().is_some()
            || index != self.pending.as_ref().map(|p| p.index)
            || self.pending.as_ref().is_some_and(|p| {
                Uuid::parse_str(&p.task).is_err()
                    || !orange_protocol::valid_digest(&p.proof)
                    || !orange_protocol::valid_digest(&p.question_hash)
            })
        {
            return Err(stale());
        }
        Ok(())
    }
    pub(super) fn pin(&self, c: &Connection) -> Result<String> {
        let device: String = c
            .query_row(
                "SELECT device FROM owned_peers WHERE peer=? AND state='ready'
             AND backend='nvidia-llama.cpp' AND model_sha256=?",
                params![self.peer, owned_node::QWEN35_9B],
                |r| r.get(0),
            )
            .optional()
            .map_err(storage)?
            .ok_or_else(|| failure("REPAIR_DEVICE_CHANGED"))?;
        let profile = Engine::Codex.text_profile();
        Engine::Codex
            .verify_text_profile(&profile)
            .map_err(|_| failure("CODEX_UNAVAILABLE"))?;
        Ok(digest(format!(
            "device-batch-v1:{}:{device}:{}:{profile}",
            self.peer,
            owned_node::QWEN35_9B
        )))
    }
}

fn question(choice: &Choice) -> Result<String> {
    if !goal_valid(&choice.goal) || !original_valid(&choice.before) {
        return Err(invalid());
    }
    let line = format!(
        "Correct this Dart function. Preserve its exact signature. Return only the complete declaration on one line, ending with a semicolon. No Markdown or explanation. Use a simple expression involving parameters and operators only.\nRequirement: {}\nOriginal: {}",
        choice.goal,
        block::canonical(&choice.before)
    );
    gateway::allow_outbound(&line)?;
    Ok(line)
}

fn target(batch: &Batch) -> Result<&Binding> {
    batch.device.as_ref().ok_or_else(stale)
}
struct Snapshot {
    batch: Batch,
    files: Files,
    report: Report,
    grant: WorkspaceGrant,
}
fn snapshot(h: &Host, rt: &Runtime, c: &Connection, cmd: &Command) -> Result<Snapshot> {
    if cmd.request_id.is_some() || cmd.model_id.is_some() || cmd.device_peer.is_some() {
        return Err(invalid());
    }
    let (binding, report, grant) = metadata(h, c, &cmd.context)?;
    let (rev, batch) = read(c, &cmd.context)?.ok_or_else(stale)?;
    if rev != cmd.revision || batch.binding != binding || target(&batch)?.pin(c)? != batch.model {
        return Err(stale());
    }
    batch.validate()?;
    let files = inputs(rt, &grant, &report)?;
    Ok(Snapshot {
        batch,
        files,
        report,
        grant,
    })
}

impl Snapshot {
    // Stage a claim only on a private copy until the owned-node confirmation.
    fn stage(&mut self, cmd: &Command) -> Result<(usize, String)> {
        if !matches!(
            cmd.action.as_str(),
            "step" | "retry" | "revise" | "feedback"
        ) {
            return Err(invalid());
        }
        if target(&self.batch)?.pending.is_some() {
            return Err(failure("REPAIR_PENDING"));
        }
        let view = self
            .batch
            .view(cmd.revision.clone(), &self.files, cmd.action == "feedback")?;
        let (i, choice) = reserve_choice(&mut self.batch, cmd, &view, &self.report, &self.files)?;
        let text = question(&choice)?;
        self.batch.steps[i].goal = choice.goal;
        Ok((i, text))
    }
    fn original(&self, rev: &str) -> Result<(String, Claim, String)> {
        let target = target(&self.batch)?;
        let claim = target.pending.clone().ok_or_else(stale)?;
        let view = self.batch.view(rev.into(), &self.files, false)?;
        let text = question(&view.steps.get(claim.index).ok_or_else(stale)?.choice)?;
        if digest(text.as_bytes()) != claim.question_hash {
            return Err(stale());
        }
        Ok((target.peer.clone(), claim, text))
    }
}

pub(in crate::host) struct PendingStep {
    command: Command,
    index: usize,
    question_hash: String,
}

impl PendingStep {
    pub(in crate::host) fn reserve(
        &self,
        h: &Host,
        rt: &Runtime,
        c: &Connection,
        v: &OwnedReview,
    ) -> Result<()> {
        let cmd = &self.command;
        let mut current = snapshot(h, rt, c, cmd)?;
        let (index, text) = current.stage(cmd)?;
        if self.index != index
            || self.question_hash != digest(text.as_bytes())
            || v.question.as_deref() != Some(&text)
            || v.output_limit != Some(128)
            || v.model_sha256 != owned_node::QWEN35_9B
            || v.peer != target(&current.batch)?.peer
        {
            return Err(stale());
        }
        resources::before_dispatch(c)?;
        current.batch.device.as_mut().ok_or_else(stale)?.pending = Some(Claim {
            index,
            task: v.review_id.clone(),
            proof: v.digest.clone(),
            question_hash: self.question_hash.clone(),
        });
        current.batch.validate()?;
        save(c, &cmd.context, &cmd.revision, &current.batch)?;
        if current.grant.is_revoked() {
            return Err(stale());
        }
        Ok(())
    }
}

pub(crate) async fn review(handle: String, mut command: Command) -> Result<OwnedReview> {
    command.context.objective = "codex-batch-v1".into();
    let owner = handle.clone();
    let (peer, text, step, grant) = crate::actor::call(handle.clone(), move |registry, rt| {
        let h = registry.current(&owner)?;
        let mut current = snapshot(h, rt, &db(&h.root)?, &command)?;
        let (index, text) = current.stage(&command)?;
        let step = PendingStep {
            command,
            index,
            question_hash: digest(text.as_bytes()),
        };
        Ok((
            target(&current.batch)?.peer.clone(),
            text,
            step,
            current.grant,
        ))
    })
    .await?;
    gateway::deferred(&handle, &text, 3000).await?;
    if grant.is_revoked() {
        return Err(stale());
    }
    let view = owned_node::review_batch_step(handle.clone(), peer, text, step).await?;
    if grant.is_revoked() {
        owned_node::discard(handle, view.review_id).await?;
        return Err(stale());
    }
    Ok(view)
}

fn settle(batch: &mut Batch, view: &View, claim: &Claim, row: &OwnedTask) -> Result<()> {
    let owner = target(batch)?;
    if owner.pending.as_ref() != Some(claim)
        || row.peer != owner.peer
        || row.id != claim.task
        || row.approval != claim.proof
    {
        return Err(stale());
    }
    let step = batch.steps.get_mut(claim.index).ok_or_else(stale)?;
    if !matches!(step.phase, Phase::Unconfirmed) {
        return Err(stale());
    }
    step.phase = match (row.phase.as_str(), row.result.as_deref()) {
        ("completed", Some(answer)) => {
            let before = &view.steps.get(claim.index).ok_or_else(stale)?.choice.before;
            suffix(before, answer)
                .filter(|_| agent::bounded(before, answer.trim()))
                .map_or(Phase::Invalid, Phase::Proposed)
        }
        ("cancelled" | "failed" | "expired", None) => Phase::Invalid,
        _ => return Err(failure("REPAIR_PENDING")),
    };
    batch.device.as_mut().ok_or_else(stale)?.pending = None;
    batch.validate()
}

// No POST, alternate peer, model fallback or retry grant on this path.
pub(super) async fn sync(handle: String, cmd: Command) -> Result<View> {
    let owner = handle.clone();
    let (cmd, peer, claim, text, grant) =
        crate::actor::call(handle.clone(), move |registry, rt| {
            let h = registry.current(&owner)?;
            let current = snapshot(h, rt, &db(&h.root)?, &cmd)?;
            let (peer, claim, text) = current.original(&cmd.revision)?;
            Ok((cmd, peer, claim, text, current.grant))
        })
        .await?;
    let row = owned_node::task(
        handle.clone(),
        peer,
        claim.task.clone(),
        owned_node::Action::Read,
    )
    .await?;
    if row.id != claim.task || row.approval != claim.proof || grant.is_revoked() {
        return Err(stale());
    }
    if row.phase == "completed" {
        let answer = row.result.as_deref().ok_or_else(stale)?;
        tokio::select! {
            biased;
            _=async {while !grant.is_revoked(){tokio::time::sleep(Duration::from_millis(75)).await}}=>return Err(stale()),
            result=studio::codex_turn::recover(text,&claim.task,answer)=>result?,
        }
    }
    let owner = handle.clone();
    crate::actor::call(handle, move |registry, rt| {
        let h=registry.current(&owner)?;
        let mut conn=db(&h.root)?;
        let tx=conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate).map_err(storage)?;
        let mut current=snapshot(h,rt,&tx,&cmd)?;
        let view=current.batch.view(cmd.revision.clone(),&current.files,false)?;
        let matches:bool=tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM owned_tasks WHERE id=? AND peer=? AND phase=? AND approval=?)",
            params![row.id,row.peer,row.phase,row.approval], |r|r.get(0)
        ).map_err(storage)?;
        if !matches || current.grant.is_revoked(){return Err(stale());}
        if matches!(row.phase.as_str(),"running"|"waiting_gpu"){return Ok(view);}
        let at=runs::now()?;
        if row.phase=="completed" && row.expires_unix.as_deref().and_then(|s|s.parse::<i64>().ok())
            .is_none_or(|when|when<=at) {return Err(stale());}
        settle(&mut current.batch,&view,&claim,&row)?;
        let rev=save(&tx,&cmd.context,&cmd.revision,&current.batch)?;
        let next=current.batch.view(rev,&current.files,false)?;
        if current.grant.is_revoked(){return Err(stale());}
        tx.commit().map_err(storage)?;
        Ok(next)
    }).await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pending() -> (Batch, View, Claim, OwnedTask) {
        let before = "int sum(int x, int y) => x - y;";
        let choice = Choice {
            path: "lib/private-path.dart".into(),
            goal: "Return the sum".into(),
            before: before.into(),
            sha256: digest(before),
        };
        let text = question(&choice).expect("preview");
        assert!(text.contains(before) && !text.contains("private-path"));
        let files = Files::from([(choice.path.clone(), choice.before.clone())]);
        let mut batch = Batch::new("test".into(), "pin".into(), &[choice], &files).expect("batch");
        let peer = Uuid::new_v4().to_string();
        batch.device = Some(Binding::new(&peer));
        batch.reserve(0, "step", None, false).expect("claim");
        let claim = Claim {
            index: 0,
            task: Uuid::new_v4().to_string(),
            proof: digest("proof"),
            question_hash: digest(text),
        };
        batch.device.as_mut().expect("paired").pending = Some(claim.clone());
        let bytes = serde_json::to_vec(&batch).expect("journal");
        assert!(!String::from_utf8_lossy(&bytes).contains(before));
        let batch: Batch = serde_json::from_slice(&bytes).expect("restart");
        let view = batch.view("rev".into(), &files, false).expect("pending");
        let task = OwnedTask {
            peer,
            id: claim.task.clone(),
            approval: claim.proof.clone(),
            pool_model: None,
            phase: "completed".into(),
            result: Some("int sum(int x, int y) => x + y;".into()),
            expires_unix: None,
        };
        (batch, view, claim, task)
    }

    #[test]
    fn a_device_claim_locks_budget_until_its_exact_receipt_arrives() {
        let (mut b, v, k, r) = pending();
        assert!(b.reserve(0, "retry", None, false).is_err());
        for mut other in [r.clone(), r.clone(), r.clone()].into_iter().enumerate() {
            match other.0 {
                0 => other.1.approval = digest("other"),
                1 => other.1.peer = Uuid::new_v4().to_string(),
                _ => {
                    other.1.phase = "unknown".into();
                    other.1.result = None;
                }
            }
            assert!(settle(&mut b, &v, &k, &other.1).is_err());
            assert_eq!(b.used(), 1);
            assert!(b.reserve(0, "retry", None, false).is_err());
        }
        settle(&mut b, &v, &k, &r).expect("settle");
        assert!(settle(&mut b, &v, &k, &r).is_err());
        assert!(matches!(b.steps[0].phase, Phase::Proposed(_)));
        assert_eq!(b.used(), 1);
    }
    #[test]
    fn device_text_cannot_change_scope_or_invoke_tools() {
        for line in [
            "int sum(int x, int y) => exit(0);",
            "int changed(int x, int y) => x + y;",
            "int sum(int x, int y) => x; run();",
        ] {
            let (mut b, v, k, mut r) = pending();
            r.result = Some(line.into());
            settle(&mut b, &v, &k, &r).expect("record rejection");
            assert!(matches!(b.steps[0].phase, Phase::Invalid));
            assert_eq!(b.used(), 1);
        }
        let (_, mut v, _, _) = pending();
        v.steps[0].choice.goal = "[仅本机] private".into();
        assert!(question(&v.steps[0].choice).is_err());
    }
}
