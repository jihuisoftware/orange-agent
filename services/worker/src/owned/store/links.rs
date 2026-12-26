//! Access to an owned endpoint never authorizes a new network path by itself.
//! Keep identities local. Recovered rows restore connectivity, never a job.
use super::super::network_wire::{Approval, Enrollment, Registration, Route};
use super::*;
use orange_network::SecretKey;

pub(super) fn open(db: &Connection) -> Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS personal_links(
        id TEXT PRIMARY KEY,peer TEXT NOT NULL REFERENCES peers(id),caller TEXT NOT NULL,
        node TEXT UNIQUE NOT NULL,expires INTEGER NOT NULL,secret BLOB,
        status TEXT NOT NULL CHECK(status IN('pending','approved','ready','revoking','revoked')),
        route TEXT, binding TEXT UNIQUE,
        CHECK((status='revoked' AND secret IS NULL) OR (status<>'revoked' AND length(secret)=32))
    );
    -- Local denial is immediate. Awaiting a remote revocation receipt must
    -- not block a separately approved, fresh-key enrollment.
    CREATE UNIQUE INDEX IF NOT EXISTS one_live_personal_link ON personal_links(peer)
        WHERE status IN('pending','approved','ready');
    DROP INDEX IF EXISTS one_personal_link_per_peer;
    CREATE TABLE IF NOT EXISTS personal_link_attempts(
        id TEXT PRIMARY KEY REFERENCES personal_links(id),
        attempts INTEGER NOT NULL CHECK(attempts BETWEEN 1 AND 8),
        retry_at INTEGER CHECK(retry_at>0),
        CHECK((attempts=8)=(retry_at IS NULL))
    );
    CREATE TRIGGER IF NOT EXISTS personal_link_retire_attempts
      AFTER UPDATE OF status ON personal_links
      WHEN OLD.status<>NEW.status AND NEW.status IN ('revoking','revoked')
      BEGIN DELETE FROM personal_link_attempts WHERE id=NEW.id; END;",
    )?;
    Ok(())
}

pub(super) fn revoke_peer(tx: &Connection, peer: &str) -> Result<()> {
    tx.execute("UPDATE personal_links SET status=CASE WHEN route IS NULL THEN 'revoked' ELSE 'revoking' END,
        secret=CASE WHEN route IS NULL THEN NULL ELSE secret END WHERE peer=? AND status!='revoked'",[peer])?;
    Ok(())
}

impl Store {
    fn retire_expired(&self, at: i64) -> Result<()> {
        self.db.execute("UPDATE personal_links SET status='revoked',secret=NULL WHERE status IN ('pending','approved') AND expires<=?",[at])?;
        Ok(())
    }
    pub(in crate::owned) fn registration(
        &self,
        peer: &str,
        id: &str,
        at: i64,
    ) -> Result<Enrollment> {
        self.retire_expired(at)?;
        let (caller,node,expires,state,data):(String,String,i64,String,Option<String>)=self.db.query_row(
            "SELECT caller,node,expires,status,route FROM personal_links WHERE peer=? AND id=?",
            params![peer,id],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?)))
            .optional()?.ok_or(Error::Missing)?;
        let registration = Registration {
            request_id: id.into(),
            peer: peer.into(),
            device: self.device.clone(),
            caller,
        };
        let route = data
            .as_deref()
            .map(serde_json::from_str::<Route>)
            .transpose()
            .map_err(|_| Error::Config)?;
        if !registration.valid()
            || route
                .as_ref()
                .is_some_and(|r| !r.valid(&registration, &node))
        {
            return Err(Error::Config);
        }
        Ok(Enrollment {
            registration,
            node,
            expires,
            state,
            route,
        })
    }
    pub(in crate::owned) fn request_link(
        &self,
        peer: &str,
        r: Registration,
        at: i64,
    ) -> Result<Enrollment> {
        if !r.valid() || r.peer != peer || r.device != self.device {
            return Err(Error::Denied);
        }
        self.retire_expired(at)?;
        match self.registration(peer, &r.request_id, at) {
            Ok(existing) => {
                return if r == existing.registration {
                    Ok(existing)
                } else {
                    Err(Error::Conflict)
                };
            }
            Err(Error::Missing) => {}
            Err(err) => return Err(err),
        }
        let key = SecretKey::generate();
        let node = key.public().to_string();
        let inserted = self.db.execute(
            "INSERT OR IGNORE INTO personal_links(id,peer,caller,node,expires,secret,status)
            SELECT ?,?,?,?,?,?,'pending' WHERE EXISTS(SELECT 1 FROM peers WHERE id=? AND revoked=0)
            AND NOT EXISTS(SELECT 1 FROM personal_links WHERE caller=? AND status='revoking')
            AND (SELECT count(*) FROM personal_links WHERE status!='revoked')<8",
            params![
                r.request_id,
                peer,
                r.caller,
                node,
                at + 300,
                key.to_bytes().as_slice(),
                peer,
                r.caller
            ],
        )?;
        if inserted != 1 {
            return Err(Error::Conflict);
        }
        self.registration(peer, &r.request_id, at)
    }
    pub(in crate::owned) fn allow_link(&self, approval: Approval, at: i64) -> Result<()> {
        let r = &approval.registration;
        let current = self.registration(&r.peer, &r.request_id, at)?;
        if r != &current.registration
            || !approval.route.valid(r, &current.node)
            || current.expires <= at
        {
            return Err(Error::Denied);
        }
        let encoded = serde_json::to_string(&approval.route).map_err(|_| Error::Config)?;
        let inserted=self.db.execute("UPDATE OR IGNORE personal_links SET route=?,binding=?,status='approved'
            WHERE id=? AND peer=? AND status='pending' AND expires>? AND EXISTS(SELECT 1 FROM peers WHERE id=? AND revoked=0)",
            params![encoded,approval.route.binding.id,r.request_id,r.peer,at,r.peer])?;
        if inserted != 1 {
            return Err(Error::Conflict);
        }
        Ok(())
    }
    pub(in crate::owned) fn links(&self, at: i64) -> Result<Vec<Enrollment>> {
        self.retire_expired(at)?;
        let mut query = self.db.prepare(
            "SELECT peer,id FROM personal_links WHERE status!='revoked' ORDER BY expires",
        )?;
        let rows = query
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows.into_iter()
            .map(|(peer, id)| self.registration(&peer, &id, at))
            .collect()
    }
    // Persist before dial. A restart cannot silently reset an exhausted
    // attempt budget. A withdrawal starts its own bounded control attempts.
    pub(in crate::owned) fn begin_dial(&self, id: &str, at: i64) -> Result<bool> {
        let jitter = i64::from(uuid::Uuid::new_v4().as_bytes()[0]);
        let count = self.db.execute(
            "INSERT INTO personal_link_attempts(id,attempts,retry_at)
          SELECT id,1,?2+2 FROM personal_links WHERE id=?1 AND route IS NOT NULL AND
            (status IN ('ready','revoking') OR (status='approved' AND expires>?2))
          ON CONFLICT(id) DO UPDATE SET attempts=attempts+1,
            retry_at=CASE WHEN attempts<7 THEN ?2+(1 << (attempts+1))+(?3 % (1 << attempts)) END
          WHERE attempts<8 AND retry_at<=?2",
            params![id, at, jitter],
        )?;
        Ok(count == 1)
    }
    pub(in crate::owned) fn dial_succeeded(&self, id: &str) -> Result<()> {
        self.db.execute("DELETE FROM personal_link_attempts WHERE id=? AND EXISTS(
             SELECT 1 FROM personal_links WHERE id=personal_link_attempts.id AND status IN('approved','ready'))",[id])?;
        Ok(())
    }
    pub(in crate::owned) fn restart_dial(&self, id: &str, at: i64) -> Result<()> {
        if self.db.execute(
            "DELETE FROM personal_link_attempts WHERE id=?1 AND retry_at IS NULL AND
            EXISTS(SELECT 1 FROM personal_links WHERE id=?1 AND (status IN ('ready','revoking') OR
            (status='approved' AND expires>?2)))",
            params![id, at],
        )? != 1
        {
            return Err(Error::Conflict);
        }
        Ok(())
    }
    pub(in crate::owned) fn redials(&self) -> Result<Vec<serde_json::Value>> {
        let mut q = self
            .db
            .prepare("SELECT id,attempts,retry_at FROM personal_link_attempts ORDER BY id")?;
        Ok(q.query_map([], |r| {
            Ok(serde_json::json!({"request_id":r.get::<_,String>(0)?,
            "attempts":r.get::<_,i64>(1)?,"retry_unix":r.get::<_,Option<i64>>(2)?}))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?)
    }
    pub(in crate::owned) fn link_key(&self, id: &str) -> Result<SecretKey> {
        let data:Vec<u8>=self.db.query_row("SELECT secret FROM personal_links WHERE id=? AND status IN ('approved','ready','revoking')",
            [id],|r|r.get(0)).optional()?.ok_or(Error::Denied)?;
        Ok(SecretKey::from_bytes(
            data.as_slice().try_into().map_err(|_| Error::Config)?,
        ))
    }
    pub(in crate::owned) fn acknowledge_link(&self, id: &str, at: i64) -> Result<()> {
        if self.db.execute("UPDATE personal_links SET status='ready' WHERE id=? AND (status='ready' OR (status='approved' AND expires>?))
            AND EXISTS(SELECT 1 FROM peers WHERE id=personal_links.peer AND revoked=0)",params![id,at])?!=1{return Err(Error::Denied)}
        Ok(())
    }
    pub(in crate::owned) fn linked_peer(&self, id: &str) -> Result<String> {
        self.db.query_row("SELECT l.peer FROM personal_links l JOIN peers p ON p.id=l.peer WHERE l.id=? AND l.status='ready' AND p.revoked=0",
            [id],|r|r.get(0)).optional()?.ok_or(Error::Denied)
    }
    pub(in crate::owned) fn end_link(&self, id: &str, confirmed: bool) -> Result<()> {
        if self.db.execute(
            "UPDATE personal_links SET
          status=CASE WHEN ?1 OR route IS NULL THEN 'revoked' ELSE 'revoking' END,
          secret=CASE WHEN ?1 OR route IS NULL THEN NULL ELSE secret END
          WHERE id=?2 AND status!='revoked'",
            params![confirmed, id],
        )? != 1
        {
            return Err(Error::Missing);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use orange_network::protocol::{Binding, new_id};
    #[test]
    fn direct_pair_requires_two_specific_private_addresses() {
        use super::super::super::network_wire::DirectPair;
        let approve = |caller: &str, node: &str| {
            DirectPair {
                caller: caller.parse().unwrap(),
                node: node.parse().unwrap(),
            }
            .valid()
        };
        assert!(approve("127.0.0.1", "127.0.0.1"));
        assert!(approve("192.168.3.9", "10.1.2.3"));
        for ip in [
            "127.0.0.1",
            "192.168.3.9",
            "10.0.0.255",
            "169.254.2.3",
            "0.0.0.0",
            "203.0.113.9",
        ] {
            assert!(!approve("192.168.3.9", ip));
            assert!(!approve(ip, "192.168.3.9"));
        }
    }
    #[test]
    fn dial_attempts_survive_restart_and_cannot_restore_withdrawn_access() -> Result<()> {
        let (dir, store, request) = super::super::tests::fixture();
        let peer = request.question.peer;
        let key = || SecretKey::generate().public().to_string();
        let id = new_id();
        let device = store.device.clone();
        let reg = Registration {
            device: device.clone(),
            peer: peer.clone(),
            caller: key(),
            request_id: id.clone(),
        };
        let row = store.request_link(&peer, reg.clone(), 1200)?;
        assert!(!store.begin_dial(&id, 1200)?);
        let route = Route {
            direct: None,
            adaptive: None,
            coordinator: key(),
            relay: "http://127.0.0.1:32123/".into(),
            binding: Binding {
                id: new_id(),
                caller: reg.caller.clone(),
                node: row.node,
                epoch: 1,
            },
        };
        store.allow_link(
            Approval {
                registration: reg,
                route,
            },
            1201,
        )?;
        store.acknowledge_link(&id, 1202)?;
        let mut at = 1203;
        for n in 1..=8 {
            assert!(store.begin_dial(&id, at)?);
            let rows = store.redials()?;
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0]["attempts"], n);
            if n == 8 {
                assert!(rows[0]["retry_unix"].is_null());
            } else {
                let due = rows[0]["retry_unix"].as_i64().expect("delay");
                assert!(due - at >= 1 << n && (due - at) < (1 << n) + (1 << (n - 1)));
                assert!(!store.begin_dial(&id, due - 1)?);
                at = due;
            }
        }
        drop(store);
        let store = Store::open(&dir.path().join("node.sqlite"), device)?;
        assert!(!store.begin_dial(&id, at + 10_000)?);
        assert!(store.restart_dial(&new_id(), at).is_err());
        store.restart_dial(&id, at)?;
        assert!(store.begin_dial(&id, at)?);
        store.dial_succeeded(&id)?;
        assert!(store.redials()?.is_empty());
        assert!(store.begin_dial(&id, at)?);
        store.end_link(&id, false)?;
        // Withdrawal takes priority even if reconnect was delayed.
        assert!(store.begin_dial(&id, at)?);
        store.dial_succeeded(&id)?;
        assert_eq!(store.redials()?.len(), 1);
        assert!(store.linked_peer(&id).is_err());
        store.end_link(&id, true)?;
        assert!(store.redials()?.is_empty());
        assert!(store.restart_dial(&id, at).is_err());
        assert!(!store.begin_dial(&id, at + 100_000)?);
        Ok(())
    }
    #[test]
    fn pending_remote_revocation_denies_old_key_but_allows_a_new_local_approval() {
        let (_dir, store, request) = super::super::tests::fixture();
        let peer = request.question.peer;
        let key = || SecretKey::generate().public().to_string();
        let fresh = || Registration {
            device: store.device.clone(),
            peer: peer.clone(),
            caller: key(),
            request_id: new_id(),
        };
        let activate = |reg: Registration| {
            let row = store
                .request_link(&peer, reg.clone(), 1200)
                .expect("fresh request");
            assert!(store.linked_peer(&reg.request_id).is_err());
            let route = Route {
                direct: None,
                adaptive: None,
                coordinator: key(),
                relay: "http://127.0.0.1:32123/".into(),
                binding: Binding {
                    id: new_id(),
                    caller: reg.caller.clone(),
                    node: row.node,
                    epoch: 1,
                },
            };
            store
                .allow_link(
                    Approval {
                        registration: reg.clone(),
                        route,
                    },
                    1201,
                )
                .expect("owner approval");
            store
                .acknowledge_link(&reg.request_id, 1202)
                .expect("coordinator");
            assert_eq!(store.linked_peer(&reg.request_id).expect("live"), peer);
        };
        let a = fresh();
        activate(a.clone());
        assert!(store.request_link(&peer, fresh(), 1203).is_err());
        store.end_link(&a.request_id, false).expect("offline block");
        assert!(store.linked_peer(&a.request_id).is_err());
        assert!(store.acknowledge_link(&a.request_id, 1204).is_err());
        assert!(
            store
                .request_link(
                    &peer,
                    Registration {
                        request_id: new_id(),
                        ..a.clone()
                    },
                    1204
                )
                .is_err()
        );
        let b = fresh();
        activate(b.clone());
        assert_eq!(store.links(1205).expect("both tracked").len(), 2);
        store
            .end_link(&a.request_id, true)
            .expect("late old receipt");
        assert!(store.link_key(&a.request_id).is_err());
        assert_eq!(
            store
                .linked_peer(&b.request_id)
                .expect("fresh binding survives"),
            peer
        );
    }
}
