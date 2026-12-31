mod links;
mod schedule;
mod workspace;
use super::{Error, Result, wire::*};
use rusqlite::{Connection, OptionalExtension, params};
pub(super) use schedule::Dispatch;
use std::path::Path;
pub(super) use workspace::Work;

pub(super) struct Store {
    db: Connection,
    pub device: String,
    pub model: super::PersonalModel,
    plan_nine: bool,
}
impl Store {
    #[cfg(test)]
    pub fn open(path: &Path, device: String) -> Result<Self> {
        Self::open_for(path, device, super::PersonalModel::Half)
    }
    pub fn open_for(path: &Path, device: String, model: super::PersonalModel) -> Result<Self> {
        let db = Connection::open_with_flags(
            path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE | rusqlite::OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA secure_delete=ON; PRAGMA synchronous=FULL;
          CREATE TABLE IF NOT EXISTS node(device TEXT PRIMARY KEY);
          CREATE TABLE IF NOT EXISTS operator_state(singleton INTEGER PRIMARY KEY CHECK(singleton=1),paused INTEGER NOT NULL CHECK(paused IN(0,1)));
          INSERT OR IGNORE INTO operator_state VALUES(1,0);
          CREATE TABLE IF NOT EXISTS offers(hash TEXT PRIMARY KEY, expires INTEGER NOT NULL);
          CREATE TABLE IF NOT EXISTS peers(id TEXT PRIMARY KEY, verifier TEXT NOT NULL UNIQUE, revoked INTEGER NOT NULL DEFAULT 0);
          CREATE TABLE IF NOT EXISTS tasks(
            id TEXT PRIMARY KEY,peer TEXT NOT NULL,approval TEXT NOT NULL,state TEXT NOT NULL,
            answer TEXT, expires INTEGER NOT NULL,
            CHECK((state='completed')=(answer IS NOT NULL)));
          CREATE INDEX IF NOT EXISTS task_peer ON tasks(peer);
          CREATE UNIQUE INDEX IF NOT EXISTS exclusive_text_slot ON tasks((1)) WHERE state IN ('waiting_gpu','running','cancelling');")?;
        if !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('tasks') WHERE name='failure_code')",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            db.execute("ALTER TABLE tasks ADD COLUMN failure_code TEXT", [])?;
        }
        if !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('tasks') WHERE name='partial')",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            db.execute("ALTER TABLE tasks ADD COLUMN partial TEXT", [])?;
        }
        // A device identity never changes models. Persist both together before
        // recovering any task or invalidating offers. Old stores were 0.5B.
        let bind = db.unchecked_transaction()?;
        bind.execute_batch("CREATE TABLE IF NOT EXISTS model_binding(singleton INTEGER PRIMARY KEY CHECK(singleton=1), sha TEXT NOT NULL);")?;
        let fresh = bind.execute(
            "INSERT INTO node SELECT ? WHERE NOT EXISTS(SELECT 1 FROM node)",
            [&device],
        )? == 1;
        bind.execute(
            "INSERT OR IGNORE INTO model_binding VALUES(1,?)",
            [if fresh { model.digest() } else { MODEL }],
        )?;
        let matches: bool=bind.query_row("SELECT EXISTS(SELECT 1 FROM node,model_binding WHERE device=?1 AND singleton=1 AND sha=?2)",
            params![device,model.digest()], |r|r.get(0))?;
        if !matches {
            return Err(Error::Config);
        }
        bind.commit()?;
        // A lost process is not an execution permit. Never restore text to a dispatch queue.
        db.execute(
            "UPDATE tasks SET state='unknown' WHERE state IN ('running','cancelling')",
            [],
        )?;
        // The prompt exists only in the waiting process. A durable start
        // transition precedes the broker grant, so a waiter cannot have run.
        db.execute(
            "UPDATE tasks SET state='cancelled' WHERE state='waiting_gpu'",
            [],
        )?;
        schedule::open(&db)?;
        links::open(&db)?;
        workspace::open(&db)?;
        db.execute("DELETE FROM offers", [])?;
        Ok(Self {
            db,
            device,
            model,
            plan_nine: false,
        })
    }
    pub fn paused(&self) -> Result<bool> {
        Ok(self.db.query_row(
            "SELECT paused FROM operator_state WHERE singleton=1",
            [],
            |r| r.get(0),
        )?)
    }
    pub fn pause(&self, value: bool) -> Result<()> {
        let tx = self.db.unchecked_transaction()?;
        tx.execute(
            "UPDATE operator_state SET paused=? WHERE singleton=1",
            [value],
        )?;
        if value {
            tx.execute(
                "UPDATE tasks SET state='cancelled' WHERE state='waiting_gpu'",
                [],
            )?;
        }
        tx.commit()?;
        Ok(())
    }
    pub fn peers(&self) -> Result<Vec<String>> {
        let mut stmt = self
            .db
            .prepare("SELECT id FROM peers WHERE revoked=0 ORDER BY rowid")?;
        Ok(stmt
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    }
    pub fn sweep(&self, at: i64) -> Result<bool> {
        self.expire_runs(at)?;
        self.sweep_workspaces(at)?;
        self.db.execute(
            "UPDATE tasks SET answer=NULL,partial=NULL,state='expired' WHERE (state='completed' OR partial IS NOT NULL) AND expires<=?",
            [at],
        )?;
        self.db
            .execute("DELETE FROM offers WHERE expires<=?", [at])?;
        Ok(self
            .db
            .query_row("SELECT EXISTS(SELECT 1 FROM offers)", [], |r| r.get(0))?)
    }
    pub fn offer(&self, hash: &str, expires: i64) -> Result<()> {
        self.db.execute("DELETE FROM offers", [])?;
        self.db
            .execute("INSERT INTO offers VALUES(?,?)", params![hash, expires])?;
        Ok(())
    }
    pub fn pair(&mut self, req: Pair, at: i64) -> Result<Device> {
        if req.model_sha256 != self.model.digest()
            || req.device != self.device
            || !uuid4(&req.peer)
            || !hex64(&req.verifier)
            || !hex64(&req.code)
        {
            return Err(Error::Denied);
        }
        let tx = self.db.transaction()?;
        if tx.execute(
            "DELETE FROM offers WHERE hash=? AND expires>?",
            params![digest(&req.code), at],
        )? != 1
        {
            return Err(Error::Denied);
        }
        if tx.execute(
            "INSERT OR IGNORE INTO peers(id,verifier) VALUES(?,?)",
            params![req.peer, req.verifier],
        )? != 1
        {
            return Err(Error::Conflict);
        }
        tx.commit()?;
        Ok(self.info(&req.peer))
    }
    pub fn info(&self, peer: &str) -> Device {
        Device {
            device: self.device.clone(),
            protocol: PROTOCOL.into(),
            peer: peer.into(),
            model_sha256: self.model.digest().into(),
            context: 4096,
            backend: "cpu-llama.cpp".into(),
        }
    }
    pub fn authenticate(&self, key: &str) -> Result<String> {
        if !hex64(key) {
            return Err(Error::Denied);
        }
        self.db
            .query_row(
                "SELECT id FROM peers WHERE verifier=? AND revoked=0",
                [digest(key)],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(Error::Denied)
    }
    pub fn revoke(&mut self, peer: &str) -> Result<()> {
        let tx = self.db.transaction()?;
        if tx.execute(
            "UPDATE peers SET revoked=1 WHERE id=? AND revoked=0",
            [peer],
        )? != 1
        {
            return Err(Error::Denied);
        }
        links::revoke_peer(&tx, peer)?;
        tx.execute("UPDATE scheduled_runs SET state='deleted',plan=NULL,answer=NULL,lease=NULL WHERE peer=?", [peer])?;
        tx.execute("UPDATE workspaces SET state='deleted',manifest=NULL,output=NULL,sha=NULL,lease=NULL WHERE peer=?", [peer])?;
        tx.execute("UPDATE tasks SET answer=NULL,partial=NULL,state=CASE WHEN state IN ('running','cancelling') THEN 'cancelling' ELSE 'deleted' END WHERE peer=?",[peer])?;
        tx.commit()?;
        Ok(())
    }
    pub fn read(&self, peer: &str, id: &str, at: i64) -> Result<Receipt> {
        self.db.execute("UPDATE tasks SET answer=NULL,partial=NULL,state='expired' WHERE id=? AND peer=? AND expires<=? AND (state='completed' OR partial IS NOT NULL)",params![id,peer,at])?;
        let (approval,state,result,expires,partial):(String,String,Option<String>,i64,Option<String>)=self.db.query_row(
            "SELECT approval,state,answer,expires,CASE WHEN state='failed' AND failure_code='output_limit' THEN partial END FROM tasks WHERE id=? AND peer=? AND EXISTS(SELECT 1 FROM peers WHERE id=? AND revoked=0)",
            params![id,peer,peer],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).optional()?.ok_or(Error::Missing)?;
        let phase = match state.as_str() {
            "waiting_gpu" => Phase::WaitingGpu,
            "running" => Phase::Running,
            "cancelling" => Phase::Cancelling,
            "completed" => Phase::Completed,
            "cancelled" => Phase::Cancelled,
            "unknown" => Phase::Unknown,
            "expired" => Phase::Expired,
            "deleted" => Phase::Deleted,
            "failed" => Phase::Failed,
            _ => return Err(Error::Config),
        };
        Ok(Receipt {
            device: self.device.clone(),
            id: id.into(),
            peer: peer.into(),
            approval,
            phase,
            result,
            partial,
            expires,
        })
    }
    pub fn scheduled_due(&self, at: i64) -> Result<bool> {
        Ok(self.front(at)?.is_some())
    }
    #[cfg(test)]
    pub fn admit_pool(
        &self,
        peer: &str,
        req: &super::pool_wire::Dispatch,
        at: i64,
    ) -> Result<(Receipt, bool)> {
        self.admit_pool_for(peer, req, at, self.model)
    }
    pub fn admit_pool_for(
        &self,
        peer: &str,
        req: &super::pool_wire::Dispatch,
        at: i64,
        profile: super::PersonalModel,
    ) -> Result<(Receipt, bool)> {
        if !req.valid() || req.question.peer != peer || req.question.device != self.device {
            return Err(Error::Denied);
        }
        self.start(peer, &req.question, &req.approval, at, profile, false)
    }
    #[cfg(test)]
    pub fn admit(&self, peer: &str, req: &Submission, at: i64) -> Result<(Receipt, bool)> {
        self.admit_profile(peer, req, at, self.model, false)
    }
    pub(super) fn admit_profile(
        &self,
        peer: &str,
        req: &Submission,
        at: i64,
        profile: super::PersonalModel,
        waiting: bool,
    ) -> Result<(Receipt, bool)> {
        let q = &req.question;
        if !q.valid_submission()
            || q.peer != peer
            || q.device != self.device
            || req.approval != q.approval()
        {
            return Err(Error::Denied);
        }
        self.start(peer, q, &req.approval, at, profile, waiting)
    }
    fn start(
        &self,
        peer: &str,
        q: &Question,
        approval: &str,
        at: i64,
        profile: super::PersonalModel,
        waiting: bool,
    ) -> Result<(Receipt, bool)> {
        if q.model_sha256 != profile.digest() || waiting && q.backend != "nvidia-llama.cpp" {
            return Err(Error::Denied);
        }
        match self.read(peer, &q.id, at) {
            Ok(old) if old.approval == approval => return Ok((old, false)),
            Ok(_) => return Err(Error::Conflict),
            Err(Error::Missing) => (),
            Err(e) => return Err(e),
        }
        if self.paused()? {
            return Err(Error::Busy);
        }
        if q.expires <= at || q.expires > at + TTL {
            return Err(Error::Denied);
        }
        if self.db.execute(
            "INSERT OR IGNORE INTO tasks(id,peer,approval,state,expires)
        SELECT ?1,?2,?3,?5,?4 WHERE EXISTS(SELECT 1 FROM peers WHERE id=?2 AND revoked=0)",
            params![
                q.id,
                peer,
                approval,
                at + 86400,
                if waiting { "waiting_gpu" } else { "running" }
            ],
        )? != 1
        {
            return Err(Error::Busy);
        }
        Ok((self.read(peer, &q.id, at)?, true))
    }
    pub(super) fn claim_waiter(&self, q: &Question, link: Option<&str>, at: i64) -> Result<bool> {
        if at >= q.expires
            || q.expires > at + TTL
            || q.device != self.device
            || !q.valid_submission()
        {
            return Ok(false);
        }
        Ok(self.db.execute(
            "UPDATE tasks SET state='running'
            WHERE id=?1 AND peer=?2 AND approval=?3 AND state='waiting_gpu' AND expires>?4
            AND EXISTS(SELECT 1 FROM peers WHERE id=?2 AND revoked=0)
            AND EXISTS(SELECT 1 FROM operator_state WHERE singleton=1 AND paused=0)
            AND (?5 IS NULL OR EXISTS(SELECT 1 FROM personal_links
                WHERE id=?5 AND peer=?2 AND status='ready'))",
            params![q.id, q.peer, q.approval(), at, link],
        )? == 1)
    }

    pub(super) fn drop_waiter(&self, id: &str, expired: bool) -> Result<()> {
        self.db.execute(
            "UPDATE tasks SET state=? WHERE id=? AND state='waiting_gpu'",
            params![if expired { "expired" } else { "cancelled" }, id],
        )?;
        Ok(())
    }

    pub fn cancel(&self, peer: &str, id: &str, at: i64) -> Result<Receipt> {
        self.read(peer, id, at)?;
        self.db.execute(
            "UPDATE tasks SET state=CASE WHEN state='waiting_gpu' THEN 'cancelled' ELSE 'cancelling' END WHERE id=? AND peer=? AND state IN ('waiting_gpu','running')",
            params![id, peer],
        )?;
        self.read(peer, id, at)
    }
    pub fn forget(&self, peer: &str, id: &str, at: i64) -> Result<Receipt> {
        if matches!(
            self.read(peer, id, at)?.phase,
            Phase::WaitingGpu | Phase::Running | Phase::Cancelling
        ) {
            return Err(Error::Busy);
        }
        self.db.execute(
            "UPDATE tasks SET state='deleted',answer=NULL,partial=NULL,failure_code=NULL WHERE id=? AND peer=?",
            params![id, peer],
        )?;
        self.read(peer, id, at)
    }
    pub(super) fn failure_reason(&self, peer: &str, id: &str) -> Result<Option<super::Fault>> {
        use super::Fault;
        let code:Option<String>=self.db.query_row("SELECT failure_code FROM tasks WHERE id=? AND peer=? AND state='failed' AND EXISTS(SELECT 1 FROM peers WHERE id=? AND revoked=0)",params![id,peer,peer],|r|r.get(0))?;
        Ok([
            Fault::OutputLimit,
            Fault::Incomplete,
            Fault::Timeout,
            Fault::Startup,
            Fault::Invalid,
            Fault::Backend,
        ]
        .into_iter()
        .find(|f| Some(f.code()) == code.as_deref()))
    }
    #[cfg(test)]
    pub fn finish(&self, id: &str, answer: Option<&str>, released: bool, at: i64) -> Result<()> {
        self.finish_detail(id, answer, released, at, None)
    }
    pub(super) fn finish_detail(
        &self,
        id: &str,
        answer: Option<&str>,
        released: bool,
        at: i64,
        fault: Option<super::Fault>,
    ) -> Result<()> {
        let (answer, partial) = match (answer, fault) {
            (Some(value), Some(super::Fault::OutputLimit))
                if !value.trim().is_empty() && !value.contains('\0') && value.len() <= 32768 =>
            {
                (None, Some(value))
            }
            (Some(_), Some(_)) => return Err(Error::Conflict),
            _ => (answer, None),
        };
        if self.db.execute(
            "UPDATE tasks SET
        state=CASE WHEN NOT ?1 THEN 'unknown' WHEN state='cancelling' THEN 'cancelled'
        WHEN expires<=?2 THEN 'expired' WHEN ?3 IS NULL THEN 'failed' ELSE 'completed' END,
        failure_code=CASE WHEN ?1 AND state='running' AND expires>?2 AND ?3 IS NULL THEN ?5 ELSE NULL END,
        partial=CASE WHEN ?1 AND state='running' AND expires>?2 THEN ?6 ELSE NULL END,
        answer=CASE WHEN ?1 AND state='running' AND expires>?2 THEN ?3 ELSE NULL END
        WHERE id=?4 AND state IN ('running','cancelling')",
            params![released,at,answer,id,fault.map(super::Fault::code),partial],
        )? != 1
        {
            return Err(Error::Conflict);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    #[test]
    fn wrong_model_is_denied_even_with_matching_question_or_ticket_digest() {
        use crate::owned::pool_wire::{Dispatch, Ticket};
        let (_tmp, s, mut req) = fixture();
        let q = &mut req.question;
        let prior = q.approval();
        q.model_sha256 = QWEN3_14B.into();
        assert!(!q.valid());
        q.backend = "nvidia-llama.cpp".into();
        assert!(q.valid());
        assert_ne!(prior, q.approval());
        req.approval = q.approval();
        let ticket = Ticket {
            nonce: Uuid::new_v4().to_string(),
            expires: q.expires,
        };
        let mut dispatch = Dispatch {
            approval: Dispatch::proof(&ticket, q),
            question: q.clone(),
            ticket,
        };
        assert!(dispatch.valid());
        assert!(s.admit_pool(&q.peer, &dispatch, 1200).is_err());
        dispatch.question.model_sha256 = QWEN35_9B.into();
        assert!(!dispatch.valid());
        assert!(s.admit(&req.question.peer, &req, 1200).is_err());
        assert!(s.read(&req.question.peer, &req.question.id, 1200).is_err());
    }
    pub(super) fn fixture() -> (tempfile::TempDir, Store, Submission) {
        let tmp = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("real temporary root"),
        )
        .expect("test dir");
        let db = tmp.path().join("node.sqlite");
        std::fs::File::create(&db).expect("database");
        let mut store = Store::open(&db, digest("node")).expect("open");
        let peer = Uuid::new_v4().to_string();
        let key = digest("client");
        let code = digest("one-time");
        store.offer(&digest(&code), 1234).expect("offer");
        store
            .pair(
                Pair {
                    device: store.device.clone(),
                    code,
                    model_sha256: MODEL.into(),
                    peer: peer.clone(),
                    verifier: digest(&key),
                },
                1200,
            )
            .expect("pair");
        assert_eq!(store.authenticate(&key).expect("auth"), peer);
        let q = Question {
            id: Uuid::new_v4().to_string(),
            peer,
            device: store.device.clone(),
            purpose: PURPOSE.into(),
            backend: cpu_backend(),
            model_sha256: MODEL.into(),
            text: "private test text".into(),
            max_tokens: 200,
            expires: 1300,
        };
        (
            tmp,
            store,
            Submission {
                approval: q.approval(),
                question: q,
            },
        )
    }

    #[test]
    fn interactive_partial_is_not_a_result_and_expires_with_its_grant() {
        use super::super::Fault;
        for action in ["forget", "revoke", "expire", "cancel", "quarantine"] {
            let (_tmp, mut s, mut req) = fixture();
            req.question.max_tokens = 2048;
            assert!(!req.question.valid_submission());
            req.question.purpose = INTERACTIVE.into();
            assert!(req.question.valid_submission() && !req.question.valid());
            req.approval = req.question.approval();
            let q = &req.question;
            let (receipt, new) = s.admit(&q.peer, &req, 1200).unwrap();
            assert!(new);
            if action == "cancel" {
                s.cancel(&q.peer, &q.id, 1201).unwrap();
            }
            s.finish_detail(
                &q.id,
                Some("half"),
                action != "quarantine",
                1202,
                Some(Fault::OutputLimit),
            )
            .unwrap();
            let got = s.read(&q.peer, &q.id, 1203).unwrap();
            assert!(got.result.is_none());
            if matches!(action, "cancel" | "quarantine") {
                assert!(got.partial.is_none());
                continue;
            }
            assert_eq!(got.phase, Phase::Failed);
            assert_eq!(got.partial.as_deref(), Some("half"));
            assert!(!s.admit(&q.peer, &req, 1204).unwrap().1);
            match action {
                "revoke" => s.revoke(&q.peer).unwrap(),
                "expire" => {
                    s.sweep(receipt.expires).unwrap();
                }
                _ => {
                    s.forget(&q.peer, &q.id, 1205).unwrap();
                }
            }
            assert_eq!(
                s.db.query_row(
                    "SELECT count(*) FROM tasks WHERE partial IS NOT NULL",
                    [],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
                0
            );
        }
    }
    #[test]
    fn owner_waiter_is_one_use_and_bound_to_live_authority() {
        use super::super::PersonalModel;
        for action in [
            "cancel", "expire", "pause", "revoke", "replace", "withdraw", "restart", "claim",
        ] {
            let (tmp, mut store, mut req) = fixture();
            req.question.backend = "nvidia-llama.cpp".into();
            req.approval = req.question.approval();
            let q = &req.question;
            let (receipt, new) = store
                .admit_profile(&q.peer, &req, 1200, PersonalModel::Half, true)
                .unwrap();
            assert!(new && receipt.phase == Phase::WaitingGpu);
            assert!(!store.admit(&q.peer, &req, 1201).unwrap().1);
            assert!(store.forget(&q.peer, &q.id, 1201).is_err());
            let mut second = q.clone();
            second.id = Uuid::new_v4().to_string();
            assert!(matches!(
                store.admit(
                    &q.peer,
                    &Submission {
                        approval: second.approval(),
                        question: second
                    },
                    1202
                ),
                Err(Error::Busy)
            ));
            match action {
                "cancel" => assert_eq!(
                    store.cancel(&q.peer, &q.id, 1203).unwrap().phase,
                    Phase::Cancelled
                ),
                "expire" => assert!(!store.claim_waiter(q, None, q.expires).unwrap()),
                "pause" => {
                    store.pause(true).unwrap();
                    store.pause(false).unwrap();
                }
                "revoke" => store.revoke(&q.peer).unwrap(),
                "replace" => {
                    let mut other = q.clone();
                    other.text.push('!');
                    assert!(!store.claim_waiter(&other, None, 1203).unwrap());
                }
                "withdraw" => assert!(!store.claim_waiter(q, Some("absent-link"), 1203).unwrap()),
                "restart" => {
                    drop(store);
                    store = Store::open(&tmp.path().join("node.sqlite"), digest("node")).unwrap();
                }
                "claim" => assert!(store.claim_waiter(q, None, 1203).unwrap()),
                _ => unreachable!(),
            }
            store.drop_waiter(&q.id, action == "expire").unwrap();
            assert!(!store.claim_waiter(q, None, 1204).unwrap());
            if action == "revoke" {
                assert!(store.read(&q.peer, &q.id, 1204).is_err());
            } else {
                let expected = match action {
                    "claim" => Phase::Running,
                    "expire" => Phase::Expired,
                    _ => Phase::Cancelled,
                };
                assert_eq!(store.read(&q.peer, &q.id, 1204).unwrap().phase, expected);
            }
        }
    }

    #[test]
    fn failure_reason_is_bound_to_peer_and_terminal_receipt() {
        use crate::owned::Fault;
        let (_tmp, s, req) = fixture();
        let q = &req.question;
        assert!(s.admit(&q.peer, &req, 1200).expect("admit").1);
        assert!(
            s.finish_detail(&q.id, Some("partial"), true, 1201, Some(Fault::OutputLimit))
                .is_err()
        );
        s.finish_detail(&q.id, None, true, 1201, Some(Fault::OutputLimit))
            .expect("failed");
        let receipt = s.read(&q.peer, &q.id, 1201).expect("receipt");
        assert_eq!(receipt.phase, Phase::Failed);
        assert!(receipt.result.is_none());
        assert_eq!(
            s.failure_reason(&q.peer, &q.id).unwrap(),
            Some(Fault::OutputLimit)
        );
        assert!(s.failure_reason("other", &q.id).is_err());
        s.forget(&q.peer, &q.id, 1202).unwrap();
        assert!(s.failure_reason(&q.peer, &q.id).is_err());
    }

    #[test]
    fn one_inflight_and_crashed_intent_cannot_redispatch() {
        let (tmp, s, req) = fixture();
        let q = &req.question;
        assert!(s.admit(&q.peer, &req, 1200).expect("first").1);
        assert!(!s.admit(&q.peer, &req, 1200).expect("duplicate").1);
        let mut changed = q.clone();
        changed.text.push('!');
        assert!(matches!(
            s.admit(
                &q.peer,
                &Submission {
                    approval: changed.approval(),
                    question: changed.clone()
                },
                1200
            ),
            Err(Error::Conflict)
        ));
        changed.id = Uuid::new_v4().to_string();
        assert!(matches!(
            s.admit(
                &q.peer,
                &Submission {
                    approval: changed.approval(),
                    question: changed
                },
                1200
            ),
            Err(Error::Busy)
        ));
        drop(s);
        let s = Store::open(&tmp.path().join("node.sqlite"), q.device.clone()).expect("reopen");
        let (old, dispatch) = s.admit(&q.peer, &req, 1201).expect("recover");
        assert_eq!(old.phase, Phase::Unknown);
        assert!(!dispatch);
        assert!(s.finish(&q.id, Some("late"), true, 1202).is_err());
        assert!(s.read(&q.peer, &q.id, 1203).expect("read").result.is_none());
    }
    #[test]
    fn expiry_and_bad_scope_never_disclose_data() {
        let (_tmp, s, req) = fixture();
        let q = &req.question;
        assert!(s.admit(&q.peer, &req, 1300).is_err());
        assert!(s.admit(&q.peer, &req, 1179).is_err());
        assert!(s.admit(&Uuid::new_v4().to_string(), &req, 1200).is_err());
        assert!(s.read(&q.peer, &q.id, 1200).is_err());
        let (first, _) = s.admit(&q.peer, &req, 1200).expect("dispatch");
        s.finish(&q.id, Some("answer"), true, 1203).expect("commit");
        let expired = s.read(&q.peer, &q.id, first.expires).expect("expired");
        assert_eq!(expired.phase, Phase::Expired);
        assert!(expired.result.is_none());
        assert!(
            s.read(&q.peer, &q.id, 1204)
                .expect("clock rollback")
                .result
                .is_none()
        );
    }
    #[test]
    fn revocation_and_unconfirmed_cleanup_never_commit_answers() {
        for revoke in [false, true] {
            let (_tmp, mut s, req) = fixture();
            let q = &req.question;
            s.admit(&q.peer, &req, 1200).expect("start");
            if revoke {
                s.revoke(&q.peer).expect("revoke");
            }
            s.finish(&q.id, Some("late"), revoke, 1201).expect("end");
            let count: i64 =
                s.db.query_row("SELECT count(answer) FROM tasks", [], |r| r.get(0))
                    .expect("answers");
            assert_eq!(count, 0);
            if revoke {
                assert!(s.authenticate(&digest("client")).is_err());
                assert!(s.read(&q.peer, &q.id, 1202).is_err());
            } else {
                assert_eq!(
                    s.read(&q.peer, &q.id, 1202).expect("unknown").phase,
                    Phase::Unknown
                );
            }
        }
    }
}
