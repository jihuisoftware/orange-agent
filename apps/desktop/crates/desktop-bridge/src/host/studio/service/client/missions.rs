//! Only the current draft can seed a private background collaboration. The
//! same session and user-chosen service directory are required on readback.
use super::*;
use serde_json::{Value, json};

fn uuid(value: &Value) -> Result<&str> {
    value
        .as_str()
        .filter(|s| {
            Uuid::parse_str(s).is_ok_and(|v| v.get_version_num() == 4 && v.to_string() == *s)
        })
        .ok_or_else(denied)
}

fn phase(h: &Host, c: &Connection, scope: &str, id: &str) -> Result<String> {
    check_link(h, c, scope, id)?;
    c.query_row("SELECT phase FROM studio_service_links_v1 WHERE scope=? AND tag=? AND phase LIKE 'mission:%'",
        params![scope,id],|r|r.get(0)).optional().map_err(storage)?.ok_or_else(denied)
}

// Older observations cannot overwrite a later transition. In particular,
// previewing a replan must never turn a failed step into a paused step.
fn observe_mission(c: &Connection, id: &str, prior: &str, item: &Value) -> Result<()> {
    let state = item["state"].as_str().ok_or_else(denied)?;
    if !matches!(
        state,
        "active"
            | "paused"
            | "uncertain"
            | "failed"
            | "review"
            | "accepted"
            | "cancelled"
            | "expired"
    ) {
        return Err(denied());
    }
    let device: bool = c
        .query_row(
            "SELECT device FROM studio_service_links_v1 WHERE tag=?",
            [id],
            |r| r.get(0),
        )
        .map_err(storage)?;
    if item["device"].as_bool().unwrap_or(false) != device {
        return Err(denied());
    }
    let next = if device && state == "active" {
        "mission:device_ready".into()
    } else {
        format!("mission:{state}")
    };
    if next != prior
        && (matches!(
            prior,
            "mission:accepted" | "mission:cancelled" | "mission:expired" | "mission:deleted"
        ) || c
            .execute(
                "UPDATE studio_service_links_v1 SET phase=? WHERE tag=? AND phase=?",
                params![next, id, prior],
            )
            .map_err(storage)?
            != 1)
    {
        return Err(changed());
    }
    Ok(())
}

pub(super) async fn preview(
    handle: String,
    profile: String,
    scope: String,
    instance: String,
    source: StudioServiceSource,
    objective: String,
    target: Option<String>,
) -> Result<String> {
    if !source.ordinals.is_empty() || objective.len() > 600 {
        return Err(denied());
    }
    let expected = source.clone();
    let (_, text) = local(handle.clone(), move |h, c| inspect(h, c, &expected, 256)).await?;
    if text != objective {
        return Err(denied());
    }
    if target.as_ref().is_some_and(|s| {
        !s.strip_prefix("peer-")
            .is_some_and(orange_protocol::valid_digest)
    }) {
        return Err(denied());
    }
    let issued = Instant::now();
    let mut reply = exchange(
        &profile,
        Some(instance.clone()),
        match target.clone() {
            None => Command::PreviewMission { objective },
            Some(target) => Command::PreviewDeviceMission { objective, target },
        },
    )
    .await?;
    if reply.error.is_some() {
        return encode(&reply);
    }
    let plan = &reply.value["plan"];
    let job = uuid(&plan["id"])?.to_string();
    let token = reply.value["ticket"].as_str().ok_or_else(denied)?;
    let steps = plan["steps"].as_array().ok_or_else(denied)?;
    if !orange_protocol::valid_digest(token)
        || reply.value["valid_seconds"] != 90
        || plan["device"].as_bool().unwrap_or(false) != target.is_some()
        || reply.value["target"].as_str() != target.as_deref()
        || plan["state"] != "draft"
        || plan["objective"] != text
        || plan["spent"] != 0
        || plan["budget"] != 1024
        || plan["window"] != 86400
        || steps.len() != 3
        || steps
            .iter()
            .zip([("proposal", 128), ("audit", 128), ("final", 256)])
            .any(|(s, (slot, limit))| {
                s["slot"] != slot
                    || s["limit"] != limit
                    || s["attempts"] != 0
                    || s["inputs"]
                        != if slot == "final" {
                            json!(["proposal", "audit"])
                        } else {
                            json!([])
                        }
            })
    {
        return Err(denied());
    }
    let id = mission_tag(&profile, &job)?;
    let offer = Offer {
        source,
        scope,
        instance,
        ticket_hash: fingerprint(&[token]),
        mission: true,
        job,
        limit: 256,
        device: target.is_some(),
        codex: false,
        expires: issued + Duration::from_secs(90),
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
    reply.value["studio_tag"] = json!(id);
    encode(&reply)
}

pub(super) async fn send(
    handle: String,
    profile: String,
    scope: String,
    instance: String,
    ticket: String,
    id: String,
    job: String,
) -> Result<String> {
    let reply = exchange(
        &profile,
        Some(instance),
        Command::DelegateMission { ticket },
    )
    .await?;
    let definite = matches!(
        reply.error.as_deref(),
        Some("MISSION_ALREADY_LINKED" | "MISSION_LIMIT")
    );
    if !definite && (reply.error.is_some() || reply.value["id"] != job) {
        return Err(failure("IPC_UNCONFIRMED"));
    }
    local(handle, move |h, c| {
        let prior = phase(h, c, &scope, &id)?;
        if definite {
            // This daemon declined insertion. No other error authorizes
            // removing a reservation, even if its record is not yet visible.
            c.execute(
                "DELETE FROM studio_service_links_v1 WHERE tag=? AND phase='mission:unconfirmed'",
                [id],
            )
            .map_err(storage)?;
        } else if prior == "mission:unconfirmed" {
            observe_mission(c, &id, &prior, &reply.value)?;
        }
        encode(&reply)
    })
    .await
}

pub(super) async fn focused(
    handle: String,
    profile: String,
    scope: String,
    instance: String,
    id: String,
    cmd: Command,
) -> Result<String> {
    let mut preview = false;
    let list = match &cmd {
        Command::DelegatedMissions {} => true,
        Command::InspectMission { id: job }
        | Command::SyncMissionStep { id: job, .. }
        | Command::ConfirmMissionStep { id: job, .. }
            if mission_tag(&profile, job)? == id =>
        {
            false
        }
        Command::ReviewMissionStep { id: job, .. } if mission_tag(&profile, job)? == id => {
            preview = true;
            false
        }
        Command::ControlMission {
            id: job, action, ..
        } if mission_tag(&profile, job)? == id && action != "delete" => {
            preview = action == "preview_replan";
            false
        }
        _ => return Err(denied()),
    };
    let (s, t) = (scope.clone(), id.clone());
    let prior = local(handle.clone(), move |h, c| phase(h, c, &s, &t)).await?;
    let mut reply = exchange(&profile, Some(instance), cmd).await?;
    local(handle, move |h, c| {
        if phase(h, c, &scope, &id)? != prior {
            return Err(changed());
        }
        if reply.error.is_none() {
            if list {
                let mut rows = vec![];
                for row in reply.value.as_array().ok_or_else(denied)? {
                    if mission_tag(&profile, uuid(&row["id"])?)? == id {
                        rows.push(row.clone());
                    }
                }
                if rows.len() > 1 {
                    return Err(denied());
                }
                reply.value = Value::Array(rows);
            } else {
                if mission_tag(&profile, uuid(&reply.value["id"])?)? != id {
                    return Err(denied());
                }
                if !preview {
                    observe_mission(c, &id, &prior, &reply.value)?;
                }
            }
        }
        encode(&reply)
    })
    .await
}
