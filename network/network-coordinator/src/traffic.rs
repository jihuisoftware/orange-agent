//! An operator sets a ceiling once per personal binding. This is a traffic
//! guard only; byte reservations never touch the user's credit ledger.
use super::*;
use network_relay::{Allowance, BLOCK_BYTES, DEFAULT_BYTES, Error, Traffic};
use std::sync::Mutex;

#[derive(Debug, serde::Serialize, PartialEq, Eq)]
pub struct TrafficUsage {
    pub limit_bytes: u32,
    pub reserved_bytes: u32,
    pub unreserved_bytes: u32,
}

struct Source {
    db: Mutex<Authority>,
    binding: Binding,
}
impl Allowance for Source {
    fn reserve(&self, bytes: u64) -> std::result::Result<u64, Error> {
        if !(1..=BLOCK_BYTES).contains(&bytes) {
            return Err(Error::Invalid);
        }
        let mut authority = self.db.lock().map_err(|_| Error::Unavailable)?;
        authority
            .reserve_traffic(&self.binding, bytes)
            .map_err(|e| match e {
                Refusal::Busy => Error::Exhausted,
                // A final QUIC frame can cross a block boundary after the
                // revocation commit but before the relay watcher shuts down.
                // Never refill. Only an exact, durable withdrawal is terminal.
                Refusal::Denied if authority.withdrawn(&self.binding) == Ok(true) => {
                    Error::Withdrawn
                }
                _ => Error::Unavailable,
            })
    }
}

impl Authority {
    fn withdrawn(&self, b: &Binding) -> Result<bool> {
        self.db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM bindings
               WHERE id=? AND caller=? AND node=? AND epoch-1=? AND revoked=1)",
                params![b.id, b.caller, b.node, b.epoch],
                |row| row.get(0),
            )
            .map_err(unavailable)
    }

    /// The relay may have closed before the caller saw its last reply.
    /// Read durable state only. Never retire, reopen or replace a binding here.
    pub fn withdrawal_receipt(
        &self,
        b: &Binding,
        key: &orange_network::SecretKey,
    ) -> Result<String> {
        if !b.valid() || !self.withdrawn(b)? {
            return Err(Refusal::Denied);
        }
        let message = orange_network::withdrawal_statement(&key.public().to_string(), b)
            .map_err(|_| Refusal::Denied)?;
        Ok(format!(
            "ow1.{}",
            hex::encode(key.sign(&message).to_bytes())
        ))
    }

    pub fn traffic_usage(&self, b: &Binding) -> Result<Option<TrafficUsage>> {
        if !b.valid() {
            return Err(Refusal::Denied);
        }
        self.db
            .query_row(
                "SELECT q.limit_bytes,q.reserved_bytes,q.limit_bytes-q.reserved_bytes
            FROM relay_allowances q JOIN bindings b ON b.id=q.binding
            WHERE b.id=? AND b.caller=? AND b.node=? AND b.epoch-b.revoked=?",
                params![b.id, b.caller, b.node, b.epoch],
                |r| {
                    Ok(TrafficUsage {
                        limit_bytes: r.get(0)?,
                        reserved_bytes: r.get(1)?,
                        unreserved_bytes: r.get(2)?,
                    })
                },
            )
            .optional()
            .map_err(unavailable)
    }
    /// The owner-only provisioning CLI opens a separate connection for
    /// accounting. Omitted limits reuse the original limit on restart.
    pub fn relay_traffic(mut self, b: &Binding, limit: Option<u64>) -> Result<Traffic> {
        if !b.valid() || limit.is_some_and(|n| !(BLOCK_BYTES..=DEFAULT_BYTES).contains(&n)) {
            return Err(Refusal::Denied);
        }
        self.db
            .busy_timeout(std::time::Duration::from_millis(500))
            .map_err(unavailable)?;
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(unavailable)?;
        let active:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM bindings
            WHERE id=? AND caller=? AND node=? AND epoch=? AND revoked=0 AND (expires>? OR (caller_ok=1 AND node_ok=1)))",
            params![b.id,b.caller,b.node,b.epoch,now()?],|r|r.get(0)).map_err(unavailable)?;
        if !active {
            return Err(Refusal::Denied);
        }
        tx.execute("INSERT INTO relay_allowances(binding,limit_bytes) VALUES(?,?) ON CONFLICT(binding) DO NOTHING",
            params![b.id,u32::try_from(limit.unwrap_or(DEFAULT_BYTES)).map_err(unavailable)?]).map_err(unavailable)?;
        let (stored, reserved): (u32, u32) = tx
            .query_row(
                "SELECT limit_bytes,reserved_bytes FROM relay_allowances WHERE binding=?",
                [&b.id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(unavailable)?;
        if limit.is_some_and(|n| n != u64::from(stored)) {
            return Err(Refusal::Denied);
        }
        if reserved >= stored {
            return Err(Refusal::Busy);
        }
        tx.commit().map_err(unavailable)?;
        Ok(Traffic::durable(Source {
            db: Mutex::new(self),
            binding: b.clone(),
        }))
    }
    fn reserve_traffic(&mut self, b: &Binding, bytes: u64) -> Result<u64> {
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(unavailable)?;
        let remaining:u32=tx.query_row(
            "SELECT q.limit_bytes-q.reserved_bytes FROM relay_allowances q JOIN bindings b ON b.id=q.binding
             WHERE b.id=? AND b.caller=? AND b.node=? AND b.epoch=? AND b.revoked=0
               AND (b.expires>? OR (b.caller_ok=1 AND b.node_ok=1))",
            params![b.id,b.caller,b.node,b.epoch,now()?], |r|r.get(0)).optional().map_err(unavailable)?.ok_or(Refusal::Denied)?;
        if remaining == 0 {
            return Err(Refusal::Busy);
        }
        let n = remaining.min(u32::try_from(bytes).map_err(unavailable)?);
        tx.execute(
            "UPDATE relay_allowances SET reserved_bytes=reserved_bytes+? WHERE binding=?",
            params![n, b.id],
        )
        .map_err(unavailable)?;
        tx.commit().map_err(unavailable)?;
        Ok(u64::from(n))
    }

    /// Local emergency withdrawal remains possible with a completely
    /// exhausted or inaccessible relay. This cannot enable a binding.
    pub fn retire(&mut self, b: &Binding) -> Result<()> {
        if !b.valid() {
            return Err(Refusal::Denied);
        }
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(unavailable)?;
        let changed = tx
            .execute(
                "UPDATE bindings SET epoch=epoch+1,revoked=1,presence=NULL,live_until=0
               WHERE id=? AND caller=? AND node=? AND epoch=? AND revoked=0",
                params![b.id, b.caller, b.node, b.epoch],
            )
            .map_err(unavailable)?;
        if changed == 0 {
            let done:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM bindings WHERE id=? AND caller=? AND node=? AND epoch=? AND revoked=1)",
                params![b.id,b.caller,b.node,b.epoch+1],|r|r.get(0)).map_err(unavailable)?;
            if !done {
                return Err(Refusal::Denied);
            }
        }
        tx.execute("DELETE FROM permits WHERE binding=?", [&b.id])
            .map_err(unavailable)?;
        tx.commit().map_err(unavailable)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn post_revocation_refill_is_distinct_from_a_storage_failure() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("control.sqlite");
        let open = || Authority::open(&path).unwrap();
        let binding = open().propose("1".repeat(64), "2".repeat(64)).unwrap();
        let source = Source {
            db: Mutex::new(open()),
            binding: binding.clone(),
        };
        assert!(matches!(
            source.reserve(BLOCK_BYTES),
            Err(Error::Unavailable)
        ));
        open().relay_traffic(&binding, None).unwrap();
        assert_eq!(source.reserve(BLOCK_BYTES).unwrap(), BLOCK_BYTES);
        let prior = open().traffic_usage(&binding).unwrap();
        open().retire(&binding).unwrap();
        assert!(matches!(source.reserve(BLOCK_BYTES), Err(Error::Withdrawn)));
        assert_eq!(open().traffic_usage(&binding).unwrap(), prior);
        let mut unrelated = binding;
        unrelated.node = "3".repeat(64);
        let wrong = Source {
            db: Mutex::new(open()),
            binding: unrelated,
        };
        assert!(matches!(
            wrong.reserve(BLOCK_BYTES),
            Err(Error::Unavailable)
        ));
    }

    #[test]
    fn restart_and_simultaneous_reservations_cannot_refill_traffic() {
        let tmp = tempfile::tempdir().expect("scratch");
        let path = tmp.path().join("control.sqlite");
        let open = || Authority::open(&path).expect("database");
        let b = open()
            .propose("1".repeat(64), "2".repeat(64))
            .expect("binding");
        let cap = 2 * BLOCK_BYTES + 123;
        let _ = open().relay_traffic(&b, Some(cap)).expect("meter");
        assert!(open().relay_traffic(&b, Some(cap + 1)).is_err());
        let mut other = b.clone();
        other.node = "3".repeat(64);
        assert!(open().relay_traffic(&other, None).is_err());
        assert!(open().retire(&other).is_err());
        let handles: Vec<_> = (0..6)
            .map(|_| {
                let mut store = open();
                let permit = b.clone();
                std::thread::spawn(move || store.reserve_traffic(&permit, BLOCK_BYTES))
            })
            .collect();
        let mut amounts = Vec::new();
        for thread in handles {
            match thread.join().expect("join") {
                Ok(n) => amounts.push(n),
                Err(Refusal::Busy) => {}
                err => panic!("unexpected reservation {err:?}"),
            }
        }
        amounts.sort_unstable();
        assert_eq!(amounts, [123, BLOCK_BYTES, BLOCK_BYTES]);
        let usage = open().traffic_usage(&b).expect("usage").expect("limits");
        assert_eq!(usage.unreserved_bytes, 0);
        assert_eq!(u64::from(usage.reserved_bytes), cap);
        assert!(open().relay_traffic(&b, None).is_err());
        assert!(
            open()
                .db
                .execute("UPDATE relay_allowances SET reserved_bytes=0", [])
                .is_err()
        );
        open().retire(&b).expect("local denial after exhaustion");
        open().retire(&b).expect("same withdrawal");
        assert!(!open().relay_allowed(&b).expect("blocked"));
        assert_eq!(
            open().traffic_usage(&b).expect("after retirement"),
            Some(usage)
        );
        let new = open()
            .propose(b.caller.clone(), b.node.clone())
            .expect("fresh binding");
        assert!(
            open()
                .traffic_usage(&new)
                .expect("no inherited meter")
                .is_none()
        );
        assert_eq!(
            open().decide(&b.caller, Control::Approve { binding: b.clone() }),
            Err(Refusal::Stale)
        );
    }
}
