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
    let mut n = shared.lock()?;
    let peer = n.peer(&headers)?;
    let mut device = n.store.info(&peer);
    device.backend = n.config.backend().into();
    let at = now()?;
    let state = n.availability(at)?;
    let ticket = if state == Availability::Idle {
        Some(n.tickets.offer(&peer, at)?)
    } else {
        None
    };
    Ok(Json(Capacity {
        protocol: POOL_PROTOCOL.into(),
        device,
        state,
        ticket,
    }))
}
pub(super) async fn submit(
    State(shared): State<Shared>,
    headers: HeaderMap,
    Json(req): Json<Dispatch>,
) -> Result<Json<Receipt>> {
    let mut n = shared.lock()?;
    let peer = n.peer(&headers)?;
    let at = now()?;
    if !req.valid()
        || req.question.peer != peer
        || req.question.device != n.store.device
        || req.question.backend != n.config.backend()
    {
        return Err(Error::Conflict);
    }
    // A lost reply can only recover the identical receipt, never launch again.
    match n.store.read(&peer, &req.question.id, at) {
        Ok(old) if old.approval == req.approval => return Ok(Json(old)),
        Ok(_) => return Err(Error::Conflict),
        Err(Error::Missing) => (),
        Err(e) => return Err(e),
    }
    if !n.tickets.matches(&peer, &req.ticket, at) || n.availability(at)? != Availability::Idle {
        return Err(Error::Conflict);
    }
    let (view, new) = n.store.admit_pool(&peer, &req, at)?;
    if new {
        shared.launch(&mut n, req.question, None);
    }
    Ok(Json(view))
}

#[cfg(test)]
mod tests {
    use super::*;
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
