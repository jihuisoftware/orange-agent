//! A guided task is separate from automatic local execution and device plans.
//! It reserves one explicitly reviewed prompt per effect. Only a GET for the
//! original invocation can settle an interrupted peer request.
use super::*;
use crate::api::goals::{GoalAmendment, GoalAttempt, GoalGuide, GoalInputPreview};
use crate::api::owned_node::{OwnedReview, OwnedTask};
use crate::host::{gateway, owned_node};
use std::collections::HashSet;

fn uuid(s: &str) -> bool {
    Uuid::parse_str(s).is_ok_and(|id| id.get_version_num() == 4 && id.to_string() == s)
}
fn correction(g: &Goal) -> bool {
    g.delivery.as_ref().is_some_and(|d| d.original.is_some()) && g.outputs.len() < g.steps.len()
}
fn valid_steps(items: &[String]) -> bool {
    !items.is_empty()
        && items.len() <= 12
        && items.iter().enumerate().all(|(i, s)| {
            valid_text(s, 420)
                && s == s.trim()
                && !s.contains(['\r', '\n'])
                && !items[..i].contains(s)
        })
}

pub(super) fn valid(g: &Goal) -> bool {
    let Some(v) = &g.guide else { return true };
    let max = v.maximum_steps as usize;
    if g.execution.is_some()
        || planning::waiting(g)
        || !(1..=12).contains(&max)
        || !valid_steps(&g.steps)
        || g.steps.len() > max
        || g.proposal != g.steps.join("\n")
        || v.amendments.len() > 8
        || v.peer
            .as_ref()
            .is_some_and(|p| !uuid(p) || g.model_id.is_some())
        || v.attempts.len()
            > max + 1 + usize::from(g.delivery.as_ref().is_some_and(|d| d.rules.repair_once))
        || v.suggestion.as_ref().is_some_and(|s| !valid_text(s, 16384))
    {
        return false;
    }
    let mut revised = 0;
    for a in &v.amendments {
        let count = a.completed as usize;
        if count < revised
            || count > g.outputs.len()
            || count + a.replaced.len() > max
            || !valid_steps(&a.replaced)
        {
            return false;
        }
        revised = count;
    }
    let mut pending = None;
    let mut settled = 0;
    let mut replanned = false;
    let mut rejected = false;
    let mut ids = HashSet::new();
    for (i, a) in v.attempts.iter().enumerate() {
        if !uuid(&a.task)
            || !ids.insert(&a.task)
            || a.proof.is_some() != v.peer.is_some()
            || a.proof
                .as_ref()
                .is_some_and(|p| !orange_protocol::valid_digest(p))
            || !orange_protocol::valid_digest(&a.input_digest)
            || a.step as usize != settled + 1
            || a.step as usize > g.steps.len()
            || a.spans.len() > 16
            || a.spans.iter().filter(|s| s.pinned).count() > 1
            || a.spans.iter().any(|s| {
                context::source(g, s).is_none()
                    || if s.rejected {
                        a.kind != "repair" || s.step != a.step
                    } else {
                        s.step >= a.step
                    }
            })
        {
            return false;
        }
        match a.kind.as_str() {
            "step" if !rejected => (),
            "replan" if !replanned && !rejected && settled > 0 => replanned = true,
            "repair" if rejected && settled + 1 == g.steps.len() => (),
            _ => return false,
        }
        match a.state.as_str() {
            "completed" => {
                if a.kind == "replan" {
                    if v.suggestion.is_none() {
                        return false;
                    }
                } else if a.kind == "step"
                    && settled + 1 == g.steps.len()
                    && g.delivery.as_ref().is_some_and(|d| d.original.is_some())
                {
                    rejected = true;
                } else {
                    settled += 1;
                }
            }
            "pending" if i + 1 == v.attempts.len() => pending = Some(&a.task),
            "failed" | "cancelled" | "expired" | "deleted"
                if v.peer.is_some() && i + 1 == v.attempts.len() =>
            {
                ()
            }
            _ => return false,
        }
    }
    settled == g.outputs.len()
        && pending == g.pending.as_ref()
        && rejected == g.delivery.as_ref().is_some_and(|d| d.original.is_some())
        && (v.suggestion.is_none() || replanned)
}

fn ready(g: &Goal) -> Result<&GoalGuide> {
    let v = g.guide.as_ref().ok_or_else(conflict)?;
    if g.accepted
        || g.execution.is_some()
        || g.pending.is_some()
        || g.outputs.len() >= g.steps.len()
        || v.attempts.last().is_some_and(|a| a.state != "completed")
    {
        return Err(conflict());
    }
    Ok(v)
}

fn freeze(
    g: &mut Goal,
    steps: Vec<String>,
    peer: Option<String>,
    allow_device_repair: bool,
) -> Result<()> {
    if !g.steps.is_empty()
        || !g.outputs.is_empty()
        || g.pending.is_some()
        || g.guide.is_some()
        || g.accepted
        || g.execution.is_some()
        || planning::waiting(g)
        || !valid_steps(&steps)
    {
        return Err(conflict());
    }
    if allow_device_repair && (peer.is_none() || g.delivery.is_none()) {
        return Err(invalid());
    }
    if peer.is_some() {
        // A pre-existing local-only grant cannot become a peer grant.
        if g.delivery.as_ref().is_some_and(|d| d.rules.repair_once) {
            return Err(failure("GOAL_LOCAL_CORRECTION"));
        }
        if allow_device_repair {
            g.delivery.as_mut().ok_or_else(invalid)?.rules.repair_once = true;
        }
        gateway::allow_outbound(&g.objective)?;
        gateway::allow_outbound(&g.criterion)?;
        gateway::allow_outbound(&delivery::instruction(g)?)?;
        for s in &steps {
            gateway::allow_outbound(s)?;
        }
        // A planning-only local call was already settled. No output of an
        // approved writing step can ever be moved between engines.
        g.model_id = None;
    }
    g.guide = Some(GoalGuide {
        maximum_steps: steps.len() as u32,
        peer,
        amendments: vec![],
        attempts: vec![],
        suggestion: None,
    });
    g.proposal = steps.join("\n");
    g.steps = steps;
    Ok(())
}

pub(crate) async fn start(
    handle: String,
    id: String,
    revision: String,
    steps: Vec<String>,
    peer: Option<String>,
    allow_device_repair: bool,
) -> Result<Goal> {
    origin::scoped(handle, id, move |c, id| {
        if let Some(p) = &peer {
            planning::paired(c, p)?;
        }
        change(c, id, &revision, |g| {
            freeze(g, steps, peer, allow_device_repair)
        })
    })
    .await
}

fn amend(g: &mut Goal, remaining: Vec<String>) -> Result<()> {
    let v = ready(g)?;
    let n = g.outputs.len();
    if correction(g)
        || v.amendments.len() >= 8
        || remaining.is_empty()
        || n + remaining.len() > v.maximum_steps as usize
        || g.steps[n..] == remaining
    {
        return Err(failure("GOAL_TAIL"));
    }
    if v.peer.is_some() {
        for s in &remaining {
            gateway::allow_outbound(s)?;
        }
    }
    let mut next = g.steps[..n].to_vec();
    next.extend(remaining);
    if !valid_steps(&next) {
        return Err(failure("GOAL_TAIL"));
    }
    g.guide
        .as_mut()
        .ok_or_else(conflict)?
        .amendments
        .push(GoalAmendment {
            completed: n as u32,
            replaced: g.steps[n..].to_vec(),
        });
    g.steps = next;
    g.proposal = g.steps.join("\n");
    Ok(())
}
pub(crate) async fn revise(
    handle: String,
    id: String,
    revision: String,
    remaining: Vec<String>,
) -> Result<Goal> {
    origin::scoped(handle, id, move |c, id| {
        change(c, id, &revision, |g| amend(g, remaining))
    })
    .await
}

fn build(g: &Goal, pin: &str, replan: bool) -> Result<GoalInputPreview> {
    let v = ready(g)?;
    let n = g.outputs.len();
    let kind = if replan {
        if n == 0
            || correction(g)
            || v.attempts.iter().any(|a| a.kind == "replan")
            || v.amendments.len() >= 8
        {
            return Err(conflict());
        }
        "replan"
    } else if correction(g) {
        "repair"
    } else {
        "step"
    };
    let compose = |refs: &str| -> Result<String> {
        if !replan {
            return step_prompt(g, n, &g.steps[n], refs);
        }
        Ok(format!(
            "Revise the remaining writing plan in the task language. {} steps already complete. Do not repeat them. Return 1 to {} short numbered instructions only, one per line. Last step must deliver the finished text. No tools or web.\nTask: {}{}\nReconsider the next step: {}\nRequired final text: {}",
            n,
            v.maximum_steps as usize - n,
            g.objective,
            refs,
            g.steps[n],
            g.criterion
        ))
    };
    let base = compose("")?;
    let (refs, spans) =
        context::assemble(g, &g.steps[n], context::MAX.saturating_sub(base.len()), pin)?;
    let question = compose(&refs)?;
    if question.len() > context::MAX {
        return Err(failure("CHAT_LIMIT"));
    }
    if v.peer.is_some() {
        gateway::allow_outbound(&question)?;
    }
    let digest = orange_protocol::request_digest(
        "guided-text-v1",
        &(&g.id, &g.revision, &v.peer, kind, &question, &spans),
    )
    .map_err(storage)?;
    Ok(GoalInputPreview {
        question,
        digest,
        kind: kind.into(),
        spans,
        device_review: None,
    })
}

pub(crate) struct Link {
    id: String,
    revision: String,
    peer: String,
    pin: String,
    replan: bool,
    digest: String,
}

pub(crate) async fn preview(
    handle: String,
    id: String,
    revision: String,
    pin: String,
    replan: bool,
) -> Result<GoalInputPreview> {
    let g = load_revision(handle.clone(), id.clone(), revision.clone()).await?;
    let mut value = build(&g, &pin, replan)?;
    if let Some(peer) = ready(&g)?.peer.clone() {
        let link = Link {
            id,
            revision,
            peer: peer.clone(),
            pin,
            replan,
            digest: value.digest.clone(),
        };
        let review = owned_node::review_goal_step(
            handle.clone(),
            peer.clone(),
            value.question.clone(),
            link,
        )
        .await?;
        if review.model_sha256 != owned_node::QWEN35_9B
            || review.backend != "nvidia-llama.cpp"
            || review.peer != peer
        {
            owned_node::discard(handle, review.review_id).await?;
            return Err(failure("GOAL_DEVICE_CHANGED"));
        }
        value.device_review = Some(review);
    }
    Ok(value)
}

fn reserve(
    g: &mut Goal,
    value: GoalInputPreview,
    task: String,
    approval: Option<String>,
) -> Result<()> {
    let v = g.guide.as_mut().ok_or_else(conflict)?;
    if v.attempts.iter().any(|a| a.task == task)
        || g.planning.as_ref().is_some_and(|p| p.task == task)
    {
        return Err(conflict());
    }
    v.attempts.push(GoalAttempt {
        step: g.outputs.len() as u32 + 1,
        task: task.clone(),
        kind: value.kind,
        proof: approval,
        spans: value.spans,
        input_digest: value.digest,
        state: "pending".into(),
    });
    g.pending = Some(task);
    Ok(())
}

impl Link {
    pub(in crate::host) fn reserve_checked(
        self,
        host: &Host,
        tx: &rusqlite::Transaction<'_>,
        view: &OwnedReview,
    ) -> Result<()> {
        origin::check(host, tx, &self.id)?;
        super::super::resources::before_dispatch(tx)?;
        if view.peer != self.peer
            || view.model_sha256 != owned_node::QWEN35_9B
            || view.backend != "nvidia-llama.cpp"
            || view.output_limit != Some(256)
            || view.endpoint != planning::paired(tx, &self.peer)?
            || view.network_review != owned_node::network::admission_path(tx, &self.peer)?.0
        {
            return Err(failure("GOAL_DEVICE_CHANGED"));
        }
        change_in(tx, &self.id, &self.revision, |g| {
            if ready(g)?.peer.as_ref() != Some(&self.peer) {
                return Err(conflict());
            }
            let value = build(g, &self.pin, self.replan)?;
            if value.digest != self.digest
                || view.question.as_deref() != Some(value.question.as_str())
            {
                return Err(conflict());
            }
            reserve(g, value, view.review_id.clone(), Some(view.digest.clone()))
        })?;
        Ok(())
    }
}

fn settle(g: &mut Goal, task: &str, output: String) -> Result<()> {
    if g.pending.as_deref() != Some(task) {
        return Err(conflict());
    }
    let text = output.trim().to_owned();
    if !valid_text(&text, 16384) {
        return Err(invalid());
    }
    let v = g.guide.as_mut().ok_or_else(conflict)?;
    let entry = v
        .attempts
        .last_mut()
        .filter(|a| a.task == task && a.state == "pending")
        .ok_or_else(conflict)?;
    entry.state = "completed".into();
    g.pending = None;
    if entry.kind == "replan" {
        v.suggestion = Some(text);
    } else {
        delivery::finish(g, text);
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn execute(
    handle: String,
    id: String,
    revision: String,
    pin: String,
    replan: bool,
    digest: String,
    request: String,
    model: String,
) -> Result<Goal> {
    let (req, selected) = (request.clone(), model.clone());
    let (saved, question) = origin::scoped(handle.clone(), id, move |c, id| {
        super::super::resources::before_dispatch(c)?;
        let mut prompt = String::new();
        let saved = change(c, id, &revision, |g| {
            if ready(g)?.peer.is_some() {
                return Err(conflict());
            }
            if g.model_id.as_ref().is_some_and(|m| m != &selected) {
                return Err(failure("CHAT_MODEL_CHANGED"));
            }
            let value = build(g, &pin, replan)?;
            if value.digest != digest {
                return Err(conflict());
            }
            prompt = value.question.clone();
            g.model_id = Some(selected);
            reserve(g, value, req, None)
        })?;
        Ok((saved, prompt))
    })
    .await?;
    let output = chat::answer(handle.clone(), request.clone(), model, vec![], question).await?;
    origin::scoped(handle, saved.id, move |c, id| {
        change(c, id, &saved.revision, |g| settle(g, &request, output))
    })
    .await
}

fn receipt<'a>(g: &'a Goal, task: &str) -> Result<(&'a str, &'a str)> {
    let guide = g.guide.as_ref().ok_or_else(conflict)?;
    let attempt = guide
        .attempts
        .last()
        .filter(|a| a.task == task && a.state == "pending" && g.pending.as_deref() == Some(task))
        .ok_or_else(conflict)?;
    Ok((
        guide.peer.as_deref().ok_or_else(conflict)?,
        attempt.proof.as_deref().ok_or_else(conflict)?,
    ))
}

fn receive(c: &mut Connection, id: &str, revision: &str, row: OwnedTask, now: i64) -> Result<Goal> {
    let tx = c.transaction().map_err(storage)?;
    let original = read(&tx, id)?;
    let (peer, proof) = receipt(&original, &row.id)?;
    if original.revision != revision
        || peer != row.peer
        || proof != row.approval
        || row.pool_model.is_some()
    {
        return Err(conflict());
    }
    planning::paired(&tx, peer)?;
    let matches=tx.query_row("SELECT EXISTS(SELECT 1 FROM owned_tasks WHERE peer=? AND id=? AND approval=? AND phase=?)",
        params![peer,row.id,proof,row.phase],|r|r.get::<_,bool>(0)).map_err(storage)?;
    if !matches {
        return Err(conflict());
    }
    if matches!(
        row.phase.as_str(),
        "running" | "waiting_gpu" | "unknown" | "cancelling" | "unconfirmed"
    ) && row.result.is_none()
    {
        return Ok(original);
    }
    let saved = change_in(&tx, id, revision, |g| {
        match (row.phase.as_str(), row.result) {
            ("completed", Some(text))
                if row
                    .expires_unix
                    .as_deref()
                    .and_then(|s| s.parse::<i64>().ok())
                    .is_some_and(|v| v > now) =>
            {
                settle(g, &row.id, text)
            }
            ("expired" | "deleted" | "failed" | "cancelled", None) => {
                g.guide
                    .as_mut()
                    .and_then(|v| v.attempts.last_mut())
                    .ok_or_else(conflict)?
                    .state = row.phase;
                g.pending = None;
                Ok(())
            }
            _ => Err(failure("GOAL_DEVICE_UNKNOWN")),
        }
    })?;
    tx.commit().map_err(storage)?;
    Ok(saved)
}
pub(crate) async fn sync(
    handle: String,
    id: String,
    revision: String,
    task: String,
) -> Result<Goal> {
    let g = load_revision(handle.clone(), id.clone(), revision.clone()).await?;
    let (peer, _) = receipt(&g, &task)?;
    let row = owned_node::task(
        handle.clone(),
        peer.into(),
        task.clone(),
        owned_node::Action::Read,
    )
    .await?;
    if row.id != task {
        return Err(conflict());
    }
    origin::scoped(handle, id, move |c, id| {
        receive(c, id, &revision, row, runs::now()?)
    })
    .await
}

#[cfg(test)]
mod tests;
