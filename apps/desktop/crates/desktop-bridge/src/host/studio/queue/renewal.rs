//! Re-approve an expired job only before its first dispatch. The ticket and
//! its digest are volatile. Reopening the host cannot restore either one.
use super::*;
use std::time::{Duration, Instant};

const REVIEW_SECONDS: i64 = 90;
pub(in crate::host) struct Ticket {
    nonce: String,
    job: String,
    proof: String,
    issued: Instant,
    until: i64,
}
fn stale() -> BridgeError {
    failure("STUDIO_QUEUE_REVIEW")
}

struct Offer {
    view: QueueRenewal,
    proof: String,
    grant: Option<WorkspaceGrant>,
    route: String,
}

fn inspect(host: &Host, c: &Connection, ticket: &Ticket, now: i64) -> Result<Offer> {
    let current = owner(host);
    recover(c, &current, now)?;
    let mut job = get(c, &ticket.job)?;
    if job.phase != "paused" || job.request.is_some() {
        return Err(stale());
    }
    let (ordinal, priority, after, expires): (u32, bool, Option<String>, i64) = c
        .query_row(
            "SELECT ordinal,priority,dependency,expires FROM studio_jobs_v1
        WHERE id=? AND issue='APPROVAL_EXPIRED' AND phase='paused' AND request IS NULL
        AND (owner<>? OR expires<=?)",
            params![job.id, current, now],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(stale)?;
    let room = load(host, c, &job.session)?;
    if ordinal != room.head.turn_count + 1 || room.pending_peer.is_some() {
        return Err(stale());
    }
    let project = &room.head.project_id;
    let grant = access(host, c, project)?;
    let scope = match &grant {
        Some(g) => {
            let workspace: String = c
                .query_row(
                    "SELECT workspace FROM studio_projects_v1 WHERE id=?",
                    [project],
                    |r| r.get(0),
                )
                .map_err(storage)?;
            let session = host.access_tokens.get(&workspace).ok_or_else(stale)?;
            hash(&[session, g.resource_identity()])
        }
        None => String::new(),
    };
    // Only a new, explicit review may replace the path. Never replace the
    // original device, pairing, endpoint, engine or model.
    let previous = job.route.clone();
    let destination = if let Some(d) = room.preferences.as_ref().and_then(|p| p.device.as_ref()) {
        let identity = device_route(d);
        if previous.split(':').next() != Some(identity.as_str()) {
            return Err(stale());
        }
        let (pin, label) = admission_path(c, &d.peer)?;
        job.route = with_path(identity, pin.as_deref());
        format!("{} · {}", label, d.endpoint)
    } else {
        local_txt::model(host)?.view.display_name.clone()
    };
    let target = validate(host, c, &job, &room)?;
    let engine = codex_turn::engine(&job.engine)?;
    engine
        .verify_text_profile(&job.engine)
        .map_err(|_| failure("CODEX_UNAVAILABLE"))?;
    let parent_title = if let Some(id) = &after {
        Some(c.query_row(
            "SELECT s.title FROM studio_jobs_v1 p JOIN studio_sessions_v1 s ON s.id=p.session
            WHERE p.id=? AND s.project=? AND p.session<>? AND p.phase IN ('queued','paused','running','done')",
            params![id,project,job.session], |r|r.get::<_,String>(0)
        ).optional().map_err(storage)?.ok_or_else(stale)?)
    } else {
        None
    };
    let view = QueueRenewal {
        ticket: ticket.nonce.clone(),
        expires_unix: ticket.until.to_string(),
        id: job.id,
        session: job.session,
        revision: job.revision,
        project: project.clone(),
        title: room.head.title.clone(),
        ordinal,
        input: device::queued_text(&room, &job.selection)?,
        model: job.model,
        destination,
        device: target.is_some(),
        codex: engine == Engine::Codex,
        protocol: job.selection.protocol,
        output_limit: job.selection.output_limit,
        history: job.selection.ordinals,
        priority,
        after,
        parent_title,
    };
    let body = serde_json::to_string(&view).map_err(storage)?;
    let proof = hash(&[
        "personal-queue-renewal-v1",
        &current,
        &scope,
        &body,
        &previous,
        &job.route,
        &job.lane,
        &job.engine,
        &job.owner,
        &expires.to_string(),
    ]);
    if grant.as_ref().is_some_and(|g| g.is_revoked()) {
        return Err(changed());
    }
    Ok(Offer {
        view,
        proof,
        grant,
        route: job.route,
    })
}

pub(crate) async fn review(handle: String, id: String) -> Result<QueueRenewal> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        h.queue_renewal = None;
        let mut c = db(&h.root)?;
        let tx = c.transaction().map_err(storage)?;
        let now = runs::now()?;
        let mut ticket = Ticket {
            nonce: key(),
            job: id,
            proof: String::new(),
            issued: Instant::now(),
            until: now.checked_add(REVIEW_SECONDS).ok_or_else(stale)?,
        };
        let offered = inspect(h, &tx, &ticket, now)?;
        tx.commit().map_err(storage)?;
        ticket.proof = offered.proof;
        h.queue_renewal = Some(ticket);
        Ok(offered.view)
    })
    .await
}

pub(crate) async fn discard(handle: String, nonce: String) -> Result<()> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        if h.queue_renewal.as_ref().is_some_and(|v| v.nonce == nonce) {
            h.queue_renewal = None;
        }
        Ok(())
    })
    .await
}

pub(crate) async fn approve(handle: String, nonce: String) -> Result<()> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        if h.queue_renewal.as_ref().is_none_or(|v| v.nonce != nonce) {
            return Err(stale());
        }
        let ticket = h.queue_renewal.take().ok_or_else(stale)?;
        let mut conn = db(&h.root)?;
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        let offered = inspect(h, &tx, &ticket, runs::now()?)?;
        let now = runs::now()?;
        if ticket.proof != offered.proof
            || now >= ticket.until
            || ticket.issued.elapsed() >= Duration::from_secs(REVIEW_SECONDS as u64)
        {
            return Err(stale());
        }
        crate::host::resources::before_dispatch(&tx)?;
        let deadline = now.checked_add(journal::LIFETIME).ok_or_else(stale)?;
        let current = owner(h);
        ensure(
            tx.execute(
                "UPDATE studio_jobs_v1 SET owner=?1,expires=?2,issue=NULL,phase='queued',route=?6
             WHERE id=?3 AND revision=?4 AND phase='paused' AND issue='APPROVAL_EXPIRED'
             AND request IS NULL AND (owner<>?1 OR expires<=?5)",
                params![
                    current,
                    deadline,
                    ticket.job,
                    offered.view.revision,
                    now,
                    offered.route
                ],
            )
            .map_err(storage)?,
        )?;
        if offered.grant.as_ref().is_some_and(|g| g.is_revoked()) {
            return Err(changed());
        }
        tx.commit().map_err(storage)
    })
    .await
}
