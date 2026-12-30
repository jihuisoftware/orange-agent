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

pub(super) fn guarded(command: &Command) -> bool {
    match command {
        Command::ConfirmMissionStep { .. } => true,
        Command::ControlMission { action, .. } => matches!(
            action.as_str(),
            "accept" | "accept_conflicts" | "apply_replan" | "resume"
        ),
        _ => false,
    }
}

pub(super) fn bind(c: &Connection, id: &str, check: &Verified) -> Result<()> {
    c.execute(
        "INSERT INTO studio_mission_checks_v1(tag,objective_hash,versions) VALUES(?,?,?)",
        params![
            id,
            tag(&["mission-check-v1", &check.project, &check.question])?,
            serde_json::to_string(&check.versions).map_err(storage)?
        ],
    )
    .map_err(storage)?;
    Ok(())
}

fn checks(c: &Connection, id: &str) -> Result<Option<(String, Vec<String>)>> {
    let record: Option<(String, String)> = c
        .query_row(
            "SELECT objective_hash,versions FROM studio_mission_checks_v1 WHERE tag=?",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(storage)?;
    record
        .map(|(objective, encoded)| {
            let refs: Vec<String> = serde_json::from_str(&encoded).map_err(storage)?;
            if !(1..=3).contains(&refs.len())
                || refs.iter().any(|r| !orange_protocol::valid_digest(r))
                || refs.windows(2).any(|p| p[0] >= p[1])
            {
                return Err(denied());
            }
            Ok((objective, refs))
        })
        .transpose()
}

fn authorize(c: &Connection, id: &str, verified: Option<&Verified>) -> Result<()> {
    match (checks(c, id)?, verified) {
        (None, None) => Ok(()),
        (Some((objective, refs)), Some(v))
            if refs == v.versions
                && objective == tag(&["mission-check-v1", &v.project, &v.question])? =>
        {
            v.live()
        }
        _ => Err(failure("MISSION_CHECK_CHANGED")),
    }
}

// Add opaque reference versions only to the desktop's verified response.
// Never include memory identifiers, grant material or raw excerpts in IPC.
fn annotate(c: &Connection, id: &str, item: &mut Value) -> Result<()> {
    if !item.is_object() || item.get("local_checks").is_some() {
        return Err(denied());
    }
    if let Some((_, refs)) = checks(c, id)? {
        item["local_checks"] = json!(refs);
    }
    Ok(())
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

fn verify_plan(plan: &Value, objective: &str, device: bool) -> Result<()> {
    let expected = crate::host::collaboration::delegation::plan(objective, device)?;
    let steps = plan["steps"].as_array().ok_or_else(denied)?;
    if plan["budget"] != expected.budget
        || plan["window"] != expected.window_seconds
        || steps.len() != expected.assignments.len()
        || steps.iter().zip(&expected.assignments).any(|(s, a)| {
            s["slot"] != a.slot
                || s["limit"] != a.limit
                || s["inputs"] != json!(a.inputs)
                || s["instruction"] != a.instruction
                || s["required"] != a.required_text
                || s["attempts"] != 0
                || s["spent"] != 0
                || !s["output"].is_null()
                || s["state"]
                    != if a.inputs.is_empty() {
                        "ready"
                    } else {
                        "waiting"
                    }
        })
    {
        return Err(denied());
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
    verify_plan(plan, &text, target.is_some())?;
    if !orange_protocol::valid_digest(token)
        || reply.value["valid_seconds"] != 90
        || plan["device"].as_bool().unwrap_or(false) != target.is_some()
        || reply.value["target"].as_str() != target.as_deref()
        || plan["state"] != "draft"
        || plan["objective"] != text
        || plan["spent"] != 0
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
    let mut reply = reply;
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
                [&id],
            )
            .map_err(storage)?;
        } else if prior == "mission:unconfirmed" {
            observe_mission(c, &id, &prior, &reply.value)?;
        }
        if !definite {
            annotate(c, &id, &mut reply.value)?;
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
    checklist: Option<Selection>,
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
    let gated = guarded(&cmd);
    let owner = handle.clone();
    let prior = crate::actor::call(handle.clone(), move |registry, rt| {
        let h = registry.current(&owner)?;
        let c = db(&h.root)?;
        let prior = phase(h, &c, &s, &t)?;
        if gated {
            let verified = checklist.map(|v| v.verify(h, rt)).transpose()?;
            authorize(&c, &t, verified.as_ref())?;
        }
        Ok(prior)
    })
    .await?;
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
                annotate(c, &id, &mut reply.value)?;
            }
        }
        encode(&reply)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matching_background_graph_requires_the_original_edges_instruction_and_budget() {
        for (goal, count) in [
            ("核对交付", 3),
            ("多 Agent 比较甲、比较乙、复核交付", 6),
            ("分别分析成本；核对风险；然后给出结论", 6),
            ("多 Agent 一、二、三、四、五、六", 10),
        ] {
            let local = crate::host::collaboration::delegation::plan(goal, false).unwrap();
            let device = crate::host::collaboration::delegation::plan(goal, true).unwrap();
            assert!(local.automatic && !device.automatic);
            assert!(local.parallel.is_none() && device.parallel.is_none());
            assert_eq!(local.assignments.len(), count);
            let steps=local.assignments.iter().map(|a|json!({
                "slot":a.slot,"inputs":a.inputs,"instruction":a.instruction,"required":a.required_text,
                "limit":a.limit,"attempts":0,"spent":0,"state":if a.inputs.is_empty(){"ready"}else{"waiting"}
            })).collect::<Vec<_>>();
            let good = json!({"steps":steps,"window":local.window_seconds,"budget":local.budget});
            verify_plan(&good, goal, true).unwrap();
            for (key, value) in [
                ("inputs", json!([])),
                ("limit", json!(1024)),
                ("instruction", json!("changed")),
                ("output", json!("injected")),
            ] {
                let mut tampered = good.clone();
                tampered["steps"][count - 1][key] = value;
                assert!(verify_plan(&tampered, goal, false).is_err());
            }
            let mut changed = good;
            changed["budget"] = json!(8192);
            assert!(verify_plan(&changed, goal, false).is_err());
        }
    }
}
