//! A read-only snapshot of physical GPUs on one host. Driver indexes address matrix columns
//! only while the two surrounding inventory reads agree. Device UUIDs address saved profiles.
use crate::gpu_inventory::{self, InventoryStatus, MAX_DEVICES, fixed_query};
use crate::probe_command::MAX_OUTPUT;
use serde::Serialize;
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
    time::Duration,
};
use uuid::Uuid;

pub mod requirements;

const INDEXED: &str =
    "--query-gpu=index,uuid,pci.bus_id,driver_version,memory.total,memory.free,name";
const INVALID: InventoryStatus = InventoryStatus::InvalidDriverOutput;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Card {
    pub uuid: String,
    pub pci_bus_id: String,
    pub driver_version: String,
    pub total_mib: String,
    pub name: String,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Link {
    pub first: String,
    pub second: String,
    pub path: String,
}
#[derive(Debug, Serialize)]
pub struct Topology {
    pub cards: Vec<Card>,
    pub links: Vec<Link>,
    pub topology_sha256: String,
}
#[derive(Debug, Serialize)]
pub struct Observation {
    pub version: u8,
    pub os: &'static str,
    pub architecture: &'static str,
    pub status: InventoryStatus,
    pub topology: Option<Topology>,
}

fn uuid(id: &str) -> bool {
    id.strip_prefix("GPU-").is_some_and(|raw| {
        Uuid::parse_str(raw).is_ok_and(|id| !id.is_nil() && id.hyphenated().to_string() == raw)
    })
}
pub fn valid_selection(ids: &[String]) -> bool {
    matches!(ids.len(), 0 | 2 | 4)
        && ids.iter().all(|v| uuid(v))
        && ids.iter().collect::<BTreeSet<_>>().len() == ids.len()
}
struct Indexed {
    cards: BTreeMap<u16, Card>,
    free: BTreeMap<String, Option<String>>,
}
fn indexed(data: &[u8]) -> Result<Indexed, InventoryStatus> {
    if data.len() > MAX_OUTPUT {
        return Err(INVALID);
    }
    let mut cards = BTreeMap::new();
    let mut free = BTreeMap::new();
    let mut uuids = BTreeSet::new();
    let mut buses = BTreeSet::new();
    for line in std::str::from_utf8(data).map_err(|_| INVALID)?.lines() {
        let (index, rest) = line.split_once(',').ok_or(INVALID)?;
        let number = index.trim().parse::<u16>().map_err(|_| INVALID)?;
        if number.to_string() != index.trim() || cards.len() >= MAX_DEVICES {
            return Err(INVALID);
        }
        let mut row = gpu_inventory::decode(rest.trim().as_bytes())?;
        let device = row.pop().ok_or(INVALID)?;
        let bdf = device.pci_bus_id.ok_or(INVALID)?;
        let (domain, address) = bdf.split_once(':').ok_or(INVALID)?;
        let bus = format!(
            "{:08x}:{}",
            u32::from_str_radix(domain, 16).map_err(|_| INVALID)?,
            address
        );
        if !uuids.insert(device.uuid.clone()) || !buses.insert(bus.clone()) {
            return Err(INVALID);
        }
        free.insert(device.uuid.clone(), device.free_mib);
        let card = Card {
            uuid: device.uuid,
            pci_bus_id: bus,
            driver_version: device.driver_version,
            total_mib: device.total_mib.ok_or(INVALID)?,
            name: device.name,
        };
        if cards.insert(number, card).is_some() {
            return Err(INVALID);
        }
    }
    Ok(Indexed { cards, free })
}

fn gpu_index(label: &str) -> Option<u16> {
    let digits = label.strip_prefix("GPU")?;
    digits
        .parse::<u16>()
        .ok()
        .filter(|v| v.to_string() == digits)
}
fn known_link(token: &str) -> bool {
    matches!(token, "SYS" | "NODE" | "PHB" | "PXB" | "PIX")
        || token.strip_prefix("NV").is_some_and(|raw| {
            raw.parse::<u8>()
                .is_ok_and(|v| v > 0 && v.to_string() == raw)
        })
}

fn matrix(bytes: &[u8], cards: &BTreeMap<u16, Card>) -> Result<Vec<Link>, InventoryStatus> {
    if bytes.len() > MAX_OUTPUT || cards.is_empty() {
        return Err(INVALID);
    }
    let mut lines = std::str::from_utf8(bytes)
        .map_err(|_| INVALID)?
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty());
    let fields: Vec<_> = lines.next().ok_or(INVALID)?.split_whitespace().collect();
    let tail = fields
        .iter()
        .position(|v| matches!(*v, "CPU" | "NUMA" | "GPU"))
        .unwrap_or(fields.len());
    let (columns, mut suffix) = fields.split_at(tail);
    let mut affinity_fields = 0;
    for heading in [
        &["CPU", "Affinity"][..],
        &["NUMA", "Affinity"][..],
        &["GPU", "NUMA", "ID"][..],
    ] {
        if let Some(rest) = suffix.strip_prefix(heading) {
            affinity_fields += 1;
            suffix = rest;
        }
    }
    if !suffix.is_empty() || columns.iter().any(|s| s.len() > 128 || !s.is_ascii()) {
        return Err(INVALID);
    }
    if columns.is_empty()
        || columns.len() > 256
        || columns.iter().collect::<BTreeSet<_>>().len() != columns.len()
    {
        return Err(INVALID);
    }
    let mut gpus = BTreeMap::new();
    for (offset, name) in columns.iter().enumerate() {
        if name.starts_with("GPU") {
            let id = gpu_index(name).ok_or(INVALID)?;
            if !cards.contains_key(&id) {
                return Err(INVALID);
            }
            gpus.insert(id, offset);
        }
    }
    if gpus.len() != cards.len() {
        return Err(INVALID);
    }
    let mut observed = BTreeMap::new();
    let mut rows = BTreeSet::new();
    for line in lines {
        if line == "Legend:" || line == "NIC Legend:" {
            break;
        }
        let mut fields = line.split_whitespace();
        let label = fields.next().ok_or(INVALID)?;
        if !columns.contains(&label) || !rows.insert(label) {
            return Err(INVALID);
        }
        let values: Vec<_> = fields.collect();
        if values.len() < columns.len() {
            return Err(INVALID);
        }
        let Some(index) = gpu_index(label) else {
            continue;
        };
        if values.len() != columns.len() + affinity_fields {
            return Err(INVALID);
        }
        for (other, col) in &gpus {
            let path = values[*col];
            if *other == index {
                if path != "X" {
                    return Err(INVALID);
                }
            } else {
                if !known_link(path) {
                    return Err(INVALID);
                }
                observed.insert((index, *other), path);
            }
        }
    }
    if !gpus
        .keys()
        .all(|k| rows.contains(format!("GPU{k}").as_str()))
    {
        return Err(INVALID);
    }
    let mut links = Vec::new();
    for (&(a, b), &path) in &observed {
        if observed.get(&(b, a)) != Some(&path) {
            return Err(INVALID);
        }
        let first = &cards[&a].uuid;
        let second = &cards[&b].uuid;
        if first < second {
            links.push(Link {
                first: first.clone(),
                second: second.clone(),
                path: path.into(),
            })
        }
    }
    links.sort_by(|x, y| (&x.first, &x.second).cmp(&(&y.first, &y.second)));
    Ok(links)
}

struct Sample {
    topology: Topology,
    free: BTreeMap<String, Option<u64>>,
}

fn sampled(
    before: &[u8],
    links: &[u8],
    after: &[u8],
    ids: &[String],
) -> Result<Sample, InventoryStatus> {
    if !valid_selection(ids) {
        return Err(INVALID);
    }
    let before = indexed(before)?;
    let after = indexed(after)?;
    let cards = before.cards;
    if cards != after.cards {
        return Err(InventoryStatus::TopologyChanged);
    }
    if cards.is_empty() {
        return Err(InventoryStatus::NoDevicesObserved);
    }
    let mut links = matrix(links, &cards)?;
    let selected: BTreeSet<_> = ids.iter().cloned().collect();
    let mut cards: Vec<_> = cards
        .into_values()
        .filter(|c| selected.is_empty() || selected.contains(&c.uuid))
        .collect();
    if !selected.is_empty() && cards.len() != selected.len() {
        return Err(InventoryStatus::RequestedDevicesUnavailable);
    }
    cards.sort_by(|a, b| a.uuid.cmp(&b.uuid));
    links.retain(|l| {
        selected.is_empty() || (selected.contains(&l.first) && selected.contains(&l.second))
    });
    let topology_sha256 =
        orange_protocol::request_digest("worker.local.physical-topology.v1", &(&cards, &links))
            .map_err(|_| INVALID)?;
    let mut free = BTreeMap::new();
    for card in &cards {
        let first = before.free[&card.uuid]
            .as_deref()
            .and_then(|v| v.parse::<u64>().ok());
        let second = after.free[&card.uuid]
            .as_deref()
            .and_then(|v| v.parse::<u64>().ok());
        free.insert(card.uuid.clone(), first.zip(second).map(|(a, b)| a.min(b)));
    }
    Ok(Sample {
        free,
        topology: Topology {
            cards,
            links,
            topology_sha256,
        },
    })
}

#[cfg(test)]
fn topology(
    before: &[u8],
    links: &[u8],
    after: &[u8],
    ids: &[String],
) -> Result<Topology, InventoryStatus> {
    Ok(sampled(before, links, after, ids)?.topology)
}
async fn observe_tool(
    tool: &Path,
    ids: &[String],
    timeout: Duration,
) -> Result<Sample, InventoryStatus> {
    let before = fixed_query(tool, &[INDEXED, "--format=csv,noheader,nounits"], timeout).await?;
    if indexed(&before)?.cards.is_empty() {
        return Err(InventoryStatus::NoDevicesObserved);
    }
    let links = match fixed_query(tool, &["topo", "-gpu"], timeout).await {
        Err(InventoryStatus::DriverQueryFailed) => {
            fixed_query(tool, &["topo", "-m"], timeout).await?
        }
        other => other?,
    };
    let after = fixed_query(tool, &[INDEXED, "--format=csv,noheader,nounits"], timeout).await?;
    sampled(&before, &links, &after, ids)
}
async fn observe_sample(ids: &[String]) -> Result<Sample, InventoryStatus> {
    if !valid_selection(ids) {
        Err(INVALID)
    } else if !cfg!(any(target_os = "linux", target_os = "windows")) {
        Err(InventoryStatus::UnsupportedPlatform)
    } else if let Some(tool) = gpu_inventory::system_tools()
        .into_iter()
        .find(|p| p.is_file())
    {
        observe_tool(&tool, ids, Duration::from_secs(5)).await
    } else {
        Err(InventoryStatus::DriverToolUnavailable)
    }
}
pub async fn observe(ids: &[String]) -> Observation {
    let (status, topology) = match observe_sample(ids).await {
        Ok(t) => (InventoryStatus::Observed, Some(t.topology)),
        Err(e) => (e, None),
    };
    Observation {
        version: 1,
        os: std::env::consts::OS,
        architecture: std::env::consts::ARCH,
        status,
        topology,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn id(n: u16) -> String {
        format!("GPU-31000000-0000-4000-8000-{n:012}")
    }
    fn row(index: u16, n: u16, free: u32) -> String {
        format!(
            "{index}, {}, 00000000:{n:02x}:00.0, 591.04, 98304, {free}, GPU fixture {n}",
            id(n)
        )
    }
    fn pair() -> String {
        [row(0, 1, 12), row(1, 2, 88)].join("\n")
    }
    const TWO: &[u8] = b"GPU0 GPU1\nGPU0 X NV4\nGPU1 NV4 X\nLegend:\nignored legend description\n";
    #[test]
    fn same_physical_group_keeps_its_digest_across_index_reordering_and_free_memory_changes() {
        let before = pair();
        let after = [row(1, 2, 32), row(0, 1, 200)].join("\n");
        let initial =
            topology(before.as_bytes(), TWO, after.as_bytes(), &[id(2), id(1)]).expect("two cards");
        let renumbered = [row(9, 2, 2), row(3, 1, 0)].join("\n");
        let legacy=b"GPU9 mlx5_0 GPU3 CPU Affinity NUMA Affinity GPU NUMA ID\nGPU3 NV4 PIX X 0-31 0 N/A\nGPU9 X PHB NV4 32-63 1 N/A\nmlx5_0 PHB X PIX\nLegend:\n";
        let alternate = topology(renumbered.as_bytes(), legacy, renumbered.as_bytes(), &[])
            .expect("legacy display");
        assert_eq!(initial.topology_sha256, alternate.topology_sha256);
        assert_eq!(initial.cards, alternate.cards);
        assert_eq!(initial.links, alternate.links);
        assert_eq!(initial.links.len(), 1);
        assert_eq!(initial.cards[0].total_mib, "98304");
        assert_ne!(
            initial.topology_sha256,
            topology(
                before.as_bytes(),
                b"GPU0 GPU1\nGPU0 X SYS\nGPU1 SYS X",
                after.as_bytes(),
                &[]
            )
            .expect("different link")
            .topology_sha256
        );
    }
    #[test]
    fn versioned_local_wire_separates_a_complete_physical_observation_from_an_unavailable_probe() {
        let spec: serde_json::Value = serde_json::from_str(include_str!(
            "../../../server/contracts/json-schema/local-gpu-topology.v1.json"
        ))
        .expect("topology schema");
        let validator = jsonschema::validator_for(&spec).expect("valid topology contract");
        let inventory = pair();
        let t = topology(inventory.as_bytes(), TWO, inventory.as_bytes(), &[]).expect("fixed pair");
        let report = Observation {
            os: "fixture",
            architecture: "test",
            version: 1,
            status: InventoryStatus::Observed,
            topology: Some(t),
        };
        let mut body = serde_json::to_value(report).expect("topology observation");
        assert!(validator.is_valid(&body));
        body["topology"]["pooled_vram"] = true.into();
        assert!(!validator.is_valid(&body));
        body["topology"] = serde_json::Value::Null;
        assert!(!validator.is_valid(&body));
        body["status"] = "requested_devices_unavailable".into();
        assert!(validator.is_valid(&body));
    }
    #[test]
    fn four_card_subsets_are_exact_and_never_pool_member_memory() {
        let input = (0..4)
            .map(|k| row(k, k + 1, 50))
            .collect::<Vec<_>>()
            .join("\n");
        let four=b"GPU0 GPU1 GPU2 GPU3\nGPU1 NV2 X SYS SYS\nGPU0 X NV2 SYS SYS\nGPU3 SYS SYS PIX X\nGPU2 SYS SYS X PIX";
        let all = topology(
            input.as_bytes(),
            four,
            input.as_bytes(),
            &[id(4), id(1), id(2), id(3)],
        )
        .expect("four physical cards");
        assert_eq!(all.links.len(), 6);
        let sub = topology(input.as_bytes(), four, input.as_bytes(), &[id(2), id(1)])
            .expect("two of four");
        assert_eq!(sub.cards.len(), 2);
        assert_eq!(sub.links.len(), 1);
        assert_eq!(sub.links[0].path, "NV2");
        assert!(!valid_selection(&[id(1)]));
        assert!(!valid_selection(&[id(1), id(1)]));
        assert_eq!(
            topology(input.as_bytes(), four, input.as_bytes(), &[id(1), id(5)])
                .expect_err("missing card"),
            InventoryStatus::RequestedDevicesUnavailable
        );
        let changed = input.replace("591.04", "592.01");
        assert_eq!(
            topology(input.as_bytes(), four, changed.as_bytes(), &[]).expect_err("changed driver"),
            InventoryStatus::TopologyChanged
        );
    }
    #[test]
    fn partial_asymmetric_duplicate_and_unknown_driver_rows_never_form_a_group() {
        let raw = pair();
        let cards = indexed(raw.as_bytes()).expect("inventory");
        for bad in [
            "GPU0 GPU1\nGPU0 X NV4",
            "GPU0 GPU1\nGPU0 X NV4\nGPU1 SYS X",
            "GPU0 GPU1\nGPU0 X N/A\nGPU1 N/A X",
            "GPU0 GPU1\nGPU0 X NV0\nGPU1 NV0 X",
            "GPU0 GPU1\nGPU0 X NV4\nGPU0 X NV4",
            "GPU0 GPU0\nGPU0 X X",
            "GPU0 GPU1\nGPU0 X NV4 unrecognized\nGPU1 NV4 X",
            "GPU0 GPU1 CPU NewMetric\nGPU0 X NV4 0\nGPU1 NV4 X 0",
        ] {
            assert!(matrix(bad.as_bytes(), &cards.cards).is_err(), "{bad}");
        }
        let duplicate = raw.replace("00000000:02:00.0", "0000:01:00.0");
        assert!(indexed(duplicate.as_bytes()).is_err());
        assert!(indexed(&vec![b'A'; MAX_OUTPUT + 1]).is_err());
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn fixed_driver_subprocess_falls_back_to_legacy_matrix_and_checks_both_inventories() {
        use std::os::unix::fs::PermissionsExt;
        let base = tempfile::tempdir().expect("isolated driver fixture");
        let tool = base.path().join("fixture");
        let body = format!(
            "#!/bin/sh\ncase \"$1 $2\" in\n'{INDEXED} --format=csv,noheader,nounits') echo scan >>count; cat <<'DATA'\n{}\nDATA\n;;\n 'topo -gpu') exit 1;;\n 'topo -m') cat <<'MATRIX'\nGPU0 GPU1 CPU Affinity\nGPU0 X PXB 0-3\nGPU1 PXB X 4-7\nMATRIX\n;;\n *) exit 9;;\nesac\n",
            pair()
        );
        std::fs::write(&tool, body).expect("test script");
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o700))
            .expect("executable fixture");
        let got = observe_tool(&tool, &[id(1), id(2)], Duration::from_secs(2))
            .await
            .expect("bounded fixed-argument query");
        assert_eq!(got.topology.links[0].path, "PXB");
        assert_eq!(
            std::fs::read_to_string(base.path().join("count"))
                .expect("query count")
                .lines()
                .count(),
            2
        );
    }
}
