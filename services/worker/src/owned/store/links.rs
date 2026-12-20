//! Access to an owned endpoint never authorizes a new network path by itself.
//! Keep identities local. Recovered rows restore connectivity, never a job.
use super::super::network_wire::{Approval, Enrollment, Registration, Route};
use super::*;
use orange_network::SecretKey;

pub(super) fn open(db: &Connection) -> Result<()> {
    db.execute_batch("CREATE TABLE IF NOT EXISTS personal_links(
        id TEXT PRIMARY KEY,peer TEXT NOT NULL REFERENCES peers(id),caller TEXT NOT NULL,
        node TEXT UNIQUE NOT NULL,expires INTEGER NOT NULL,secret BLOB,
        status TEXT NOT NULL CHECK(status IN('pending','approved','ready','revoking','revoked')),
        route TEXT, binding TEXT UNIQUE,
        CHECK((status='revoked' AND secret IS NULL) OR (status<>'revoked' AND length(secret)=32))
    );
    CREATE UNIQUE INDEX IF NOT EXISTS one_personal_link_per_peer ON personal_links(peer) WHERE status!='revoked';")?;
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
            AND (SELECT count(*) FROM personal_links WHERE status!='revoked')<8",
            params![
                r.request_id,
                peer,
                r.caller,
                node,
                at + 300,
                key.to_bytes().as_slice(),
                peer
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
