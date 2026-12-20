//! Personal rendezvous authority. Only an operator can propose a pair locally;
//! both authenticated endpoints must approve its full tuple before first use.
use orange_network_protocol::{
    Binding, CHALLENGE_SECONDS, Control, Decision, PERMIT_SECONDS, PRESENCE_SECONDS, Permit,
    Refusal, hex_digest, new_id, valid_id,
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use std::{
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

type Result<T> = std::result::Result<T, Refusal>;
fn unavailable<T>(_: T) -> Refusal {
    Refusal::Unavailable
}
fn now() -> Result<i64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(unavailable)?
        .as_secs()
        .try_into()
        .map_err(unavailable)
}

mod traffic;
pub use traffic::TrafficUsage;

pub struct Authority {
    db: Connection,
}
impl Authority {
    pub fn open(path: &Path) -> Result<Self> {
        Self::init(Connection::open(path).map_err(unavailable)?)
    }
    fn init(db: Connection) -> Result<Self> {
        db.execute_batch("PRAGMA foreign_keys=ON;
            PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS bindings(
              id TEXT PRIMARY KEY, caller TEXT NOT NULL, node TEXT NOT NULL, epoch INTEGER NOT NULL,
              expires INTEGER NOT NULL, caller_ok INTEGER NOT NULL DEFAULT 0, node_ok INTEGER NOT NULL DEFAULT 0,
              revoked INTEGER NOT NULL DEFAULT 0,
              presence TEXT, seq INTEGER NOT NULL DEFAULT 0, live_until INTEGER NOT NULL DEFAULT 0,
              CHECK(caller<>node)
            ) WITHOUT ROWID;
            CREATE UNIQUE INDEX IF NOT EXISTS unique_active_pair ON bindings(caller,node) WHERE revoked=0;
            CREATE INDEX IF NOT EXISTS pending_expiry ON bindings(expires)
                WHERE revoked=0 AND (caller_ok=0 OR node_ok=0);
            CREATE TABLE IF NOT EXISTS permits(
              id TEXT PRIMARY KEY,binding TEXT NOT NULL REFERENCES bindings(id),
              deadline INTEGER NOT NULL, contents TEXT NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS relay_allowances(
              binding TEXT PRIMARY KEY REFERENCES bindings(id),
              limit_bytes INTEGER NOT NULL CHECK(limit_bytes BETWEEN 65536 AND 268435456),
              reserved_bytes INTEGER NOT NULL DEFAULT 0 CHECK(reserved_bytes BETWEEN 0 AND limit_bytes)
            ) WITHOUT ROWID;
            CREATE TRIGGER IF NOT EXISTS retain_traffic_budget BEFORE UPDATE ON relay_allowances
            WHEN OLD.binding<>NEW.binding OR OLD.limit_bytes<>NEW.limit_bytes OR NEW.reserved_bytes<OLD.reserved_bytes
            BEGIN SELECT RAISE(ABORT,'relay allowance cannot be reset'); END;
            CREATE TRIGGER IF NOT EXISTS retain_traffic_history BEFORE DELETE ON relay_allowances
            BEGIN SELECT RAISE(ABORT,'relay allowance must be retained'); END;
            CREATE INDEX IF NOT EXISTS deadlines ON permits(deadline);
            CREATE INDEX IF NOT EXISTS for_binding ON permits(binding);").map_err(unavailable)?;
        Ok(Self { db })
    }
    /// A pending pair needs relay access for mutual approval, but never
    /// beyond its challenge window. A replacement pair has a different ID.
    pub fn relay_allowed(&self, b: &Binding) -> Result<bool> {
        self.relay_allowed_at(b, now()?)
    }
    fn relay_allowed_at(&self, b: &Binding, at: i64) -> Result<bool> {
        if !b.valid() {
            return Err(Refusal::Denied);
        }
        self.db.query_row("SELECT EXISTS(SELECT 1 FROM bindings WHERE id=? AND caller=? AND node=? AND epoch=? AND revoked=0 AND (expires>? OR (caller_ok=1 AND node_ok=1)))",
            params![b.id,b.caller,b.node,b.epoch,at], |r|r.get(0)).map_err(unavailable)
    }
    pub fn propose(&mut self, caller: String, node: String) -> Result<Binding> {
        let b = Binding {
            id: new_id(),
            caller,
            node,
            epoch: 1,
        };
        if !b.valid() {
            return Err(Refusal::Denied);
        }
        let t = now()?;
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(unavailable)?;
        // Only the same pair can block a new registration. Alleviate
        // expired challenge backlogs without scanning every active pair.
        tx.prepare_cached(
            "UPDATE bindings SET revoked=1,epoch=epoch+1
           WHERE caller=? AND node=? AND revoked=0 AND expires<=? AND (caller_ok=0 OR node_ok=0)",
        )
        .map_err(unavailable)?
        .execute(params![b.caller, b.node, t])
        .map_err(unavailable)?;
        tx.prepare_cached(
            "UPDATE bindings SET revoked=1,epoch=epoch+1
           WHERE id IN (SELECT id FROM bindings WHERE revoked=0 AND expires<=?
             AND (caller_ok=0 OR node_ok=0) ORDER BY expires LIMIT 32)",
        )
        .map_err(unavailable)?
        .execute([t])
        .map_err(unavailable)?;
        let inserted = tx
            .execute(
                "INSERT OR IGNORE INTO bindings(id,caller,node,epoch,expires) VALUES (?,?,?,?,?)",
                params![b.id, b.caller, b.node, b.epoch, t + CHALLENGE_SECONDS],
            )
            .map_err(unavailable)?;
        if inserted != 1 {
            return Err(Refusal::Busy);
        }
        tx.commit().map_err(unavailable)?;
        Ok(b)
    }

    /// 'actor' must come from the authenticated connection, never the body.
    pub fn decide(&mut self, actor: &str, op: Control) -> Result<Decision> {
        self.at(actor, op, now()?)
    }
    fn at(&mut self, actor: &str, op: Control, t: i64) -> Result<Decision> {
        use Refusal::*;
        let b = op.binding();
        if !b.valid() || (actor != b.caller && actor != b.node) {
            return Err(Denied);
        }
        let caller = actor == b.caller;
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(unavailable)?;
        let (epoch,revoked,expires,mut c,mut n,session,seq,until)=tx.prepare_cached(
            "SELECT epoch,revoked,expires,caller_ok,node_ok,presence,seq,live_until FROM bindings
            WHERE id=? AND caller=? AND node=?").map_err(unavailable)?
            .query_row(params![b.id,b.caller,b.node],|r|Ok((
                r.get::<_,i64>(0)?,r.get::<_,bool>(1)?,r.get::<_,i64>(2)?,r.get::<_,bool>(3)?,
                r.get::<_,bool>(4)?,r.get::<_,Option<String>>(5)?,r.get::<_,i64>(6)?,r.get::<_,i64>(7)?
            ))).optional().map_err(unavailable)?.ok_or(Denied)?;
        if revoked && matches!(op, Control::Revoke { .. }) && b.epoch + 1 == epoch {
            return Ok(Decision::Revoked);
        }
        if revoked || b.epoch != epoch {
            return Err(Stale);
        }
        // A burst of expired one-use permits must not make a revocation
        // wait for an unbounded table cleanup. Claim checks its own expiry.
        tx.prepare_cached(
            "DELETE FROM permits WHERE id IN
            (SELECT id FROM permits WHERE deadline<=? ORDER BY deadline LIMIT 32)",
        )
        .map_err(unavailable)?
        .execute([t])
        .map_err(unavailable)?;
        let clear = || {
            tx.execute("DELETE FROM permits WHERE binding=?", [&b.id])
                .map_err(unavailable)
        };
        let reply = match &op {
            Control::Revoke { .. } => {
                clear()?;
                tx.execute("UPDATE bindings SET epoch=epoch+1,revoked=1,presence=NULL,live_until=0 WHERE id=?",[&b.id]).map_err(unavailable)?;
                Decision::Revoked
            }
            Control::Approve { .. } => {
                if !(c && n) && t >= expires {
                    return Err(Stale);
                }
                if caller {
                    c = true
                } else {
                    n = true
                }
                tx.execute(
                    "UPDATE bindings SET caller_ok=?,node_ok=? WHERE id=?",
                    params![c, n, b.id],
                )
                .map_err(unavailable)?;
                if c && n {
                    Decision::Ready
                } else {
                    Decision::Pending
                }
            }
            _ if !(c && n) => return Err(Denied),
            Control::Open { .. } if !caller => {
                clear()?;
                let presence = new_id();
                let until = t + PRESENCE_SECONDS;
                tx.execute(
                    "UPDATE bindings SET seq=0,presence=?,live_until=? WHERE id=?",
                    params![presence, until, b.id],
                )
                .map_err(unavailable)?;
                Decision::Present { presence, until }
            }
            Control::Renew {
                presence, sequence, ..
            } if !caller => {
                if session.as_ref() != Some(presence)
                    || until <= t
                    || *sequence != seq + 1
                    || *sequence == i64::MAX
                {
                    return Err(Stale);
                }
                let until = t + PRESENCE_SECONDS;
                tx.execute(
                    "UPDATE bindings SET seq=?,live_until=? WHERE id=?",
                    params![sequence, until, b.id],
                )
                .map_err(unavailable)?;
                Decision::Present {
                    presence: presence.clone(),
                    until,
                }
            }
            Control::Close { presence, .. } if !caller => {
                if session.as_ref() != Some(presence) {
                    return Err(Stale);
                }
                clear()?;
                tx.execute(
                    "UPDATE bindings SET presence=NULL,live_until=0 WHERE id=?",
                    [&b.id],
                )
                .map_err(unavailable)?;
                Decision::Closed
            }
            Control::Locate {
                operation,
                request_hash,
                ..
            } if caller => {
                if !hex_digest(request_hash) {
                    return Err(Denied);
                }
                if until <= t {
                    return Err(Offline);
                }
                let presence = session.ok_or(Offline)?;
                // At most sixteen per binding. Reclaim this binding's slots
                // even if older expirations on other pairs filled the batch.
                tx.prepare_cached("DELETE FROM permits WHERE binding=? AND deadline<=?")
                    .map_err(unavailable)?
                    .execute(params![b.id, t])
                    .map_err(unavailable)?;
                let count: u32 = tx
                    .query_row(
                        "SELECT COUNT(*) FROM permits WHERE binding=?",
                        [&b.id],
                        |r| r.get(0),
                    )
                    .map_err(unavailable)?;
                if count >= 16 {
                    return Err(Busy);
                }
                let permit = Permit {
                    id: new_id(),
                    binding: b.clone(),
                    presence,
                    request_hash: request_hash.clone(),
                    operation: *operation,
                    until: until.min(t + PERMIT_SECONDS),
                };
                tx.execute(
                    "INSERT INTO permits(id,binding,deadline,contents) VALUES (?,?,?,?)",
                    params![
                        permit.id,
                        b.id,
                        permit.until,
                        serde_json::to_string(&permit).map_err(unavailable)?
                    ],
                )
                .map_err(unavailable)?;
                Decision::Located { permit }
            }
            Control::Claim { permit } if !caller => {
                if !valid_id(&permit.id)
                    || session.as_ref() != Some(&permit.presence)
                    || until <= t
                    || permit.until <= t
                {
                    return Err(Stale);
                }
                let changed=tx.execute("DELETE FROM permits WHERE id=? AND binding=? AND deadline>? AND contents=?",
                    params![permit.id,b.id,t,serde_json::to_string(permit).map_err(unavailable)?]).map_err(unavailable)?;
                if changed != 1 {
                    return Err(Used);
                }
                Decision::Granted
            }
            _ => return Err(Denied),
        };
        tx.commit().map_err(unavailable)?;
        Ok(reply)
    }
}

/// Each decision takes a short, serialized local transaction. Never hold
/// the SQLite lock during a network operation.
pub async fn serve(
    endpoint: &orange_network::Network,
    db: Authority,
) -> orange_network::Result<()> {
    serve_scope(endpoint, db, None).await
}

async fn serve_scope(
    endpoint: &orange_network::Network,
    db: Authority,
    scope: Option<Binding>,
) -> orange_network::Result<()> {
    let authority = std::sync::Arc::new(std::sync::Mutex::new(db));
    endpoint
        .serve_control(move |peer, request| {
            let permitted = scope.as_ref().is_none_or(|b| request.binding() == b);
            let state = authority.clone();
            async move {
                if !permitted {
                    return Decision::Rejected {
                        reason: Refusal::Denied,
                    };
                }
                let outcome = tokio::task::spawn_blocking(move || {
                    state.lock().map_err(unavailable)?.decide(&peer, request)
                })
                .await
                .map_err(unavailable)
                .and_then(|v| v);
                outcome.unwrap_or_else(|reason| Decision::Rejected { reason })
            }
        })
        .await
}

/// Co-located pilot only. A dedicated transport has exactly one lifetime
/// and one binding. These checks also notice revocation by a second process.
pub async fn serve_binding(
    endpoint: &orange_network::Network,
    db: Authority,
    b: Binding,
    observer: Authority,
) -> orange_network::Result<()> {
    use std::time::Duration;
    let scope = b.clone();
    let watch = async move {
        let mut observer = observer;
        loop {
            tokio::time::sleep(Duration::from_millis(200)).await;
            let query = b.clone();
            let checked = tokio::task::spawn_blocking(move || {
                observer.relay_allowed(&query).map(|live| (observer, live))
            });
            let (db, live) = tokio::time::timeout(Duration::from_secs(1), checked)
                .await
                .map_err(unavailable)?
                .map_err(unavailable)??;
            if !live {
                // The transaction has already fenced claims. Give the peer
                // time to read the revocation receipt before dropping sockets.
                tokio::time::sleep(Duration::from_millis(350)).await;
                return Ok(());
            }
            observer = db;
        }
    };
    tokio::select! {
        result=serve_scope(endpoint,db,Some(scope))=>result,
        result=watch=>result,
    }
}

#[cfg(unix)]
pub mod provisioning;

#[cfg(test)]
mod tests;
