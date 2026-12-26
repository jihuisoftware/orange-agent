//! Explicit owner-selected private nodes only. No automatic redirection,
//! retry or transfer of a prompt during capacity discovery.
use super::pool_wire::{Availability, Capacity, Dispatch, POOL_TTL, Ticket};
use super::*;
use crate::api::owned_node::{PoolMember, PoolObservation};
use crate::host::extensions::compute::{self, Destination};
use rusqlite::TransactionBehavior;
use std::collections::HashMap;

const MAX_MEMBERS: usize = 8;
fn stale() -> BridgeError {
    failure("POOL_CHANGED")
}
fn uid() -> String {
    Uuid::new_v4().to_string()
}

struct Ready {
    observation: PoolObservation,
    device: OwnedDevice,
    ticket: Ticket,
    seen: Instant,
}
struct Review {
    extension_transfer: Option<String>,
    view: OwnedReview,
    ready: Ready,
    request: Dispatch,
}
#[derive(Default)]
pub(crate) struct Registry {
    generation: String,
    offers: HashMap<String, Ready>,
    pending: Option<Review>,
    confirming: Option<String>,
}
impl Registry {
    pub(super) fn reset(&mut self) {
        self.generation = uid();
        self.offers.clear();
        self.pending = None;
        self.confirming = None;
    }
}
pub(super) fn inventory(c: &Connection) -> Result<Vec<PoolMember>> {
    let mut q = c
        .prepare(
            "SELECT p.peer,p.device,p.endpoint,p.state,p.backend,p.model_sha256,
       coalesce(m.enabled,0),coalesce(m.label,''),coalesce(m.revision,'')
       FROM owned_peers p LEFT JOIN owned_pool_members m ON m.peer=p.peer
       WHERE p.state='ready' ORDER BY coalesce(m.enabled,0) DESC,p.rowid DESC",
        )
        .map_err(storage)?;
    q.query_map([], |r| {
        Ok(PoolMember {
            device: public(r)?,
            included: r.get(6)?,
            label: r.get(7)?,
            revision: r.get(8)?,
        })
    })
    .map_err(storage)?
    .collect::<rusqlite::Result<_>>()
    .map_err(storage)
}
pub(crate) async fn members(handle: String) -> Result<Vec<PoolMember>> {
    local(&handle, |h| inventory(&db(h)?)).await
}
fn edit(c: &mut Connection, peer: &str, revision: &str, included: bool, label: &str) -> Result<()> {
    let label = label.trim();
    if label.chars().count() > 36
        || label
            .chars()
            .any(|v| v.is_control() || matches!(v,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
    {
        return Err(invalid());
    }
    let tx = c
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(storage)?;
    let rows = inventory(&tx)?;
    let m = rows
        .iter()
        .find(|m| m.device.peer == peer && m.revision == revision)
        .ok_or_else(stale)?;
    if included && !m.included && rows.iter().filter(|m| m.included).count() >= MAX_MEMBERS {
        return Err(failure("POOL_LIMIT"));
    }
    tx.execute("INSERT INTO owned_pool_members(peer,revision,enabled,label) VALUES(?,?,?,?)
      ON CONFLICT(peer) DO UPDATE SET revision=excluded.revision,enabled=excluded.enabled,label=excluded.label",
      params![peer,uid(),included,label]).map_err(storage)?;
    tx.commit().map_err(storage)
}
pub(crate) async fn configure(
    handle: String,
    peer: String,
    revision: String,
    included: bool,
    label: String,
) -> Result<()> {
    local(&handle, move |h| {
        edit(&mut db(h)?, &peer, &revision, included, &label)?;
        h.device_pool.reset();
        Ok(())
    })
    .await
}

fn matching(c: &Connection, d: &OwnedDevice, rev: &str) -> Result<Access> {
    let a = access(c, &d.peer)?;
    if a.view.state!="ready" || a.view.device!=d.device || a.view.backend!=d.backend || a.view.model_sha256!=d.model_sha256 || a.view.endpoint!=d.endpoint ||
      !c.query_row("SELECT EXISTS(SELECT 1 FROM owned_pool_members WHERE peer=? AND revision=? AND enabled=1)",
         params![d.peer,rev],|r|r.get::<_,bool>(0)).map_err(storage)?{return Err(stale());}
    Ok(a)
}
async fn query<T: serde::de::DeserializeOwned>(a: &Access, route: &str) -> Result<T> {
    let req = transport(&a.view.endpoint, &a.cert, &a.view.device)?
        .get(format!("{}/{route}", a.view.endpoint))
        .bearer_auth(&a.key)
        .timeout(Duration::from_secs(8));
    response(req).await
}

async fn capacities(a: &Access) -> Result<Vec<Capacity>> {
    let entries: Vec<Capacity> = match query(a, "v4/pool/profiles").await {
        // A pre-profile peer may only advertise its original pairing model.
        Err(e) if e.code == "OWNED_NOT_FOUND" => vec![query(a, "v4/pool").await?],
        value => value?,
    };
    let primary = entries.first().ok_or_else(stale)?;
    a.verify(&primary.device)?;
    validate_profiles(&entries, now()?)?;
    Ok(entries)
}
fn validate_profiles(entries: &[Capacity], at: i64) -> Result<()> {
    if !(1..=2).contains(&entries.len()) || entries.iter().any(|v| !v.valid(at)) {
        return Err(stale());
    }
    if let [primary, extra] = entries {
        let mut expected = primary.device.clone();
        if expected.backend != "nvidia-llama.cpp" || expected.model_sha256 != MODEL {
            return Err(stale());
        }
        expected.model_sha256 = QWEN35_9B.to_string();
        if extra.device != expected
            || primary
                .ticket
                .as_ref()
                .zip(extra.ticket.as_ref())
                .is_some_and(|(a, b)| a.nonce == b.nonce)
            || primary.memory.is_some() != extra.memory.is_some()
            || primary
                .memory
                .as_ref()
                .zip(extra.memory.as_ref())
                .is_some_and(|(a, b)| {
                    a.free_mib != b.free_mib
                        || a.total_mib != b.total_mib
                        || b.minimum_mib < a.minimum_mib
                })
            || (primary.state != extra.state
                && !(matches!(primary.state, Availability::Idle | Availability::GpuBusy)
                    && extra.state == Availability::MemoryLow))
        {
            return Err(stale());
        }
    }
    Ok(())
}
async fn ready_state(handle: &str, a: &Access) -> Result<Capacity> {
    let v: Capacity = if let Some(link) = &a.network {
        link.rpc(handle, Operation::Readiness, String::new())
            .await?
    } else {
        query(a, "v1/readiness").await?
    };
    a.verify(&v.device)?;
    if !v.valid_readiness() {
        return Err(stale());
    }
    Ok(v)
}
fn label(v: &Result<Capacity>) -> &'static str {
    match v {
        Ok(r) => match r.state {
            Availability::Idle => "idle",
            Availability::Busy => "busy",
            Availability::MemoryLow => "memory_low",
            Availability::GpuBusy => "gpu_busy",
            Availability::OwnerWait => "owner_wait",
            Availability::ProbeUnavailable => "probe_unavailable",
            Availability::Scheduled => "scheduled",
            Availability::Paused => "paused",
            Availability::Quarantined => "quarantined",
            Availability::Closing => "closing",
        },
        Err(e) => match e.code.as_str() {
            "OWNED_NOT_FOUND" => "unsupported",
            "OWNED_DENIED" => "denied",
            "OWNED_UNCONFIRMED" => "unreachable",
            _ => "invalid",
        },
    }
}
fn observation(
    peer: String,
    model_sha256: String,
    revision: String,
    latency_ms: u32,
    result: &Result<Capacity>,
) -> PoolObservation {
    let reading = result.as_ref().ok();
    let memory = reading.and_then(|v| v.memory.as_ref());
    PoolObservation {
        model_sha256,
        peer,
        revision,
        latency_ms,
        state: label(result).into(),
        observation: uid(),
        expires_unix: reading
            .and_then(|v| v.ticket.as_ref())
            .map(|t| t.expires.to_string()),
        free_mib: memory.map(|m| m.free_mib),
        total_mib: memory.map(|m| m.total_mib),
        minimum_mib: memory.map(|m| m.minimum_mib),
    }
}

pub(crate) async fn readiness(handle: String, peer: String) -> Result<PoolObservation> {
    let a = local(&handle, move |h| access(&db(h)?, &peer)).await?;
    if a.view.state != "ready" {
        return Err(changed());
    }
    let start = Instant::now();
    let reading = ready_state(&handle, &a).await;
    let elapsed = start.elapsed().as_millis().min(u128::from(u32::MAX)) as u32;
    if reading.as_ref().is_err_and(|e| e.code == "OWNED_DENIED") {
        clear_access(&handle, a.view.peer).await?;
        return Err(failure("OWNED_DENIED"));
    }
    local(&handle, move |h| {
        let current = access(&db(h)?, &a.view.peer)?;
        if current.view.state != "ready"
            || !network::same(&a, &current)
            || current.view.device != a.view.device
            || current.view.model_sha256 != a.view.model_sha256
            || current.view.backend != a.view.backend
            || current.view.endpoint != a.view.endpoint
            || current.cert != a.cert
            || current.key != a.key
        {
            return Err(changed());
        }
        Ok(observation(
            a.view.peer,
            a.view.model_sha256,
            String::new(),
            elapsed,
            &reading,
        ))
    })
    .await
}

pub(crate) async fn probe(handle: String) -> Result<Vec<PoolObservation>> {
    let (generation, requests) = local(&handle, |h| {
        h.device_pool.reset();
        let c = db(h)?;
        let mut requests = vec![];
        for m in inventory(&c)?.into_iter().filter(|m| m.included) {
            if requests.len() >= MAX_MEMBERS {
                return Err(failure("POOL_LIMIT"));
            }
            requests.push((matching(&c, &m.device, &m.revision)?, m.revision));
        }
        Ok((h.device_pool.generation.clone(), requests))
    })
    .await?;
    let mut queries = tokio::task::JoinSet::new();
    for (a, revision) in requests {
        queries.spawn(async move {
            let seen = Instant::now();
            let r = capacities(&a).await;
            let ms = seen.elapsed().as_millis().min(u128::from(u32::MAX)) as u32;
            (a.view, revision, seen, ms, r)
        });
    }
    let mut results = vec![];
    while let Some(v) = queries.join_next().await {
        let row = v.map_err(unknown)?;
        if row.4.as_ref().is_err_and(|e| e.code == "OWNED_DENIED") {
            clear_access(&handle, row.0.peer).await?;
            return Err(failure("OWNED_DENIED"));
        }
        results.push(row);
    }
    local(&handle, move |h| {
        if generation != h.device_pool.generation {
            return Err(stale());
        }
        let c = db(h)?;
        let mut out = vec![];
        let mut offers = HashMap::new();
        for (device, revision, seen, latency_ms, result) in results {
            matching(&c, &device, &revision)?;
            let values = match result {
                Ok(v) => v,
                Err(e) => {
                    out.push(observation(
                        device.peer.clone(),
                        device.model_sha256.clone(),
                        revision,
                        latency_ms,
                        &Err(e),
                    ));
                    continue;
                }
            };
            for value in values {
                let row = observation(
                    device.peer.clone(),
                    value.device.model_sha256.clone(),
                    revision.clone(),
                    latency_ms,
                    &Ok(value.clone()),
                );
                if let Some(ticket) = value.ticket {
                    offers.insert(
                        row.observation.clone(),
                        Ready {
                            observation: row.clone(),
                            device: device.clone(),
                            ticket,
                            seen,
                        },
                    );
                }
                out.push(row);
            }
        }
        out.sort_by_key(|v| (v.state != "idle", v.latency_ms, v.peer.clone()));
        h.device_pool.offers = offers;
        Ok(out)
    })
    .await
}
fn current(ready: &Ready, c: &Connection) -> Result<Access> {
    if ready.seen.elapsed() >= Duration::from_secs(POOL_TTL as u64)
        || ready.ticket.expires <= now()?
    {
        return Err(stale());
    }
    matching(c, &ready.device, &ready.observation.revision)
}
pub(crate) async fn review(
    handle: String,
    peer: String,
    observation: String,
    model_sha256: String,
    text: String,
    limit: u32,
    extension_transfer: Option<String>,
) -> Result<OwnedReview> {
    super::super::gateway::budget(limit)?;
    super::super::gateway::allow_outbound(&text)?;
    local(&handle, move |h| {
        compute::check(h, extension_transfer.as_deref(), Destination::Pool, &text)?;
        h.device_pool.pending = None;
        h.device_pool.confirming = None;
        let offers = &mut h.device_pool.offers;
        if !offers
            .get(&observation)
            .is_some_and(|v| v.device.peer == peer && v.observation.model_sha256 == model_sha256)
        {
            return Err(stale());
        }
        let ready = offers.remove(&observation).ok_or_else(stale)?;
        current(&ready, &db(h)?)?;
        let d = &ready.device;
        let q = Question {
            id: uid(),
            device: d.device.clone(),
            peer,
            purpose: PURPOSE.into(),
            backend: d.backend.clone(),
            model_sha256: ready.observation.model_sha256.clone(),
            text,
            max_tokens: limit,
            expires: ready.ticket.expires,
        };
        if !q.valid() {
            return Err(invalid());
        }
        let view = OwnedReview {
            path_label: Some("局域网 · 算力池".into()),
            network_review: None,
            review_id: q.id.clone(),
            digest: Dispatch::proof(&ready.ticket, &q),
            device: q.device.clone(),
            peer: q.peer.clone(),
            endpoint: d.endpoint.clone(),
            backend: q.backend.clone(),
            model_sha256: q.model_sha256.clone(),
            expires_unix: q.expires.to_string(),
            question: Some(q.text.clone()),
            output_limit: Some(limit),
        };
        let request = Dispatch {
            ticket: ready.ticket.clone(),
            question: q,
            approval: view.digest.clone(),
        };
        h.device_pool.pending = Some(Review {
            extension_transfer,
            view: view.clone(),
            ready,
            request,
        });
        Ok(view)
    })
    .await
}
pub(crate) async fn discard(handle: String, id: String) -> Result<()> {
    local(&handle, move |h| {
        let pool = &mut h.device_pool;
        if pool
            .pending
            .as_ref()
            .is_some_and(|p| p.view.review_id == id)
        {
            pool.pending = None;
        }
        if pool.confirming.as_ref() == Some(&id) {
            pool.confirming = None;
        }
        Ok(())
    })
    .await
}
fn record(c: &mut Connection, r: &Review) -> Result<Access> {
    let tx = c
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(storage)?;
    let a = current(&r.ready, &tx)?;
    let v = &r.view;
    tx.execute(
        "INSERT INTO owned_tasks(id,peer,approval,phase) VALUES(?,?,?,'unconfirmed')",
        params![v.review_id, v.peer, v.digest],
    )
    .map_err(storage)?;
    tx.execute(
        "INSERT INTO owned_pool_jobs(id,peer,model) VALUES(?,?,?)",
        params![v.review_id, v.peer, v.model_sha256],
    )
    .map_err(storage)?;
    tx.commit().map_err(storage)?;
    Ok(a)
}
pub(crate) async fn confirm(handle: String, id: String, proof: String) -> Result<OwnedTask> {
    let (r, a) = local(&handle, move |h| {
        let p = &mut h.device_pool;
        if p.pending.as_ref().is_none_or(|r| r.view.review_id != id) {
            return Err(stale());
        }
        let r = p.pending.take().ok_or_else(stale)?;
        if r.view.digest != proof || !r.request.valid() {
            return Err(stale());
        }
        compute::check(
            h,
            r.extension_transfer.as_deref(),
            Destination::Pool,
            &r.request.question.text,
        )?;
        let a = current(&r.ready, &db(h)?)?;
        h.device_pool.confirming = Some(id);
        Ok((r, a))
    })
    .await?;
    // Refresh only the chosen peer. A failed check or a different ticket
    // cannot switch the destination or authorize an automatic second POST.
    let fresh = match capacities(&a).await {
        Ok(rows) => rows
            .into_iter()
            .find(|v| v.device.model_sha256 == r.view.model_sha256)
            .ok_or_else(stale)?,
        Err(e) if e.code == "OWNED_DENIED" => {
            clear_access(&handle, a.view.peer).await?;
            return Err(e);
        }
        Err(_) => return Err(failure("POOL_PREFLIGHT")),
    };
    match fresh.state {
        Availability::GpuBusy => return Err(failure("POOL_GPU_BUSY")),
        Availability::MemoryLow => return Err(failure("POOL_MEMORY_LOW")),
        Availability::ProbeUnavailable => return Err(failure("POOL_PROBE_UNAVAILABLE")),
        _ => (),
    }
    if fresh.ticket.as_ref() != Some(&r.ready.ticket) {
        return Err(stale());
    }
    let (a, r) = local(&handle, move |h| {
        if h.device_pool.confirming.as_ref() != Some(&r.view.review_id) {
            return Err(stale());
        }
        h.device_pool.confirming = None;
        super::super::resources::admit(&h.root, 2 * 1024 * 1024)?;
        compute::consume(
            h,
            r.extension_transfer.as_deref(),
            Destination::Pool,
            &r.request.question.text,
        )?;
        let a = record(&mut db(h)?, &r)?;
        Ok((a, r))
    })
    .await?;
    let req = transport(&a.view.endpoint, &a.cert, &a.view.device)?
        .post(format!("{}/v4/pool/tasks", a.view.endpoint))
        .bearer_auth(&a.key)
        .json(&r.request);
    let receipt: Receipt = match response(req).await {
        Ok(v) => v,
        Err(e) if e.code == "OWNED_DENIED" => {
            clear_access(&handle, a.view.peer).await?;
            return Err(e);
        }
        Err(_) => return Err(unknown(())),
    };
    save_receipt(&handle, a, r.view.review_id, r.view.digest, 0, receipt).await
}
pub(crate) async fn history(handle: String) -> Result<Vec<OwnedTask>> {
    local(&handle,|h|{
        let c=db(h)?;
        let mut stmt=c.prepare("SELECT t.id,t.peer,t.approval,
          CASE WHEN t.phase='unknown' AND t.revision=0 THEN 'unconfirmed' ELSE t.phase END,coalesce(j.model,p.model_sha256) FROM owned_tasks t
          JOIN owned_pool_jobs j ON t.id=j.id AND t.peer=j.peer
          JOIN owned_peers p ON t.peer=p.peer AND p.state='ready'
          JOIN owned_pool_members m ON m.peer=t.peer AND m.enabled=1
          ORDER BY t.phase IN ('unconfirmed','waiting_gpu','running','cancelling','cancel_pending','delete_pending') DESC,t.rowid DESC LIMIT 100").map_err(storage)?;
        stmt.query_map([],|r|Ok(OwnedTask{pool_model:r.get(4)?,id:r.get(0)?,peer:r.get(1)?,approval:r.get(2)?,phase:r.get(3)?,result:None,expires_unix:None}))
        .map_err(storage)?.collect::<rusqlite::Result<_>>().map_err(storage)
    }).await
}

#[cfg(test)]
mod tests {
    use super::super::pool_wire::{POOL_PROTOCOL, VideoMemory};
    use super::*;

    #[test]
    fn profiles_require_the_same_device_sample_and_distinct_authority() {
        let primary = Capacity {
            protocol: POOL_PROTOCOL.into(),
            device: Device {
                peer: uid(),
                device: digest("node"),
                model_sha256: MODEL.into(),
                backend: "nvidia-llama.cpp".into(),
                protocol: PROTOCOL.into(),
                context: 4096,
            },
            state: Availability::Idle,
            ticket: Some(Ticket {
                nonce: uid(),
                expires: 180,
            }),
            memory: Some(VideoMemory {
                free_mib: 12400,
                total_mib: 16384,
                minimum_mib: 2048,
            }),
        };
        let mut nine = primary.clone();
        nine.device.model_sha256 = QWEN35_9B.into();
        nine.memory.as_mut().unwrap().minimum_mib = 10500;
        let mut both = [primary, nine];
        assert!(validate_profiles(&both, 100).is_err());
        both[1].ticket.as_mut().unwrap().nonce = uid();
        assert!(validate_profiles(&both, 100).is_ok());
        assert!(validate_profiles(&both, 181).is_err());
        both[1].memory.as_mut().unwrap().free_mib = 9000;
        both[1].state = Availability::MemoryLow;
        both[1].ticket = None;
        assert!(validate_profiles(&both, 100).is_err());
        both[0].memory.as_mut().unwrap().free_mib = 9000;
        assert!(validate_profiles(&both, 100).is_ok());
        both[1].device.peer = uid();
        assert!(validate_profiles(&both, 100).is_err());
    }
}
