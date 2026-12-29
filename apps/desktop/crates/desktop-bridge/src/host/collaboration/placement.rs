//! An explicit draft operation. A placement is part of the signed-off plan,
//! not a roaming device preference. Never replace a busy or revoked target.
use super::*;
use crate::host::owned_node;
use std::collections::BTreeMap;

pub(super) const ROUTED: &str = "routed";

pub(super) fn assigned(m: &Mission, i: usize) -> &str {
    m.placements
        .as_ref()
        .and_then(|rows| rows.get(i))
        .map_or(&m.model_id, |r| &r.model_id)
}

pub(super) fn valid(m: &Mission, rows: &[MissionPlacement]) -> bool {
    if m.model_id != ROUTED
        || rows.len() != m.plan.assignments.len()
        || m.plan.engine.is_some()
        || m.plan.automatic
        || m.plan.delay_seconds != 0
    {
        return false;
    }
    let mut models = BTreeMap::new();
    let mut resources = BTreeMap::new();
    for (row, a) in rows.iter().zip(&m.plan.assignments) {
        if row.slot != a.slot
            || !text(&row.label, 160)
            || !orange_protocol::valid_digest(&row.resource)
        {
            return false;
        }
        let local = row
            .model_id
            .strip_prefix("local-")
            .is_some_and(orange_protocol::valid_digest);
        let owned = row.model_id.strip_prefix(device::DEVICE).is_some_and(|s| {
            Uuid::parse_str(s).is_ok_and(|id| id.get_version_num() == 4 && id.to_string() == s)
        });
        if !(local || owned)
            || models
                .insert(&row.model_id, &row.resource)
                .is_some_and(|prior| prior != &row.resource)
            || resources
                .insert(&row.resource, &row.model_id)
                .is_some_and(|prior| prior != &row.model_id)
        {
            return false;
        }
    }
    if models.len() < 2 {
        return false;
    }
    let pending: Vec<_> = m
        .progress
        .iter()
        .enumerate()
        .filter_map(|(i, p)| (p.state == "uncertain").then_some(i))
        .collect();
    pending.len() < 2 || pending.len() == 2 && independent(m, pending[0], pending[1])
}

fn independent(m: &Mission, a: usize, b: usize) -> bool {
    let Some(routes) = &m.placements else {
        return false;
    };
    let left = &m.plan.assignments[a];
    let right = &m.plan.assignments[b];
    m.plan.parallel == Some(true)
        && left.role == "writer"
        && right.role == "writer"
        && routes[a].model_id.starts_with(device::DEVICE)
        && routes[b].model_id.starts_with(device::DEVICE)
        && routes[a].resource != routes[b].resource
        && !left.inputs.contains(&right.slot)
        && !right.inputs.contains(&left.slot)
}

fn resource(device: &str) -> String {
    crate::host::project_schema::digest(format!("mission-hardware-v1:{device}"))
}

pub(super) fn check_peers(c: &Connection, m: &Mission) -> Result<()> {
    let Some(rows) = &m.placements else {
        return Ok(());
    };
    let mut seen = BTreeSet::new();
    for r in rows {
        if let Some(peer) = r.model_id.strip_prefix(device::DEVICE)
            && seen.insert(peer)
        {
            let endpoint = device::paired(c, peer)?;
            let hardware: String = c
                .query_row(
                    "SELECT device FROM owned_peers WHERE peer=?",
                    [peer],
                    |row| row.get(0),
                )
                .map_err(storage)?;
            if resource(&hardware) != r.resource || format!("Qwen3.5 9B · {endpoint}") != r.label {
                return Err(failure("MISSION_DEVICE_CHANGED"));
            }
        }
    }
    Ok(())
}

pub(super) fn check_target(h: &Host, c: &Connection, m: &Mission) -> Result<()> {
    check_peers(c, m)?;
    if let Some(rows) = &m.placements
        && let Some(row) = rows.iter().find(|r| r.model_id.starts_with("local-"))
        && model(h)?.0 != row.model_id
    {
        return Err(failure("CHAT_MODEL_CHANGED"));
    }
    Ok(())
}

fn place(
    m: &mut Mission,
    local: Option<(String, String)>,
    devices: &[(String, String, String)],
) -> Result<()> {
    if m.state != "draft" || m.spent != 0 || m.plan.engine.is_some() || devices.is_empty() {
        return Err(conflict());
    }
    gateway::allow_outbound(&m.plan.objective)?;
    let mut routes = vec![];
    let mut writer = 0;
    let mut other = 0;
    for a in &m.plan.assignments {
        let (model_id, label, resource_id) = if let Some((id, name)) = &local
            && a.role != "writer"
        {
            (id.clone(), name.clone(), resource("local"))
        } else {
            for item in [&a.instruction, &a.required_text, &a.forbidden_text] {
                gateway::allow_outbound(item)?;
            }
            let counter = if a.role == "writer" {
                &mut writer
            } else {
                &mut other
            };
            let (key, endpoint, hardware) = &devices[*counter % devices.len()];
            *counter += 1;
            (
                format!("{}{key}", device::DEVICE),
                format!("Qwen3.5 9B · {endpoint}"),
                resource(hardware),
            )
        };
        routes.push(MissionPlacement {
            slot: a.slot.clone(),
            model_id,
            label,
            resource: resource_id,
        });
    }
    let distinct = routes
        .iter()
        .map(|r| &r.resource)
        .collect::<BTreeSet<_>>()
        .len();
    if distinct < 2 {
        return Err(failure("MISSION_POOL_CAPACITY"));
    }
    m.plan.parallel = (devices.len() > 1 && writer >= 2).then_some(true);
    m.plan.automatic = false;
    m.plan.delay_seconds = 0;
    m.model_id = ROUTED.into();
    m.model_label = format!("{distinct} 个执行位置，分步批准");
    m.placements = Some(routes);
    Ok(())
}

/// Probe only after the user asks for placement. This operation cannot start
/// a local model, transmit a prompt or approve a draft.
pub(crate) async fn assign(handle: String, id: String, revision: String) -> Result<Mission> {
    let local_id = origin::scoped(handle.clone(), id.clone(), {
        let id = id.clone();
        let rev = revision.clone();
        move |h, c| {
            let m = read_at(c, &id, Some(&rev))?;
            if m.state != "draft" || m.plan.engine.is_some() || h.delegated_only {
                return Err(conflict());
            }
            gateway::allow_outbound(&m.plan.objective)?;
            Ok(model(h).ok().map(|model| model.0))
        }
    })
    .await?;
    let snapshot = owned_node::directory::options(handle.clone(), local_id, true).await?;
    origin::scoped(handle, id.clone(), move |h, c| {
        let mut local = None;
        let mut available = vec![];
        let mut seen = BTreeSet::new();
        for row in snapshot.into_iter().filter(|v| v.availability == "idle") {
            if let Some(d) = row.device {
                if d.model_sha256 != owned_node::QWEN35_9B
                    || d.backend != "nvidia-llama.cpp"
                    || d.state != "ready"
                    || !seen.insert(d.device.clone())
                {
                    continue;
                }
                if device::paired(c, &d.peer)? != d.endpoint {
                    return Err(conflict());
                }
                available.push((d.peer, d.endpoint, d.device));
            } else if let Some(id) = row.local_model_id {
                let current = model(h)?;
                if current.0 != id {
                    return Err(conflict());
                }
                local = Some(current);
            }
        }
        if available.is_empty() {
            return Err(failure("MISSION_POOL_CAPACITY"));
        }
        change(c, &id, &revision, move |m| place(m, local, &available))
    })
    .await
}

/// Only a device acknowledgement that the first writer is running allows
/// another device to receive an independently approved, ready writer.
pub(super) fn overlap(c: &Connection, m: &Mission) -> Result<Option<usize>> {
    if m.state != "uncertain" || m.placements.is_none() {
        return Ok(None);
    }
    let mut pending = m
        .progress
        .iter()
        .enumerate()
        .filter(|(_, p)| p.state == "uncertain");
    let Some((i, prior)) = pending.next() else {
        return Ok(None);
    };
    if pending.next().is_some() {
        return Ok(None);
    }
    let Some(j) = next_group(m).first().copied() else {
        return Ok(None);
    };
    if !independent(m, i, j) {
        return Ok(None);
    }
    let peer = assigned(m, i)
        .strip_prefix(device::DEVICE)
        .ok_or_else(conflict)?;
    let running: bool = c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM owned_tasks WHERE id=? AND peer=? AND phase='running')",
            params![prior.request, peer],
            |r| r.get(0),
        )
        .map_err(storage)?;
    Ok(running.then_some(j))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pair(c: &Connection, peers: &[(String, String, String)]) -> Mission {
        let mut m = draft(
            graph::pair("核对数字".into(), "结论".into(), false).unwrap(),
            origin::UNASSIGNED.into(),
            "pending".into(),
        )
        .unwrap();
        place(&mut m, None, peers).unwrap();
        m.approval = digest(&m).unwrap();
        validate(&m).unwrap();
        check_peers(c, &m).unwrap();
        let proof = m.approval.clone();
        authorize(&mut m, &proof, 100).unwrap();
        m
    }
    fn inventory() -> (Connection, Vec<(String, String, String)>) {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch("CREATE TABLE owned_peers(peer TEXT,device TEXT,endpoint TEXT,backend TEXT,model_sha256 TEXT,state TEXT);
            CREATE TABLE owned_tasks(id TEXT,peer TEXT,phase TEXT);").unwrap();
        let peers = (1..=2)
            .map(|i| {
                let peer = key();
                let endpoint = format!("device-{i}");
                let gpu = format!("physical-{i}");
                c.execute(
                    "INSERT INTO owned_peers VALUES(?,?,?,'nvidia-llama.cpp',?,'ready')",
                    params![peer, gpu, endpoint, owned_node::QWEN35_9B],
                )
                .unwrap();
                (peer, endpoint, gpu)
            })
            .collect();
        (c, peers)
    }
    #[test]
    fn only_two_acknowledged_distinct_devices_overlap_and_the_join_preserves_the_budget() {
        let (c, peers) = inventory();
        let mut m = pair(&c, &peers);
        let (a, _) = device::simulate(&mut m, 101).unwrap();
        assert_eq!(a.index, 0);
        assert_eq!(overlap(&c, &m).unwrap(), None);
        c.execute(
            "INSERT INTO owned_tasks VALUES(?,?,'unconfirmed')",
            params![a.request, peers[0].0],
        )
        .unwrap();
        assert_eq!(overlap(&c, &m).unwrap(), None);
        c.execute("UPDATE owned_tasks SET phase='running'", [])
            .unwrap();
        assert_eq!(overlap(&c, &m).unwrap(), Some(1));
        assert_eq!(device::prepare_slot(&c, &mut m).unwrap(), peers[1].0);
        let (b, _) = device::simulate(&mut m, 102).unwrap();
        assert_eq!(b.index, 1);
        assert_ne!(a.request, b.request);
        assert_eq!(m.spent, 256);
        validate(&m).unwrap();
        assert_eq!(overlap(&c, &m).unwrap(), None);
        finish(&mut m, &b, "风险\ncost: 20", None, 103).unwrap();
        assert_eq!(m.state, "uncertain");
        assert!(device::prepare_slot(&c, &mut m).is_err());
        finish(&mut m, &a, "方案\ncost: 10", None, 104).unwrap();
        let (join, text) = device::simulate(&mut m, 105).unwrap();
        assert!(text.contains("cost: 10") && text.contains("cost: 20"));
        finish(&mut m, &join, "结论", None, 106).unwrap();
        validate(&m).unwrap();
        assert_eq!(m.spent, 512);
        assert_eq!(m.state, "review");
        assert!(!graph::conflicts(&m).is_empty());
        c.execute(
            "UPDATE owned_peers SET state='revoked' WHERE peer=?",
            [&peers[1].0],
        )
        .unwrap();
        assert!(check_peers(&c, &m).is_err());
    }

    #[test]
    fn local_join_and_placement_are_revision_bound_and_single_device_stays_serial() {
        let (_c, peers) = inventory();
        let mut m = draft(
            graph::pair("review".into(), "done".into(), false).unwrap(),
            origin::UNASSIGNED.into(),
            "pending".into(),
        )
        .unwrap();
        let prior = m.approval.clone();
        assert!(place(&mut m, None, &peers[..1]).is_err());
        let id = format!("local-{}", "a".repeat(64));
        place(
            &mut m,
            Some((id.clone(), "private CPU".into())),
            &peers[..1],
        )
        .unwrap();
        assert_ne!(digest(&m).unwrap(), prior);
        m.approval = digest(&m).unwrap();
        validate(&m).unwrap();
        assert_ne!(m.plan.parallel, Some(true));
        assert_eq!(assigned(&m, 2), id);
        let old = m.clone();
        m.placements.as_mut().unwrap()[0].resource = resource("forged");
        assert!(validate(&m).is_err());
        m = old;
        let proof = m.approval.clone();
        authorize(&mut m, &proof, 100).unwrap();
        let (a, _) = device::simulate(&mut m, 101).unwrap();
        assert!(device::prepare_slot(&_c, &mut m).is_err());
        finish(&mut m, &a, "方案", None, 103).unwrap();
        let (b, _) = device::simulate(&mut m, 104).unwrap();
        finish(&mut m, &b, "风险", None, 105).unwrap();
        assert!(device::simulate(&mut m, 106).is_err());
        let local = reserve(&mut m, false, 106).unwrap().unwrap();
        finish(&mut m, &local, "done", Some(4), 107).unwrap();
        assert_eq!(m.spent, 260);
    }

    #[test]
    fn explicit_multi_request_keeps_its_real_branches_and_dependencies() {
        let plan = graph::suggest(
            "多 Agent 分析成本、研究隐私、核对文档，然后给出建议".into(),
            "结论".into(),
            false,
        )
        .unwrap();
        assert_eq!(
            plan.assignments[4].inputs,
            vec!["plan", "part_a", "part_b", "part_c"]
        );
        assert!(plan.assignments[1].instruction.contains("数量"));
        assert!(plan.assignments[2].instruction.contains("反例"));
        assert!(plan.assignments[3].instruction.contains("网址"));
        assert!(plan.automatic);
    }
}
