use super::*;
mod missions;
use crate::host::memory::links::recall::mission::{Selection, Verified};
use std::time::{Duration, Instant};

async fn exchange(profile: &str, instance: Option<String>, cmd: Command) -> Result<ipc::Response> {
    ipc::exchange(Path::new(profile), instance, cmd)
        .await
        .map_err(|_| failure("IPC_UNCONFIRMED"))
}

fn encode(reply: &ipc::Response) -> Result<String> {
    serde_json::to_string(reply).map_err(|_| failure("IPC_PROTOCOL"))
}

async fn preview(
    handle: String,
    profile: String,
    scope: String,
    instance: String,
    source: StudioServiceSource,
    cmd: Command,
) -> Result<String> {
    let Command::Preview {
        target,
        text,
        limit,
        codex,
    } = cmd
    else {
        return Err(denied());
    };
    let device = target.starts_with("peer-");
    if !(device || target.starts_with("local-")) || !matches!(limit, 64 | 128 | 256 | 512) {
        return Err(denied());
    }
    let expected = source.clone();
    let (_, body) = local(handle.clone(), move |h, c| inspect(h, c, &expected, limit)).await?;
    if text != body {
        return Err(denied());
    }
    let issued = Instant::now();
    let reply = exchange(
        &profile,
        Some(instance.clone()),
        Command::Preview {
            text: body,
            target: target.clone(),
            limit,
            codex,
        },
    )
    .await?;
    if reply.error.is_some() {
        return encode(&reply);
    }
    let v = &reply.value;
    let job = v["job"].as_str().ok_or_else(denied)?;
    let token = v["ticket"].as_str().ok_or_else(denied)?;
    let seconds = v["valid_seconds"].as_u64().ok_or_else(denied)?;
    if !Uuid::parse_str(job).is_ok_and(|id| id.get_version_num() == 4 && id.to_string() == job)
        || !orange_protocol::valid_digest(token)
        || !(1..=90).contains(&seconds)
        || v["text"] != text
        || v["target"] != target
        || v["codex"] != codex
        || v["limit"] != limit
    {
        return Err(denied());
    }
    let offer = Offer {
        source,
        scope,
        instance,
        ticket_hash: fingerprint(&[token]),
        mission: false,
        job: job.into(),
        limit,
        device,
        codex,
        expires: issued + Duration::from_secs(seconds),
    };
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let c = db(&host.root)?;
        if inspect(host, &c, &offer.source, offer.limit)?.1 != text
            || Instant::now() >= offer.expires
        {
            return Err(denied());
        }
        host.service_offer = Some(offer);
        Ok(())
    })
    .await?;
    encode(&reply)
}

async fn confirm(
    handle: String,
    profile: String,
    scope: String,
    instance: String,
    source: StudioServiceSource,
    ticket: String,
    mission: bool,
    checklist: Option<Selection>,
) -> Result<String> {
    let (h, p, s, i, nonce) = (
        handle.clone(),
        profile.clone(),
        scope.clone(),
        instance.clone(),
        fingerprint(&[&ticket]),
    );
    let (id, job) = crate::actor::call(handle.clone(), move |registry, rt| {
        let host = registry.current(&h)?;
        let offer = host
            .service_offer
            .take_if(|o| {
                o.mission == mission
                    && o.ticket_hash == nonce
                    && o.scope == s
                    && o.instance == i
                    && o.source == source
            })
            .ok_or_else(denied)?;
        let verified = checklist
            .map(|review| review.verify(host, rt))
            .transpose()?;
        let mut c = db(&host.root)?;
        let tx = c
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        if let Some(check) = &verified {
            if !offer.mission
                || check.project != offer.source.origin.project_id
                || check.question != inspect(host, &tx, &offer.source, offer.limit)?.1
            {
                return Err(denied());
            }
        }
        let id = reserve(host, &tx, &offer, &p)?;
        if let Some(check) = verified {
            missions::bind(&tx, &id, &check)?;
            check.live()?;
        }
        tx.commit().map_err(storage)?;
        Ok((id, offer.job))
    })
    .await
    .map_err(|e| {
        if e.code == "STUDIO_SERVICE_PENDING" {
            e
        } else {
            failure("STUDIO_SERVICE_NOT_SENT")
        }
    })?;
    // From this line onward, no failure is a reason to try a new submission.
    if mission {
        return missions::send(handle, profile, scope, instance, ticket, id, job).await;
    }
    let reply = exchange(&profile, Some(instance), Command::Confirm { ticket }).await?;
    if reply.error.is_some() || reply.value["job"] != job {
        return Err(failure("IPC_UNCONFIRMED"));
    }
    local(handle, move |h, c| {
        check_link(h, c, &scope, &id)?;
        c.execute(
            "UPDATE studio_service_links_v1 SET phase='queued' WHERE tag=? AND phase='unconfirmed'",
            [id],
        )
        .map_err(storage)?;
        Ok(())
    })
    .await?;
    encode(&reply)
}

fn control_allowed(cmd: &Command, profile: &str, tag: &str) -> bool {
    let job = match cmd {
        Command::Control { job, .. }
        | Command::Answer { job }
        | Command::CheckDevice { job }
        | Command::PreviewRenewal { job }
        | Command::ApproveRenewal { job, .. } => job,
        Command::Discard { .. } => return true,
        _ => return false,
    };
    job_tag(profile, job).is_ok_and(|id| id == tag)
}

pub(crate) async fn request(
    handle: String,
    profile: String,
    instance: Option<String>,
    raw: String,
    source: Option<StudioServiceSource>,
    focus: Option<String>,
    mission_check: Option<StudioMissionCheck>,
) -> Result<String> {
    if raw.len() > ipc::MAX_REQUEST || source.is_some() && focus.is_some() {
        return Err(denied());
    }
    let command: Command = serde_json::from_str(&raw).map_err(|_| denied())?;
    let scope = tag(&["daemon-profile-v1", &profile])?;
    if mission_check.is_some()
        && !matches!(command, Command::DelegateMission { .. })
        && !missions::guarded(&command)
    {
        return Err(denied());
    }
    let checklist = mission_check
        .map(|check| Selection::capture(&handle, check))
        .transpose()?;
    if let Some(src) = source {
        let instance = instance.ok_or_else(denied)?;
        return match command {
            Command::PreviewMission { objective } => {
                missions::preview(handle, profile, scope, instance, src, objective, None).await
            }
            Command::PreviewDeviceMission { objective, target } => {
                missions::preview(
                    handle,
                    profile,
                    scope,
                    instance,
                    src,
                    objective,
                    Some(target),
                )
                .await
            }
            Command::DelegateMission { ticket } => {
                confirm(
                    handle, profile, scope, instance, src, ticket, true, checklist,
                )
                .await
            }
            Command::Preview { .. } => {
                preview(handle, profile, scope, instance, src, command).await
            }
            Command::Confirm { ticket } => {
                confirm(handle, profile, scope, instance, src, ticket, false, None).await
            }
            _ => Err(denied()),
        };
    }
    if matches!(
        command,
        Command::DelegatedMissions {}
            | Command::InspectMission { .. }
            | Command::ReviewMissionStep { .. }
            | Command::ConfirmMissionStep { .. }
            | Command::SyncMissionStep { .. }
            | Command::ControlMission { .. }
    ) {
        return missions::focused(
            handle,
            profile,
            scope,
            instance.ok_or_else(denied)?,
            focus.ok_or_else(denied)?,
            command,
            checklist,
        )
        .await;
    }
    let snapshot = matches!(command, Command::Status | Command::Changes { .. });
    if let Some(id) = &focus {
        if !snapshot && !control_allowed(&command, &profile, id) {
            return Err(denied());
        }
        let (tag, s) = (id.clone(), scope.clone());
        local(handle.clone(), move |h, c| check_link(h, c, &s, &tag)).await?;
    } else if !snapshot {
        return Err(denied());
    }

    let mut reply = exchange(&profile, instance, command).await?;
    if reply.error.is_some() {
        return encode(&reply);
    }
    let mut value = reply.value;
    reply.value = local(handle, move |h, c| {
        if let Some(id) = &focus {
            check_link(h, c, &scope, id)?;
        }
        if snapshot {
            let jobs = value["jobs"].as_array_mut().ok_or_else(denied)?;
            let mut visible = Vec::new();
            for job in jobs.drain(..) {
                let id = job_tag(&profile, job["id"].as_str().ok_or_else(denied)?)?;
                if focus.as_ref().is_some_and(|target| *target != id) {
                    continue;
                }
                if check_link(h, c, &scope, &id).is_ok() {
                    observe(c, &scope, &id, &job)?;
                }
                visible.push(job);
            }
            if focus.is_some() && visible.len() > 1 {
                return Err(denied());
            }
            *jobs = visible;
        }
        Ok(value)
    })
    .await?;
    encode(&reply)
}
