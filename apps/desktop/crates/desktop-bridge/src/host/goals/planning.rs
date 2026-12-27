//! A personal device may propose text steps. Only the user can adopt or
//! execute them. The original question and task use a single transaction.
use super::*;
use crate::api::goals::{GoalPlanningPreview, GoalPlanningReceipt};
use crate::api::owned_node::{OwnedReview, OwnedTask};
use crate::host::{gateway, owned_node};
use owned_node::QWEN35_9B;

const GPU: &str = "nvidia-llama.cpp";
const LIMIT_TOKENS: u32 = 256;

pub(super) fn waiting(g: &Goal) -> bool {
    g.planning.as_ref().is_some_and(|p| p.state == "pending")
}

pub(super) fn valid(g: &Goal) -> bool {
    let Some(b) = &g.planning else {
        return true;
    };
    let uuid4 =
        |v: &str| Uuid::parse_str(v).is_ok_and(|k| k.get_version_num() == 4 && k.to_string() == v);
    if !orange_protocol::valid_digest(&b.proof) || !uuid4(&b.task) || !uuid4(&b.peer) {
        return false;
    }
    match b.state.as_str() {
        "pending" => {
            g.pending.as_ref() == Some(&b.task)
                && g.model_id.is_none()
                && g.steps.is_empty()
                && g.outputs.is_empty()
                && g.proposal.is_empty()
                && !g.accepted
        }
        "completed" | "expired" | "failed" | "cancelled" | "deleted" | "detached" => {
            g.pending.as_ref() != Some(&b.task)
        }
        _ => false,
    }
}

fn question(g: &Goal) -> Result<String> {
    if g.accepted
        || g.execution.is_some()
        || g.planning.is_some()
        || g.pending.is_some()
        || !g.proposal.is_empty()
        || !g.steps.is_empty()
        || !g.outputs.is_empty()
        || g.model_id.is_some()
    {
        return Err(conflict());
    }
    gateway::allow_outbound(&g.objective)?;
    // prompt() for a goal with no steps uses the objective only. In
    // particular, never append the local criterion or a linked memory.
    let text = prompt(g)?;
    gateway::allow_outbound(&text)?;
    Ok(text)
}

pub(super) fn paired(c: &Connection, peer: &str) -> Result<String> {
    c.query_row(
        "SELECT endpoint FROM owned_peers WHERE peer=? AND state='ready'
        AND model_sha256=? AND backend=?",
        params![peer, QWEN35_9B, GPU],
        |r| r.get(0),
    )
    .optional()
    .map_err(storage)?
    .ok_or_else(|| failure("GOAL_DEVICE_CHANGED"))
}

pub(crate) struct Link {
    id: String,
    revision: String,
    peer: String,
    route: Option<String>,
}

pub(crate) async fn preview(
    handle: String,
    id: String,
    revision: String,
    peer: String,
) -> Result<GoalPlanningPreview> {
    let (text, link, path_label) = origin::scoped(handle.clone(), id, move |c, id| {
        let g = read(c, id)?;
        if g.revision != revision {
            return Err(conflict());
        }
        let text = question(&g)?;
        paired(c, &peer)?;
        let (route, label) = owned_node::network::admission_path(c, &peer)?;
        Ok((
            text,
            Link {
                id: id.into(),
                revision,
                peer,
                route,
            },
            label,
        ))
    })
    .await?;
    let review = owned_node::review_goal_plan(handle, link.peer.clone(), text, link).await?;
    Ok(GoalPlanningPreview { review, path_label })
}

impl Link {
    pub(in crate::host) fn reserve_checked(
        self,
        host: &Host,
        tx: &rusqlite::Transaction<'_>,
        v: &OwnedReview,
    ) -> Result<()> {
        origin::check(host, tx, &self.id)?;
        self.reserve(tx, v)
    }
    fn reserve(self, tx: &rusqlite::Transaction<'_>, v: &OwnedReview) -> Result<()> {
        crate::host::resources::before_dispatch(tx)?;
        if v.peer != self.peer
            || v.backend != GPU
            || v.model_sha256 != QWEN35_9B
            || v.output_limit != Some(LIMIT_TOKENS)
            || v.endpoint != paired(tx, &self.peer)?
            || owned_node::network::admission_path(tx, &self.peer)?.0 != self.route
        {
            return Err(failure("GOAL_DEVICE_CHANGED"));
        }
        change_in(tx, &self.id, &self.revision, |g| {
            if v.question.as_deref() != Some(question(g)?.as_str()) {
                return Err(conflict());
            }
            g.planning = Some(GoalPlanningReceipt {
                task: v.review_id.clone(),
                peer: self.peer,
                proof: v.digest.clone(),
                state: "pending".into(),
            });
            g.pending = Some(v.review_id.clone());
            Ok(())
        })?;
        Ok(())
    }
}

fn pending<'a>(g: &'a Goal, task: &str) -> Result<&'a GoalPlanningReceipt> {
    g.planning
        .as_ref()
        .filter(|r| r.state == "pending" && r.task == task && g.pending.as_ref() == Some(&r.task))
        .ok_or_else(conflict)
}

fn settle(c: &mut Connection, id: &str, revision: &str, row: OwnedTask, now: i64) -> Result<Goal> {
    let tx = c.transaction().map_err(storage)?;
    let g = read(&tx, id)?;
    let p = pending(&g, &row.id)?;
    if g.revision != revision
        || p.peer != row.peer
        || p.proof != row.approval
        || row.pool_model.is_some()
    {
        return Err(conflict());
    }
    paired(&tx, &p.peer)?;
    let matches:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM owned_tasks WHERE peer=? AND id=? AND approval=? AND phase=?)",
        params![p.peer,p.task,p.proof,row.phase],|r|r.get(0)).map_err(storage)?;
    if !matches {
        return Err(conflict());
    }
    let text = match (row.phase.as_str(), row.result.as_deref()) {
        ("running" | "waiting_gpu", None) => return Ok(g),
        ("completed", Some(text))
            if valid_text(text, 16384)
                && row
                    .expires_unix
                    .as_deref()
                    .and_then(|v| v.parse::<i64>().ok())
                    .is_some_and(|v| v > now) =>
        {
            text.trim()
        }
        ("expired" | "failed" | "cancelled" | "deleted", None) => "",
        _ => return Err(failure("GOAL_DEVICE_UNKNOWN")),
    };
    let next = change_in(&tx, id, revision, |g| {
        pending(g, &row.id)?;
        g.pending = None;
        g.proposal = text.to_owned();
        g.planning.as_mut().ok_or_else(conflict)?.state = row.phase.clone();
        Ok(())
    })?;
    tx.commit().map_err(storage)?;
    Ok(next)
}

pub(crate) async fn sync(
    handle: String,
    id: String,
    revision: String,
    task: String,
) -> Result<Goal> {
    let g = load_revision(handle.clone(), id.clone(), revision.clone()).await?;
    let p = pending(&g, &task)?;
    let row = owned_node::task(
        handle.clone(),
        p.peer.clone(),
        task,
        owned_node::Action::Read,
    )
    .await?;
    origin::scoped(handle, id, move |c, id| {
        settle(c, id, &revision, row, runs::now()?)
    })
    .await
}

pub(crate) async fn detach(
    handle: String,
    id: String,
    revision: String,
    task: String,
) -> Result<Goal> {
    origin::scoped(handle, id, move |c, id| {
        change(c, id, &revision, |g| {
            pending(g, &task)?;
            g.planning.as_mut().ok_or_else(conflict)?.state = "detached".into();
            g.pending = None;
            Ok(())
        })
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recover_approved_plan_once_without_exposing_checks_or_approving_execution() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let mut c = db(&root).unwrap();
        c.execute_batch("CREATE TABLE owned_peers(peer TEXT PRIMARY KEY,device TEXT,endpoint TEXT,backend TEXT,model_sha256 TEXT,state TEXT);
            CREATE TABLE owned_tasks(id TEXT PRIMARY KEY,peer TEXT,approval TEXT,phase TEXT);
            CREATE TABLE owned_network(peer TEXT, request_id TEXT,secret BLOB,state TEXT,snapshot TEXT);").unwrap();
        let peer = key();
        c.execute(
            "INSERT INTO owned_peers VALUES(?,'device','endpoint',?,?,'ready')",
            params![peer, GPU, QWEN35_9B],
        )
        .unwrap();
        let g = insert(&mut c, "write a brief".into(), "private-check".into()).unwrap();
        let text = question(&g).unwrap();
        assert!(!text.contains(&g.criterion));
        let mut private = g.clone();
        private.objective = "[仅本机] never send".into();
        assert_eq!(question(&private).unwrap_err().code, "TEXT_LOCAL_ONLY");
        let link = || Link {
            id: g.id.clone(),
            revision: g.revision.clone(),
            peer: peer.clone(),
            route: None,
        };
        let now = runs::now().unwrap();
        let v = OwnedReview {
            path_label: Some("局域网".into()),
            network_review: None,
            review_id: key(),
            peer: peer.clone(),
            device: "device".into(),
            endpoint: "endpoint".into(),
            backend: GPU.into(),
            model_sha256: QWEN35_9B.into(),
            question: Some(text),
            output_limit: Some(256),
            digest: "b".repeat(64),
            expires_unix: (now + 50).to_string(),
        };
        let tx = c.transaction().unwrap();
        let mut other = v.clone();
        other.question = Some("different".into());
        assert!(link().reserve(&tx, &other).is_err());
        link().reserve(&tx, &v).unwrap();
        tx.rollback().unwrap();
        assert!(read(&c, &g.id).unwrap().planning.is_none());
        let tx = c.transaction().unwrap();
        link().reserve(&tx, &v).unwrap();
        tx.execute(
            "INSERT INTO owned_tasks VALUES(?,?,?,'completed')",
            params![v.review_id, peer, v.digest],
        )
        .unwrap();
        tx.commit().unwrap();
        drop(c);
        let mut c = db(&root).unwrap();
        let mut stored = read(&c, &g.id).unwrap();
        assert!(waiting(&stored));
        assert!(question(&stored).is_err());
        assert!(
            begin(
                &mut stored,
                &key(),
                format!("local-{}", "a".repeat(64)),
                true
            )
            .is_err()
        );
        assert!(device_draft(&c, &g.id, &stored.revision, 4).is_err());
        let answer = OwnedTask {
            id: v.review_id.clone(),
            peer: peer.clone(),
            approval: v.digest.clone(),
            phase: "completed".into(),
            result: Some("1. Outline\n2. Draft".into()),
            expires_unix: Some((now + 80).to_string()),
            pool_model: None,
        };
        let mut wrong = answer.clone();
        wrong.approval = "c".repeat(64);
        assert!(settle(&mut c, &g.id, &stored.revision, wrong, now).is_err());
        assert!(settle(&mut c, &g.id, &stored.revision, answer.clone(), now + 81).is_err());
        c.execute("UPDATE owned_peers SET state='revoked'", [])
            .unwrap();
        assert!(settle(&mut c, &g.id, &stored.revision, answer.clone(), now).is_err());
        c.execute("UPDATE owned_peers SET state='ready'", [])
            .unwrap();
        let final_goal = settle(&mut c, &g.id, &stored.revision, answer.clone(), now).unwrap();
        assert!(
            final_goal.steps.is_empty() && final_goal.outputs.is_empty() && !final_goal.accepted
        );
        assert!(final_goal.pending.is_none() && final_goal.model_id.is_none());
        assert_eq!(final_goal.proposal, "1. Outline\n2. Draft");
        assert_eq!(
            device_draft(&c, &g.id, &final_goal.revision, 4)
                .unwrap()
                .len(),
            2
        );
        assert!(settle(&mut c, &g.id, &stored.revision, answer, now).is_err());
    }
}
