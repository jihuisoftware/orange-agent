//! A device review holds its selected input in memory. Persist the original
//! question and task identity atomically before POST. Recovery performs GET only.
use super::*;
use crate::{
    api::owned_node::{OwnedDevice, OwnedReview},
    host::owned_node,
};

pub(crate) struct Link {
    pub(in crate::host) interactive: bool,
    queued: Option<String>,
    pub id: String,
    pub model_sha256: String,
    revision: String,
    question: String,
    selection: StudioContext,
    lookup: Option<StudioLookupScope>,
}

/// Follow the recorded inputs of the selected answers, without adding
/// ancestors to the outgoing payload. A summary may no longer contain the
/// local-only marker or credentials that were in its original context.
pub(super) fn check_selected(
    question: &str,
    turns: &[StudioTurn],
    selection: &StudioContext,
) -> Result<()> {
    use crate::host::gateway::allow_outbound;
    allow_outbound(question)?;
    let restricted = || failure("TEXT_LOCAL_ONLY");
    let mut pending = selection.ordinals.clone();
    let mut seen = std::collections::BTreeSet::new();
    while let Some(n) = pending.pop() {
        if !seen.insert(n) {
            continue;
        }
        let index = n.checked_sub(1).ok_or_else(restricted)? as usize;
        let turn = turns.get(index).ok_or_else(restricted)?;
        allow_outbound(&turn.question)?;
        allow_outbound(&turn.answer)?;
        let Some(usage) = &turn.usage else {
            // Only the first turn provably has no earlier history.
            if index != 0 {
                return Err(restricted());
            }
            continue;
        };
        let refs = &usage.selection.ordinals;
        let limit = if super::super::gateway::external_model(&usage.selection.protocol) {
            super::long_context::TURNS
        } else {
            8
        };
        if refs.len() > limit
            || refs.iter().any(|&p| p == 0 || p >= n)
            || refs.windows(2).any(|pair| pair[0] >= pair[1])
        {
            return Err(restricted());
        }
        pending.extend_from_slice(refs);
    }
    Ok(())
}

fn payload(room: &StudioSession, link: &Link) -> Result<String> {
    if room.head.revision != link.revision || room.head.archived || room.head.unconfirmed {
        return Err(changed());
    }
    if link.question.trim().is_empty() || link.question.contains('\0') || link.question.len() > 3000
    {
        return Err(invalid());
    }
    let history = selected_history(&room.turns, &link.question, &link.selection)?;
    check_selected(&link.question, &room.turns, &link.selection)?;
    if let Some(roots) = &link.lookup {
        if !history.is_empty() || roots.project != room.head.project_id {
            return Err(changed());
        }
        return lookup::prompt(&link.question, roots);
    }
    render_history(history, &link.question)
}
pub(super) fn queued_text(room: &StudioSession, selection: &StudioContext) -> Result<String> {
    let text = room.draft.trim();
    render_history(selected_history(&room.turns, text, selection)?, text)
}
pub(super) fn render_history(history: Vec<String>, question: &str) -> Result<String> {
    if history.is_empty() {
        return Ok(question.to_owned());
    }
    let mut out = String::new();
    let (pairs, remainder) = history.as_chunks::<2>();
    if !remainder.is_empty() {
        return Err(invalid());
    }
    for pair in pairs {
        out.push_str(&format!("用户：{}\n助手：{}\n\n", pair[0], pair[1]));
    }
    out.push_str("用户：");
    out.push_str(question);
    if out.len() > 3000 {
        return Err(failure("CHAT_LIMIT"));
    }
    Ok(out)
}

pub(super) async fn submit_queued(
    handle: String,
    job: String,
    room: StudioSession,
    device: OwnedDevice,
    selection: StudioContext,
) -> Result<()> {
    let link = Link {
        interactive: false,
        queued: Some(job),
        id: room.head.id.clone(),
        model_sha256: device.model_sha256.clone(),
        revision: room.head.revision.clone(),
        question: room.draft.trim().to_owned(),
        selection,
        lookup: None,
    };
    let text = payload(&room, &link)?;
    owned_node::preflight(&handle, &device.peer, &device.model_sha256).await?;
    owned_node::submit_queued(handle, device.peer, text, link.selection.output_limit, link).await
}

pub(crate) async fn review(
    handle: String,
    id: String,
    revision: String,
    peer: String,
    model_sha256: String,
    question: String,
    selection: StudioContext,
) -> Result<OwnedReview> {
    let link = Link {
        interactive: false,
        queued: None,
        id,
        model_sha256,
        revision,
        question,
        selection,
        lookup: None,
    };
    prepare(handle, peer, link).await
}
pub(crate) async fn review_lookup(
    handle: String,
    id: String,
    revision: String,
    peer: String,
    model_sha256: String,
    question: String,
    roots: StudioLookupScope,
) -> Result<OwnedReview> {
    lookup::prompt(&question, &roots)?;
    linked(
        handle.clone(),
        roots.project.clone(),
        roots.workspace.clone(),
    )
    .await?;
    let link = Link {
        interactive: false,
        queued: None,
        id,
        revision,
        model_sha256,
        question,
        lookup: Some(roots),
        selection: StudioContext {
            protocol: super::super::gateway::CHAT.into(),
            ordinals: Vec::new(),
            output_limit: 256,
        },
    };
    prepare(handle, peer, link).await
}
async fn prepare(handle: String, peer: String, link: Link) -> Result<OwnedReview> {
    let (mut link, text) = local(handle.clone(), move |h, c| {
        let room = load(h, c, &link.id)?;
        let text = payload(&room, &link)?;
        Ok((link, text))
    })
    .await?;
    super::super::gateway::allow_outbound(&text)?;
    let requested = if link.queued.is_none() && link.lookup.is_none() {
        link.selection.output_limit
    } else {
        0
    };
    link.interactive =
        owned_node::preflight_chat(&handle, &peer, &link.model_sha256, requested).await?;
    owned_node::review_bound(handle, peer, text, link.selection.output_limit, Some(link)).await
}

pub(in crate::host) fn reserve_turn(
    h: &Host,
    c: &Connection,
    mut link: Link,
    v: &OwnedReview,
) -> Result<()> {
    let room = load(h, c, &link.id)?;
    if v.question.as_deref() != Some(payload(&room, &link)?.as_str())
        || v.output_limit != Some(link.selection.output_limit)
        || v.model_sha256 != link.model_sha256
    {
        return Err(changed());
    }
    if let Some(job) = link.queued.as_ref() {
        #[cfg(unix)]
        queue::digest::verify_input(&h.root, c, job, &room.draft)?;
        queue::bind_device(c, job, &room, v)?;
    }
    if let Some(roots) = &link.lookup {
        lookup::reserve(h, c, &room, v, roots)?;
    } else {
        c.execute("DELETE FROM studio_lookups_v1 WHERE session=?", [&link.id])
            .map_err(storage)?;
    }
    super::super::resources::before_dispatch(c)?;
    // A local conversation keeps its original local-model constraint. A first
    // device turn is tagged separately and never treated as local inference.
    let model = room.model_id.unwrap_or_else(|| format!("owned:{}", v.peer));
    reserve(
        c,
        &link.id,
        &link.revision,
        &v.review_id,
        &model,
        &link.question,
        &link.selection,
    )?;
    link.selection.protocol = format!(
        "{}owned:{}:{}",
        if link.interactive { "chat:" } else { "" },
        v.peer,
        v.model_sha256
    );
    c.execute(
        "INSERT INTO studio_device_pending_v1 VALUES(?,?,?,?,?,?)",
        params![
            link.id,
            v.review_id,
            v.peer,
            v.digest,
            serde_json::to_string(&link.selection).map_err(storage)?,
            runs::now()?
        ],
    )
    .map_err(storage)?;
    Ok(())
}

pub(crate) async fn sync(
    handle: String,
    id: String,
    revision: String,
    cancel: bool,
) -> Result<StudioDeviceProgress> {
    sync_bound(handle, id, revision, cancel, &mut None).await
}

pub(super) async fn sync_bound(
    handle: String,
    id: String,
    revision: String,
    cancel: bool,
    gate: &mut Option<codex_turn::Gate>,
) -> Result<StudioDeviceProgress> {
    let sid = id.clone();
    let rev = revision.clone();
    let (peer, task, phase): (String, String, String) = local(handle.clone(), move |h, c| {
        let room = load(h, c, &sid)?;
        if room.head.revision != rev || !room.head.unconfirmed || room.head.archived {
            return Err(changed());
        }
        c.query_row(
            "SELECT d.peer,d.task,t.phase FROM studio_device_pending_v1 d
            JOIN owned_tasks t ON t.id=d.task AND t.peer=d.peer AND t.approval=d.proof
            JOIN studio_sessions_v1 s ON s.id=d.session AND s.pending=d.task
            WHERE d.session=?",
            [sid],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(changed)
    })
    .await?;
    let action = if cancel && matches!(phase.as_str(), "running" | "waiting_gpu") {
        owned_node::Action::Cancel
    } else {
        owned_node::Action::Read
    };
    let (receipt, detail, partial) =
        owned_node::task_detail(handle.clone(), peer.clone(), task.clone(), action).await?;
    if receipt.phase == "completed" {
        let sid = id.clone();
        let rev = revision.clone();
        let request = task.clone();
        let proof = receipt.approval.clone();
        let via = gate.is_some();
        let input=local(handle.clone(),move|h,c|{
            let room=load(h,c,&sid)?;
            if room.head.revision!=rev||room.head.archived||!room.head.unconfirmed{return Err(changed())}
            let valid:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM studio_device_pending_v1 d JOIN owned_peers p ON p.peer=d.peer AND p.state='ready' WHERE d.session=? AND d.task=? AND d.proof=?)",
                params![sid,request,proof],|r|r.get(0)).map_err(storage)?;
            if !valid{return Err(changed())}
            let row:Option<(String,String,String)>=c.query_row("SELECT engine,phase,selection FROM studio_jobs_v1 WHERE session=? AND request=?",
                params![sid,request],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional().map_err(storage)?;
            let Some((pin,phase,selection))=row else{
                return if via{Err(changed())}else{Ok(None)}
            };
            if codex_turn::engine(&pin)?==orange_agent_adapter::Engine::Orange {
                return if via{Err(changed())}else{Ok(None)}
            }
            if via && phase!="running" || !via && phase!="unknown" {return Err(changed())}
            Ok(Some(queued_text(&room,&serde_json::from_str(&selection).map_err(storage)?)?))
        }).await?;
        if let Some(question) = input {
            let text = receipt.result.as_deref().ok_or_else(changed)?;
            if let Some(pending) = gate.take() {
                pending.verify(&task, text).await?;
            } else {
                codex_turn::recover(question, &task, text).await?;
            }
        }
    }
    let preview = if !cancel && receipt.phase == "running" {
        owned_node::prefix(&handle, &peer, &task).await
    } else {
        None
    };
    local(handle,move|h,c|{
        let room=load(h,c,&id)?;
        if room.head.revision!=revision || room.head.archived || room.pending_peer.as_ref()!=Some(&peer){return Err(changed())}
        let (encoded,start,sha):(String,i64,String)=c.query_row(
            "SELECT d.selection,d.started,p.model_sha256 FROM studio_device_pending_v1 d
             JOIN owned_tasks t ON t.id=d.task AND t.peer=d.peer AND t.approval=d.proof
             JOIN owned_peers p ON p.peer=d.peer AND p.state='ready'
             WHERE d.session=? AND d.task=? AND d.peer=? AND d.proof=? AND t.phase=?",
             params![id,task,peer,receipt.approval,receipt.phase],
             |r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional().map_err(storage)?.ok_or_else(changed)?;
        let session=match receipt.phase.as_str(){
            "completed"=>{
                let stopping:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM studio_jobs_v1 WHERE request=? AND phase='stopping')",[&task],|r|r.get(0)).map_err(storage)?;
                if stopping{return Err(changed())}
                let answer=receipt.result.ok_or_else(changed)?;
                let mut selection:StudioContext=serde_json::from_str(&encoded).map_err(storage)?;
                if let Some(protocol)=selection.protocol.strip_prefix("chat:"){selection.protocol=protocol.into();}
                if !selection.protocol.starts_with("owned:") {
                    selection.protocol=format!("owned:{peer}:{sha}");
                }
                let usage=StudioUsage{selection,input_tokens:None,output_tokens:None,
                    elapsed_ms:runs::now()?.saturating_sub(start).clamp(0,4294967) as u32 * 1000};
                finish(c,&id,&revision,&task,room.model_id.as_deref().ok_or_else(changed)?,&answer,&usage)?
            }
            "failed" if !cancel && partial.is_some() && detail==Some("failed_output_limit")=>{
                let mut selection:StudioContext=serde_json::from_str(&encoded).map_err(storage)?;
                let expected=format!("owned:{peer}:{sha}");
                if selection.protocol!=format!("chat:{expected}") ||
                    c.query_row("SELECT EXISTS(SELECT 1 FROM studio_jobs_v1 WHERE request=?)",[&task],|r|r.get::<_,bool>(0)).map_err(storage)?{
                    return Err(changed());
                }
                selection.protocol=format!("partial:{expected}");
                let usage=StudioUsage{selection,input_tokens:None,output_tokens:None,elapsed_ms:runs::now()?.saturating_sub(start).clamp(0,4294967) as u32*1000};
                finish(c,&id,&revision,&task,room.model_id.as_deref().ok_or_else(changed)?,&partial.ok_or_else(changed)?,&usage)?
            }
            "cancelled"|"expired"|"failed"|"deleted"=>{
                queue::terminal(c,&id,&task,if receipt.phase=="cancelled"{"cancelled"}else{"failed"})?;
                ensure(c.execute("UPDATE studio_sessions_v1 SET pending=NULL,revision=? WHERE id=? AND pending=? AND revision=?",
                    params![key(),id,task,revision]).map_err(storage)?)?;
                read(c,&id)?
            }
            _=>room
        };
        let phase=detail.map(str::to_owned).unwrap_or(receipt.phase);
        Ok(StudioDeviceProgress{session,phase,preview})
    }).await
}
