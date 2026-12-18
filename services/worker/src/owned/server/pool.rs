use super::super::pool_wire::{Availability, Capacity, Dispatch, POOL_PROTOCOL, POOL_TTL, Ticket};
use super::*;
use std::{collections::HashMap, time::Instant};

#[derive(Default)]
pub(super) struct Tickets(HashMap<String, (Instant, Ticket)>);
impl Tickets {
    pub(super) fn invalidate(&mut self) {
        self.0.clear();
    }
    fn fresh(stamp: Instant, t: &Ticket, at: i64) -> bool {
        stamp.elapsed() < Duration::from_secs(POOL_TTL as u64)
            && t.expires > at
            && t.expires <= at.saturating_add(POOL_TTL)
    }
    fn offer(&mut self, peer: &str, at: i64) -> Result<Ticket> {
        self.0.retain(|_, (stamp, t)| Self::fresh(*stamp, t, at));
        if let Some((_, ticket)) = self.0.get(peer) {
            return Ok(ticket.clone());
        }
        if self.0.len() >= 128 {
            return Err(Error::Busy);
        }
        let ticket = Ticket {
            nonce: uuid::Uuid::new_v4().to_string(),
            expires: at + POOL_TTL,
        };
        self.0
            .insert(peer.to_owned(), (Instant::now(), ticket.clone()));
        Ok(ticket)
    }
    fn matches(&self, peer: &str, ticket: &Ticket, at: i64) -> bool {
        self.0
            .get(peer)
            .is_some_and(|(stamp, t)| t == ticket && Self::fresh(*stamp, t, at))
    }
}
impl Node {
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
    observe(shared, headers, true).await
}

pub(super) async fn readiness(
    State(shared): State<Shared>,
    headers: HeaderMap,
) -> Result<Json<Capacity>> {
    observe(shared, headers, false).await
}

async fn observe(shared: Shared, headers: HeaderMap, pool: bool) -> Result<Json<Capacity>> {
    let (peer, gpu, state) = {
        let n = shared.lock()?;
        (
            n.peer(&headers)?,
            n.config.nvidia.clone(),
            n.availability(now()?)?,
        )
    };
    let sample = if state == Availability::Idle {
        Permit::observe(gpu.as_ref()).await
    } else {
        (state, None)
    };
    // Never hold the node mutex over external driver I/O. Re-authenticate
    // and re-evaluate higher priority states after the probe.
    let mut n = shared.lock()?;
    if n.peer(&headers)? != peer {
        return Err(Error::Denied);
    }
    let mut device = n.store.info(&peer);
    device.backend = n.config.backend().into();
    let at = now()?;
    let (state, memory) = match n.availability(at)? {
        Availability::Idle => sample,
        other => (other, None),
    };
    let ticket = if state != Availability::Idle {
        n.tickets.invalidate();
        None
    } else if pool {
        Some(n.tickets.offer(&peer, at)?)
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
    Ok(Json(result))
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
        n.config.nvidia.clone()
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
    let (view, new) = n.store.admit_pool(&peer, &req, at)?;
    if new {
        shared.launch(&mut n, req.question, None, permit);
    }
    Ok(Json(view))
}

fn check_dispatch(n: &Node, req: &Dispatch, peer: &str, at: i64) -> Result<Option<Receipt>> {
    if !req.valid()
        || req.question.peer != peer
        || req.question.device != n.store.device
        || !n.config.accepts(&req.question)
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
    if !n.tickets.matches(peer, &req.ticket, at) || n.availability(at)? != Availability::Idle {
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
        c.ticket = Some(Tickets::default().offer("a", 100).expect("ticket"));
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
    }
    #[test]
    fn refresh_does_not_extend_deadline_or_revive_old_capacity() {
        let mut t = Tickets::default();
        let a = t.offer("a", 10).expect("ticket");
        assert_eq!(t.offer("a", 98).expect("repeat"), a);
        assert!(!t.matches("b", &a, 30));
        assert!(!t.matches("a", &a, 9));
        assert!(!t.matches("a", &a, 100));
        let b = t.offer("a", 100).expect("new");
        assert_ne!(a.nonce, b.nonce);
        t.invalidate();
        assert!(!t.matches("a", &b, 101));
    }
}
