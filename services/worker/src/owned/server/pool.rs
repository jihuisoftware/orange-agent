use super::super::pool_wire::{Availability, Capacity, Dispatch, POOL_PROTOCOL, POOL_TTL, Ticket};
use super::*;
use std::{collections::HashMap, time::Instant};

#[derive(Default)]
pub(super) struct Tickets(HashMap<(String, String), (Instant, Ticket)>);
impl Tickets {
    pub(super) fn invalidate(&mut self) {
        self.0.clear();
    }
    fn fresh(stamp: Instant, t: &Ticket, at: i64) -> bool {
        stamp.elapsed() < Duration::from_secs(POOL_TTL as u64)
            && t.expires > at
            && t.expires <= at.saturating_add(POOL_TTL)
    }
    fn offer(&mut self, peer: &str, model: &str, at: i64) -> Result<Ticket> {
        self.0.retain(|_, (stamp, t)| Self::fresh(*stamp, t, at));
        if let Some((_, ticket)) = self.0.get(&(peer.to_owned(), model.to_owned())) {
            return Ok(ticket.clone());
        }
        if self.0.len() >= 128 {
            return Err(Error::Busy);
        }
        let ticket = Ticket {
            nonce: uuid::Uuid::new_v4().to_string(),
            expires: at + POOL_TTL,
        };
        self.0.insert(
            (peer.to_owned(), model.to_owned()),
            (Instant::now(), ticket.clone()),
        );
        Ok(ticket)
    }
    fn matches(&self, peer: &str, model: &str, ticket: &Ticket, at: i64) -> bool {
        self.0
            .get(&(peer.to_owned(), model.to_owned()))
            .is_some_and(|(stamp, t)| t == ticket && Self::fresh(*stamp, t, at))
    }
}
impl Node {
    fn pool_profile(&self, q: &Question) -> Result<&Config> {
        if !self.pool_enabled || (!self.config.accepts(q) && !self.pool_nine) {
            return Err(Error::Conflict);
        }
        self.text_profile(q)
    }
    fn availability(&self, at: i64) -> Result<Availability> {
        Ok(if self.closing {
            Availability::Closing
        } else if self.quarantined {
            Availability::Quarantined
        } else if self.store.paused()? {
            Availability::Paused
        } else if self.active.is_some() {
            Availability::Busy
        } else if self.store.scheduled_due(at)? {
            Availability::Scheduled
        } else {
            Availability::Idle
        })
    }
}
pub(super) async fn probe(
    State(shared): State<Shared>,
    headers: HeaderMap,
) -> Result<Json<Capacity>> {
    Ok(Json(
        observe(shared, super::link::Principal::Lan(headers), true, false)
            .await?
            .remove(0),
    ))
}

pub(super) async fn profiles(
    State(shared): State<Shared>,
    headers: HeaderMap,
) -> Result<Json<Vec<Capacity>>> {
    Ok(Json(
        observe(shared, super::link::Principal::Lan(headers), true, true).await?,
    ))
}

pub(super) async fn readiness(
    State(shared): State<Shared>,
    headers: HeaderMap,
) -> Result<Json<Capacity>> {
    Ok(Json(
        observe(shared, super::link::Principal::Lan(headers), false, false)
            .await?
            .remove(0),
    ))
}

// A single physical GPU observation is shared by every enabled profile.
fn for_profile(
    sample: &(Availability, Option<super::super::pool_wire::VideoMemory>),
    minimum: u32,
) -> (Availability, Option<super::super::pool_wire::VideoMemory>) {
    let (mut state, mut memory) = sample.clone();
    if let Some(m) = &mut memory {
        m.minimum_mib = m.minimum_mib.max(minimum);
        if m.free_mib < m.minimum_mib {
            state = Availability::MemoryLow;
        }
    }
    (state, memory)
}
pub(super) async fn observe(
    shared: Shared,
    principal: super::link::Principal,
    pool: bool,
    all: bool,
) -> Result<Vec<Capacity>> {
    let (peer, gpu, state) = {
        let n = shared.lock()?;
        (
            principal.peer(&n)?,
            n.config.nvidia.clone(),
            n.availability(now()?)?,
        )
    };
    let sample = if state == Availability::Idle {
        // A passive readiness check never records priority or reserves capacity.
        if !pool
            && gpu.is_some()
            && matches!(
                crate::account_gpu::account_lease(),
                Err(crate::broker::BrokerError::Occupied)
            )
        {
            (Availability::OwnerWait, None)
        } else {
            Permit::observe(gpu.as_ref()).await
        }
    } else {
        (state, None)
    };
    // Never hold the node mutex over external driver I/O. Re-authenticate
    // and re-evaluate higher priority states after the probe.
    let mut n = shared.lock()?;
    if principal.peer(&n)? != peer {
        return Err(Error::Denied);
    }
    let at = now()?;
    let sample = match n.availability(at)? {
        Availability::Idle => sample,
        other => (other, None),
    };
    if sample.0 != Availability::Idle {
        n.tickets.invalidate();
    }
    let mut profiles = vec![(
        n.config.model_id,
        n.config.nvidia.as_ref().map_or(0, |g| g.min_free_mib),
    )];
    if pool && all && n.pool_nine {
        let extra = &n.studio.as_ref().ok_or(Error::Config)?.config;
        profiles.push((
            extra.model_id,
            extra.nvidia.as_ref().ok_or(Error::Config)?.min_free_mib,
        ));
    }
    let mut results = Vec::new();
    for (profile, minimum) in profiles {
        let mut device = n.store.info(&peer);
        device.backend = n.config.backend().into();
        device.model_sha256 = profile.digest().into();
        let (state, memory) = for_profile(&sample, minimum);
        let ticket = if state != Availability::Idle {
            n.tickets
                .0
                .retain(|(_, model), _| model != profile.digest());
            None
        } else if pool {
            Some(n.tickets.offer(&peer, profile.digest(), at)?)
        } else {
            None
        };
        let result = Capacity {
            protocol: POOL_PROTOCOL.into(),
            device,
            state,
            memory,
            ticket,
        };
        let valid = if pool {
            result.valid(at)
        } else {
            result.valid_readiness()
        };
        if !valid {
            return Err(Error::Config);
        }
        results.push(result);
    }
    Ok(results)
}

pub(super) async fn submit(
    State(shared): State<Shared>,
    headers: HeaderMap,
    Json(req): Json<Dispatch>,
) -> Result<Json<Receipt>> {
    let gpu = {
        let n = shared.lock()?;
        let peer = n.peer(&headers)?;
        if let Some(old) = check_dispatch(&n, &req, &peer, now()?)? {
            return Ok(Json(old));
        }
        n.pool_profile(&req.question)?.nvidia.clone()
    };
    let permit = match Permit::acquire(gpu.as_ref()).await {
        Ok(permit) => permit,
        Err(_) => {
            shared.lock()?.tickets.invalidate();
            return Err(Error::Busy);
        }
    };
    let mut n = shared.lock()?;
    let peer = n.peer(&headers)?;
    let at = now()?;
    if let Some(old) = check_dispatch(&n, &req, &peer, at)? {
        return Ok(Json(old));
    }
    let profile = n.pool_profile(&req.question)?.model_id;
    let (view, new) = n.store.admit_pool_for(&peer, &req, at, profile)?;
    if new {
        shared.launch(&mut n, req.question, None, permit);
    }
    Ok(Json(view))
}

fn check_dispatch(n: &Node, req: &Dispatch, peer: &str, at: i64) -> Result<Option<Receipt>> {
    if !req.valid()
        || req.question.peer != peer
        || req.question.device != n.store.device
        || n.pool_profile(&req.question).is_err()
    {
        return Err(Error::Conflict);
    }
    // A lost reply can only recover the identical receipt, never launch again.
    match n.store.read(peer, &req.question.id, at) {
        Ok(old) if old.approval == req.approval => return Ok(Some(old)),
        Ok(_) => return Err(Error::Conflict),
        Err(Error::Missing) => (),
        Err(e) => return Err(e),
    }
    if !n
        .tickets
        .matches(peer, &req.question.model_sha256, &req.ticket, at)
        || n.availability(at)? != Availability::Idle
    {
        return Err(Error::Conflict);
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn memory_and_ticket_must_match_the_paired_model_and_query() {
        use crate::owned::pool_wire::VideoMemory;
        let mut c = Capacity {
            protocol: POOL_PROTOCOL.into(),
            device: Device {
                device: digest("test"),
                peer: uuid::Uuid::new_v4().to_string(),
                protocol: PROTOCOL.into(),
                backend: "nvidia-llama.cpp".into(),
                model_sha256: QWEN3_14B.into(),
                context: 4096,
            },
            state: Availability::Idle,
            memory: None,
            ticket: None,
        };
        assert!(!c.valid_readiness());
        c.memory = Some(VideoMemory {
            free_mib: 13499,
            total_mib: 16384,
            minimum_mib: 13500,
        });
        c.ticket = Some(
            Tickets::default()
                .offer("a", QWEN3_14B, 100)
                .expect("ticket"),
        );
        assert!(!c.valid(100));
        c.memory.as_mut().expect("memory sample").free_mib = 13500;
        assert!(c.valid(100));
        assert!(!c.valid_readiness());
        c.state = Availability::GpuBusy;
        assert!(!c.valid(100));
        c.ticket = None;
        assert!(c.valid_readiness());
        c.memory.as_mut().expect("memory sample").minimum_mib = 1024;
        assert!(!c.valid_readiness());
        c.memory.as_mut().expect("memory sample").minimum_mib = 13500;
        c.memory.as_mut().expect("memory sample").free_mib = 10000;
        c.state = Availability::MemoryLow;
        assert!(c.valid(100));
        c.device.backend = cpu_backend();
        assert!(!c.valid(100));
        c.state = Availability::OwnerWait;
        c.memory = None;
        assert!(!c.valid_readiness());
        c.device.backend = "nvidia-llama.cpp".into();
        assert!(c.valid_readiness());
        assert!(!c.valid(100));
        c.ticket = Some(Tickets::default().offer("a", QWEN3_14B, 100).unwrap());
        assert!(!c.valid_readiness() && !c.valid(100));
    }
    #[test]
    fn one_board_has_distinct_thresholds_and_nontransferable_tickets() {
        use crate::owned::pool_wire::VideoMemory;
        let sample = (
            Availability::Idle,
            Some(VideoMemory {
                free_mib: 7300,
                total_mib: 16384,
                minimum_mib: 2048,
            }),
        );
        let (small, a) = for_profile(&sample, 1024);
        let (large, b) = for_profile(&sample, 10500);
        assert_eq!(small, Availability::Idle);
        assert_eq!(large, Availability::MemoryLow);
        assert_eq!(a.unwrap().minimum_mib, 2048);
        assert_eq!(b.unwrap().minimum_mib, 10500);
        let mut tickets = Tickets::default();
        let half = tickets.offer("peer", MODEL, 100).unwrap();
        let nine = tickets.offer("peer", QWEN35_9B, 100).unwrap();
        assert_ne!(half.nonce, nine.nonce);
        assert!(!tickets.matches("peer", QWEN35_9B, &half, 104));
        assert!(!tickets.matches("peer", MODEL, &nine, 104));
        assert!(tickets.matches("peer", QWEN35_9B, &nine, 104));
        tickets.invalidate();
        assert!(!tickets.matches("peer", QWEN35_9B, &nine, 104));
        assert!(!tickets.matches("peer", MODEL, &half, 104));
    }
    #[test]
    fn refresh_does_not_extend_deadline_or_revive_old_capacity() {
        let mut t = Tickets::default();
        let a = t.offer("a", MODEL, 10).expect("ticket");
        assert_eq!(t.offer("a", MODEL, 98).expect("repeat"), a);
        assert!(!t.matches("b", MODEL, &a, 30));
        assert!(!t.matches("a", MODEL, &a, 9));
        assert!(!t.matches("a", MODEL, &a, 100));
        let b = t.offer("a", MODEL, 100).expect("new");
        assert_ne!(a.nonce, b.nonce);
        t.invalidate();
        assert!(!t.matches("a", MODEL, &b, 101));
    }
}
