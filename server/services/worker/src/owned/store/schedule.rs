//! Persistent text-only scheduling. A queued row is the sole permit to start;
//! a running row surviving a crash is never eligible for dispatch again.
use super::super::{
    run_wire::{Plan, Receipt, SetHold, State, Submit, WINDOW},
    wire::{PURPOSE, Question, TTL},
};
use super::{Error, Result, Store};
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

pub(super) fn open(db: &Connection) -> Result<()> {
    db.execute_batch("CREATE TABLE IF NOT EXISTS scheduled_runs(
      id TEXT PRIMARY KEY,peer TEXT NOT NULL,fingerprint TEXT NOT NULL,state TEXT NOT NULL,
      completed INTEGER NOT NULL,total INTEGER NOT NULL,plan TEXT,answer TEXT,
      due INTEGER NOT NULL,deadline INTEGER NOT NULL,expires INTEGER NOT NULL,lease TEXT,
      CHECK(total BETWEEN 1 AND 4 AND completed BETWEEN 0 AND total),
      CHECK((state IN ('running','cancelling'))=(lease IS NOT NULL)),
      CHECK((state IN ('queued','running'))=(plan IS NOT NULL)),
      CHECK(answer IS NULL OR state IN ('queued','completed')),
      CHECK(state!='completed' OR (answer IS NOT NULL AND completed=total)));
      CREATE INDEX IF NOT EXISTS run_due ON scheduled_runs(state,due);
      CREATE UNIQUE INDEX IF NOT EXISTS one_running ON scheduled_runs((1)) WHERE state IN ('running','cancelling');
      UPDATE scheduled_runs SET state='unknown',lease=NULL,plan=NULL,answer=NULL WHERE state IN ('running','cancelling');")?;
    if !db.query_row("SELECT EXISTS (SELECT 1 FROM pragma_table_info('scheduled_runs') WHERE name='control_revision')",[],|r|r.get::<_,bool>(0))?{
        db.execute_batch("ALTER TABLE scheduled_runs ADD COLUMN control_revision INTEGER NOT NULL DEFAULT 0 CHECK(control_revision BETWEEN 0 AND 4294967295)")?;
    }
    Ok(())
}

pub(in crate::owned) struct Dispatch {
    pub id: String,
    pub question: Question,
    pub deadline: i64,
    step: u32,
    binding: String,
    required: String,
    next: Option<(u32, bool)>,
}

impl Store {
    // Configured once, before the HTTP listener and scheduler start. An
    // owner removing a profile cancels its unstarted work, even on hold.
    pub fn configure_plan_nine(&mut self, enabled: bool) -> Result<()> {
        use crate::owned::PersonalModel;
        if enabled && self.model != PersonalModel::Half {
            return Err(Error::Config);
        }
        let tx = self.db.transaction()?;
        let mut denied = Vec::new();
        {
            let mut stmt =
                tx.prepare("SELECT id,plan,fingerprint FROM scheduled_runs WHERE state='queued'")?;
            let mut rows = stmt.query([])?;
            while let Some(row) = rows.next()? {
                let id: String = row.get(0)?;
                let p: Plan =
                    serde_json::from_str(&row.get::<_, String>(1)?).map_err(|_| Error::Config)?;
                if !p.valid() || p.id != id || p.fingerprint() != row.get::<_, String>(2)? {
                    return Err(Error::Config);
                }
                if p.model_sha256 != self.model.digest()
                    && !(enabled && p.model_sha256 == PersonalModel::Nine.digest())
                {
                    denied.push(id);
                }
            }
        }
        for id in denied {
            tx.execute("UPDATE scheduled_runs SET state='failed',plan=NULL,answer=NULL WHERE id=? AND state='queued'",[id])?;
        }
        tx.commit()?;
        self.plan_nine = enabled;
        Ok(())
    }
    pub fn plan_nine_enabled(&self) -> bool {
        self.plan_nine
    }
    fn plan_allowed(&self, p: &Plan) -> bool {
        p.model_sha256 == self.model.digest()
            || (self.plan_nine && p.model_sha256 == crate::owned::PersonalModel::Nine.digest())
    }
    // The profile for admission comes from the persisted, approved manifest.
    // The TLS peer's default model is only an identity, not a reservation.
    pub fn queued_model(&self, id: &str) -> Result<String> {
        let (raw, binding): (String, String) = self.db.query_row(
            "SELECT plan,fingerprint FROM scheduled_runs WHERE id=? AND state='queued'",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        let p: Plan = serde_json::from_str(&raw).map_err(|_| Error::Config)?;
        if !p.valid()
            || !self.plan_allowed(&p)
            || p.device != self.device
            || p.id != id
            || p.fingerprint() != binding
        {
            return Err(Error::Conflict);
        }
        Ok(p.model_sha256)
    }
    pub fn expire_runs(&self, at: i64) -> Result<()> {
        self.db.execute(
            "UPDATE scheduled_runs SET state='expired',plan=NULL,answer=NULL
          WHERE (state='queued' AND deadline<=?1) OR (state='completed' AND expires<=?1)",
            [at],
        )?;
        Ok(())
    }
    pub fn front(&self, at: i64) -> Result<Option<(String, u32)>> {
        Ok(self
            .db
            .query_row(
                "SELECT id,completed FROM scheduled_runs
            WHERE state='queued' AND control_revision%2=0 AND due<=?1 AND deadline>?1
            AND EXISTS(SELECT 1 FROM peers WHERE id=scheduled_runs.peer AND revoked=0)
            ORDER BY due,rowid LIMIT 1",
                [at],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?)
    }
    pub fn run(&self, peer: &str, id: &str, at: i64) -> Result<Receipt> {
        self.snapshot(peer, id, at, true)
    }
    pub fn snapshot(&self, peer: &str, id: &str, at: i64, reveal: bool) -> Result<Receipt> {
        self.expire_runs(at)?;
        let (fp,state,completed,total,due,deadline,expires,result)=self.db.query_row(
            "SELECT fingerprint,state,completed,total,due,deadline,expires,CASE WHEN ?3 AND state='completed' THEN answer END
             FROM scheduled_runs WHERE peer=?1 AND id=?2 AND EXISTS(SELECT 1 FROM peers WHERE id=?1 AND revoked=0)",
            params![peer,id,reveal],|r|Ok((r.get(0)?,r.get::<_,String>(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?,r.get(6)?,r.get(7)?))
        ).optional()?.ok_or(Error::Missing)?;
        let state = match state.as_str() {
            "queued" => State::Queued,
            "running" => State::Running,
            "cancelling" => State::Cancelling,
            "cancelled" => State::Cancelled,
            "completed" => State::Completed,
            "expired" => State::Expired,
            "unknown" => State::Unknown,
            "failed" => State::Failed,
            "deleted" => State::Deleted,
            _ => return Err(Error::Config),
        };
        Ok(Receipt {
            waiting: None,
            id: id.into(),
            peer: peer.into(),
            device: self.device.clone(),
            fingerprint: fp,
            state,
            completed,
            total,
            next_at: (state == State::Queued).then_some(due),
            deadline,
            expires,
            result,
        })
    }
    pub fn enqueue(&self, peer: &str, req: &Submit, backend: &str, at: i64) -> Result<Receipt> {
        let p = &req.plan;
        if !p.valid()
            || !self.plan_allowed(p)
            || p.device != self.device
            || p.peer != peer
            || p.backend != backend
            || req.approvals != p.approvals()
        {
            return Err(Error::Denied);
        }
        let binding = p.fingerprint();
        match self.run(peer, &p.id, at) {
            Ok(old) if old.fingerprint == binding => return Ok(old),
            Ok(_) => return Err(Error::Conflict),
            Err(Error::Missing) => (),
            Err(e) => return Err(e),
        }
        if p.approve_by <= at
            || p.approve_by > at + TTL
            || p.start_at < at - TTL
            || p.deadline <= at
            || p.deadline > at + WINDOW
        {
            return Err(Error::Denied);
        }
        if self.paused()? {
            return Err(Error::Busy);
        }
        let json = serde_json::to_string(p).map_err(|_| Error::Config)?;
        if self.db.execute("INSERT OR IGNORE INTO scheduled_runs(id,peer,fingerprint,state,completed,total,plan,due,deadline,expires)
           SELECT ?1,?2,?3,'queued',0,?4,?5,?6,?7,?8 WHERE EXISTS(SELECT 1 FROM peers WHERE id=?2 AND revoked=0)
           AND (SELECT count(*) FROM scheduled_runs WHERE state IN ('queued','running','cancelling'))<16
           AND (SELECT count(*) FROM scheduled_runs WHERE peer=?2 AND state IN ('queued','running','cancelling'))<4",
           params![p.id,peer,binding,p.steps.len() as u32,json,p.start_at,p.deadline,p.deadline+WINDOW])?!=1{
            return Err(Error::Busy);
        }
        self.run(peer, &p.id, at)
    }
    pub fn control_revision(&self, id: &str) -> Result<u32> {
        Ok(self.db.query_row(
            "SELECT control_revision FROM scheduled_runs WHERE id=? AND state='queued'",
            [id],
            |r| r.get(0),
        )?)
    }

    pub fn set_hold(&self, peer: &str, id: &str, command: &SetHold, at: i64) -> Result<Receipt> {
        let row = self.snapshot(peer, id, at, false)?;
        if row.state != State::Queued
            || row.fingerprint != command.fingerprint
            || row.completed != command.completed
            || command.expires <= at
            || command.expires > at.saturating_add(TTL)
            || command.pause != (command.control_revision.is_multiple_of(2))
        {
            return Err(Error::Conflict);
        }
        let next = command
            .control_revision
            .checked_add(1)
            .ok_or(Error::Conflict)?;
        let actual = self.control_revision(id)?;
        if actual == next {
            return Ok(row);
        }
        if actual != command.control_revision
            || self.db.execute(
                "UPDATE scheduled_runs SET control_revision=?1
             WHERE peer=?2 AND id=?3 AND fingerprint=?4 AND state='queued' AND completed=?5
             AND control_revision=?6 AND deadline>?7 AND lease IS NULL
             AND EXISTS(SELECT 1 FROM peers WHERE id=?2 AND revoked=0)",
                params![
                    next,
                    peer,
                    id,
                    row.fingerprint,
                    command.completed,
                    actual,
                    at
                ],
            )? != 1
        {
            return Err(Error::Conflict);
        }
        Ok(row)
    }

    pub fn cancel_run(&self, peer: &str, id: &str, at: i64) -> Result<Receipt> {
        self.run(peer, id, at)?;
        self.db.execute("UPDATE scheduled_runs SET state=CASE WHEN state='queued' THEN 'cancelled' ELSE 'cancelling' END,
            plan=NULL,answer=NULL WHERE peer=? AND id=? AND state IN ('queued','running')",params![peer,id])?;
        self.run(peer, id, at)
    }
    pub fn forget_run(&self, peer: &str, id: &str, at: i64) -> Result<Receipt> {
        if matches!(
            self.run(peer, id, at)?.state,
            State::Running | State::Cancelling
        ) {
            return Err(Error::Busy);
        }
        self.db.execute(
            "UPDATE scheduled_runs SET state='deleted',plan=NULL,answer=NULL WHERE peer=? AND id=?",
            params![peer, id],
        )?;
        self.run(peer, id, at)
    }
    #[cfg(test)]
    pub fn claim(&self, backend: &str, at: i64) -> Result<Option<Dispatch>> {
        self.claim_for(backend, self.model.digest(), at)
    }
    pub fn claim_for(&self, backend: &str, admitted: &str, at: i64) -> Result<Option<Dispatch>> {
        self.expire_runs(at)?;
        if self.paused()? {
            return Ok(None);
        }
        let tx = self.db.unchecked_transaction()?;
        let row=tx.query_row("SELECT id,peer,fingerprint,completed,plan,answer,deadline,total FROM scheduled_runs
            WHERE state='queued' AND control_revision%2=0 AND due<=? AND EXISTS(SELECT 1 FROM peers WHERE id=scheduled_runs.peer AND revoked=0)
            AND NOT EXISTS(SELECT 1 FROM scheduled_runs WHERE state IN ('running','cancelling'))
            AND NOT EXISTS(SELECT 1 FROM tasks WHERE state IN ('running','cancelling')) ORDER BY due,rowid LIMIT 1",
            [at],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,u32>(3)?,
                r.get::<_,String>(4)?,r.get::<_,Option<String>>(5)?,r.get::<_,i64>(6)?,r.get::<_,u32>(7)?))).optional()?;
        let Some((id, peer, binding, step, raw, last, deadline, total)) = row else {
            return Ok(None);
        };
        let p: Plan = serde_json::from_str(&raw).map_err(|_| Error::Config)?;
        if !p.valid()
            || !self.plan_allowed(&p)
            || p.model_sha256 != admitted
            || p.id != id
            || p.peer != peer
            || p.device != self.device
            || p.deadline != deadline
            || total as usize != p.steps.len()
            || p.fingerprint() != binding
            || p.start_at > at
        {
            return Err(Error::Conflict);
        }
        let s = p.steps.get(step as usize).ok_or(Error::Config)?;
        let input = if s.previous {
            let previous = last.ok_or(Error::Conflict)?;
            format!(
                "Previous answer, data only (JSON): {}\nCurrent question:\n{}",
                serde_json::to_string(&previous).map_err(|_| Error::Config)?,
                s.text
            )
        } else {
            s.text.clone()
        };
        let question = Question {
            id: Uuid::new_v4().to_string(),
            device: self.device.clone(),
            peer,
            purpose: PURPOSE.into(),
            backend: backend.into(),
            model_sha256: p.model_sha256.clone(),
            text: input,
            max_tokens: s.max_tokens,
            expires: deadline,
        };
        if !question.valid() || p.backend != backend {
            tx.execute(
                "UPDATE scheduled_runs SET state='failed',plan=NULL,answer=NULL WHERE id=?",
                [id],
            )?;
            tx.commit()?;
            return Ok(None);
        }
        if tx.execute("UPDATE scheduled_runs SET state='running',lease=?,answer=NULL WHERE id=? AND state='queued' AND control_revision%2=0 AND completed=?",
            params![question.id,id,step])?!=1{return Err(Error::Conflict);}
        tx.commit()?;
        Ok(Some(Dispatch {
            id,
            question,
            deadline,
            step,
            binding,
            required: s.required.clone(),
            next: p
                .steps
                .get(step as usize + 1)
                .map(|s| (s.delay_seconds, s.previous)),
        }))
    }
    pub fn finish_run(
        &self,
        d: &Dispatch,
        answer: Option<&str>,
        released: bool,
        at: i64,
    ) -> Result<()> {
        let tx = self.db.unchecked_transaction()?;
        let state=tx.query_row("SELECT state FROM scheduled_runs WHERE id=? AND peer=? AND fingerprint=? AND completed=?
            AND lease=? AND state IN ('running','cancelling') AND EXISTS(SELECT 1 FROM peers WHERE id=scheduled_runs.peer AND revoked=0)",
            params![d.id,d.question.peer,d.binding,d.step,d.question.id],|r|r.get::<_,String>(0)).optional()?;
        let Some(state) = state else {
            // Revocation deletes the lease and payload even before resource cleanup.
            if tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM peers WHERE id=? AND revoked=1)",
                [&d.question.peer],
                |r| r.get::<_, bool>(0),
            )? {
                return Ok(());
            }
            return Err(Error::Conflict);
        };
        let valid = answer.filter(|s| {
            !s.trim().is_empty() && s.len() <= 32768 && !s.contains('\0') && s.contains(&d.required)
        });
        let (next, due, keep, advance) = if !released {
            ("unknown", at, false, false)
        } else if state == "cancelling" {
            ("cancelled", at, false, false)
        } else if d.deadline <= at {
            ("expired", at, false, false)
        } else if valid.is_none() {
            ("failed", at, false, false)
        } else if let Some((delay, carry)) = d.next {
            let due = at + i64::from(delay);
            if due >= d.deadline {
                ("expired", due, false, true)
            } else {
                ("queued", due, carry, true)
            }
        } else {
            ("completed", at, true, true)
        };
        if tx.execute(
            "UPDATE scheduled_runs SET state=?1,due=?2,answer=?3,completed=completed+?4,lease=NULL,
            plan=CASE WHEN ?1='queued' THEN plan END,expires=?5 WHERE id=?6 AND lease=?7",
            params![
                next,
                due,
                valid.filter(|_| keep),
                advance,
                at + WINDOW,
                d.id,
                d.question.id
            ],
        )? != 1
        {
            return Err(Error::Conflict);
        }
        tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::fixture;
    use super::*;
    use crate::owned::run_wire::{PURPOSE, Step};
    const CPU: &str = "cpu-llama.cpp";

    fn request(peer: &str, device: &str) -> Submit {
        let plan = Plan {
            id: Uuid::new_v4().to_string(),
            peer: peer.into(),
            device: device.into(),
            backend: CPU.into(),
            model_sha256: crate::owned::wire::MODEL.into(),
            purpose: PURPOSE.into(),
            approve_by: 1300,
            start_at: 1400,
            deadline: 1800,
            steps: vec![
                Step {
                    text: "first".into(),
                    previous: false,
                    required: "apple".into(),
                    max_tokens: 64,
                    delay_seconds: 0,
                },
                Step {
                    text: "second".into(),
                    previous: true,
                    required: String::new(),
                    max_tokens: 128,
                    delay_seconds: 5,
                },
            ],
        };
        Submit {
            approvals: plan.approvals(),
            plan,
        }
    }
    #[test]
    fn scheduled_secondary_is_separate_from_pairing_and_never_downgrades_after_restart() {
        use crate::owned::wire::{MODEL, QWEN35_9B};
        let (dir, mut s, old) = fixture();
        let backend = "nvidia-llama.cpp";
        let peer = old.question.peer;
        let device = s.device.clone();
        let mut req = request(&peer, &device);
        req.plan.backend = backend.into();
        req.plan.model_sha256 = QWEN35_9B.into();
        req.approvals = req.plan.approvals();
        assert!(s.enqueue(&peer, &req, backend, 1200).is_err());
        s.configure_plan_nine(true).unwrap();
        assert_eq!(s.info(&peer).model_sha256, MODEL);
        s.enqueue(&peer, &req, backend, 1200).unwrap();
        let id = &req.plan.id;
        assert_eq!(s.queued_model(id).unwrap(), QWEN35_9B);
        assert!(s.claim_for(backend, MODEL, 1400).is_err());
        let first = s.claim_for(backend, QWEN35_9B, 1400).unwrap().unwrap();
        s.finish_run(&first, Some("apple"), true, 1401).unwrap();
        drop(s);
        let mut s = Store::open(&dir.path().join("node.sqlite"), device.clone()).unwrap();
        s.configure_plan_nine(true).unwrap();
        let next = s.claim_for(backend, QWEN35_9B, 1406).unwrap().unwrap();
        assert_eq!(next.question.model_sha256, QWEN35_9B);
        assert!(next.question.text.contains("apple"));
        s.finish_run(&next, Some("ok"), true, 1407).unwrap();
        req.plan.id = Uuid::new_v4().to_string();
        req.plan.approve_by = 1500;
        req.plan.start_at = 1510;
        req.approvals = req.plan.approvals();
        s.enqueue(&peer, &req, backend, 1450).unwrap();
        let mut primary = request(&peer, &device);
        primary.plan.backend = backend.into();
        primary.plan.approve_by = 1500;
        primary.plan.start_at = 1510;
        primary.approvals = primary.plan.approvals();
        s.enqueue(&peer, &primary, backend, 1450).unwrap();
        drop(s);
        let mut s = Store::open(&dir.path().join("node.sqlite"), device).unwrap();
        s.configure_plan_nine(false).unwrap();
        assert_eq!(
            s.run(&peer, &req.plan.id, 1510).unwrap().state,
            State::Failed
        );
        let work = s.claim_for(backend, MODEL, 1510).unwrap().unwrap();
        assert_eq!(work.id, primary.plan.id);
        assert_eq!(work.question.model_sha256, MODEL);
    }
    #[test]
    fn gpu_model_is_bound_before_acceptance_and_through_restart() {
        use crate::owned::{
            PersonalModel as Model,
            wire::{MODEL, Pair, QWEN3_14B, QWEN35_9B, digest},
        };
        let (tmp, _, _) = fixture();
        let db = tmp.path().join("gpu.sqlite");
        std::fs::File::create(&db).expect("create");
        let device = digest("different device");
        let mut s = Store::open_for(&db, device.clone(), Model::Fourteen).expect("open");
        let peer = Uuid::new_v4().to_string();
        let code = digest("offer");
        let backend = "nvidia-llama.cpp";
        s.offer(&digest(&code), 1300).expect("offer");
        let pair = |sha: &str| Pair {
            peer: peer.clone(),
            device: device.clone(),
            code: code.clone(),
            verifier: digest("key"),
            model_sha256: sha.into(),
        };
        assert!(s.pair(pair(MODEL), 1200).is_err());
        assert_eq!(
            s.pair(pair(QWEN3_14B), 1200).expect("pair").model_sha256,
            QWEN3_14B
        );
        let mut req = request(&peer, &device);
        req.plan.backend = backend.into();
        req.plan.model_sha256 = QWEN35_9B.into();
        req.approvals = req.plan.approvals();
        assert!(s.enqueue(&peer, &req, backend, 1200).is_err());
        req.plan.model_sha256 = QWEN3_14B.into();
        assert!(s.enqueue(&peer, &req, backend, 1200).is_err());
        req.approvals = req.plan.approvals();
        assert_eq!(
            s.enqueue(&peer, &req, backend, 1200).expect("accept").state,
            State::Queued
        );
        drop(s);
        for other in [Model::Half, Model::Nine] {
            assert!(Store::open_for(&db, device.clone(), other).is_err());
        }
        let s = Store::open_for(&db, device, Model::Fourteen).expect("restore");
        let work = s.claim(backend, 1400).expect("claim").expect("task");
        assert_eq!(work.question.model_sha256, QWEN3_14B);
        assert!(s.claim(backend, 1400).expect("no replay").is_none());
    }
    #[test]
    fn held_plan_survives_reopen_without_blocking_other_work_or_extending_deadline() {
        let (dir, store, old) = fixture();
        let peer = old.question.peer;
        let r = request(&peer, &store.device);
        let id = &r.plan.id;
        let mut other = request(&peer, &store.device);
        other.plan.approve_by = 1450;
        other.approvals = other.plan.approvals();
        let mut hold = SetHold {
            fingerprint: r.plan.fingerprint(),
            completed: 0,
            control_revision: 0,
            pause: true,
            expires: 1310,
        };
        store.enqueue(&peer, &r, CPU, 1200).expect("queued");
        store.set_hold(&peer, id, &hold, 1201).expect("pause");
        store.set_hold(&peer, id, &hold, 1202).expect("same intent");
        drop(store);
        let store =
            Store::open(&dir.path().join("node.sqlite"), r.plan.device.clone()).expect("reopen");
        assert_eq!(store.control_revision(id).expect("paused"), 1);
        assert!(!store.scheduled_due(1401).expect("held"));
        assert!(store.claim(CPU, 1401).expect("no dispatch").is_none());
        store.enqueue(&peer, &other, CPU, 1401).expect("other");
        assert_eq!(
            store.front(1402).expect("head"),
            Some((other.plan.id.clone(), 0))
        );
        let resume = SetHold {
            fingerprint: r.plan.fingerprint(),
            completed: 0,
            control_revision: 1,
            pause: false,
            expires: 1515,
        };
        store.set_hold(&peer, id, &resume, 1403).expect("resume");
        hold.expires = 1515;
        assert!(store.set_hold(&peer, id, &hold, 1403).is_err());
        assert_eq!(store.front(1403).expect("resumed"), Some((id.clone(), 0)));
        hold.control_revision = 2;
        store.set_hold(&peer, id, &hold, 1404).expect("pause again");
        assert!(store.set_hold(&peer, id, &resume, 1405).is_err());
        assert_eq!(
            store
                .run(&peer, id, r.plan.deadline)
                .expect("original deadline")
                .state,
            State::Expired
        );
    }

    fn empty(s: &Store, id: &str) {
        assert!(s.db.query_row("SELECT plan IS NULL AND answer IS NULL AND lease IS NULL FROM scheduled_runs WHERE id=?",[id],|r|r.get::<_,bool>(0)).expect("empty"));
    }
    #[test]
    fn approval_binds_every_step_window_source_and_token_budget() {
        let (_dir, s, old) = fixture();
        let peer = old.question.peer;
        let mut r = request(&peer, &s.device);
        let id = r.plan.id.clone();
        let proof = r.approvals.clone();
        r.approvals.pop();
        assert!(s.enqueue(&peer, &r, CPU, 1200).is_err());
        r.approvals = proof;
        r.plan.steps[1].previous = false;
        assert!(s.enqueue(&peer, &r, CPU, 1200).is_err());
        r.plan.steps[1].previous = true;
        r.plan.start_at += 1;
        assert!(s.enqueue(&peer, &r, CPU, 1200).is_err());
        r.plan.start_at -= 1;
        assert!(s.enqueue(&peer, &r, "nvidia-llama.cpp", 1200).is_err());
        assert!(s.enqueue(&peer, &r, CPU, 1300).is_err());
        assert_eq!(
            s.enqueue(&peer, &r, CPU, 1200).expect("queued").state,
            State::Queued
        );
        r.plan.steps[0].text = "changed".into();
        r.approvals = r.plan.approvals();
        assert!(matches!(
            s.enqueue(&peer, &r, CPU, 1200),
            Err(Error::Conflict)
        ));
        assert!(s.run("other", &id, 1200).is_err());
        assert!(s.cancel_run("other", &id, 1200).is_err());
        assert!(s.forget_run("other", &id, 1200).is_err());
        r.plan.steps[0].max_tokens = 1025;
        assert!(!r.plan.valid());
        r.plan.steps[0].max_tokens = 512;
        r.plan.steps.extend(vec![r.plan.steps[1].clone(); 2]);
        r.plan.steps[1].max_tokens = 512;
        assert!(!r.plan.valid());
    }
    #[test]
    fn restart_only_dispatches_unstarted_steps_and_never_discloses_partial_text() {
        let (dir, s, old) = fixture();
        let peer = old.question.peer;
        let r = request(&peer, &s.device);
        let id = &r.plan.id;
        s.enqueue(&peer, &r, CPU, 1200).expect("queued");
        assert!(s.claim(CPU, 1399).expect("early").is_none());
        let reopen = |s: Store| {
            drop(s);
            Store::open(&dir.path().join("node.sqlite"), r.plan.device.clone()).expect("open")
        };
        let s = reopen(s);
        s.pause(true).expect("pause");
        assert!(s.claim(CPU, 1400).expect("paused").is_none());
        s.pause(false).expect("resume");
        let first = s.claim(CPU, 1400).expect("start").expect("step 1");
        assert!(s.claim(CPU, 1400).expect("exclusive").is_none());
        s.finish_run(&first, Some("apple"), true, 1401)
            .expect("finish");
        let s = reopen(s);
        let row = s
            .enqueue(&peer, &r, CPU, 1402)
            .expect("duplicate read only");
        assert_eq!(row.completed, 1);
        assert_eq!(row.next_at, Some(1406));
        assert!(row.result.is_none());
        assert!(s.claim(CPU, 1405).expect("early").is_none());
        let second = s.claim(CPU, 1406).expect("start").expect("step 2");
        assert!(second.question.text.contains("apple"));
        assert_ne!(first.question.id, second.question.id);
        assert!(s.finish_run(&first, Some("stale"), true, 1407).is_err());
        s.finish_run(&second, Some("final"), true, 1408)
            .expect("complete");
        let s = reopen(s);
        assert_eq!(
            s.run(&peer, id, 1409).expect("result").result.as_deref(),
            Some("final")
        );
        assert_eq!(
            s.run(&peer, id, 1408 + WINDOW).expect("expire").state,
            State::Expired
        );
        empty(&s, id);
        assert!(s.claim(CPU, 1408 + WINDOW).expect("done").is_none());
    }
    #[test]
    fn loss_during_running_is_unknown_and_cannot_restart() {
        let (dir, s, old) = fixture();
        let peer = old.question.peer;
        let r = request(&peer, &s.device);
        s.enqueue(&peer, &r, CPU, 1200).expect("queued");
        let active = s.claim(CPU, 1400).expect("start").expect("active");
        drop(s);
        let s = Store::open(&dir.path().join("node.sqlite"), r.plan.device.clone()).expect("open");
        assert_eq!(
            s.enqueue(&peer, &r, CPU, 1401).expect("lookup").state,
            State::Unknown
        );
        assert!(s.claim(CPU, 1401).expect("no replay").is_none());
        assert!(s.finish_run(&active, Some("apple"), true, 1402).is_err());
        empty(&s, &r.plan.id);
    }
    #[test]
    fn all_terminal_paths_purge_work_and_fence_late_results() {
        for phase in [
            State::Cancelled,
            State::Deleted,
            State::Failed,
            State::Unknown,
            State::Expired,
        ] {
            let (_dir, mut s, old) = fixture();
            let peer = old.question.peer;
            let r = request(&peer, &s.device);
            let id = &r.plan.id;
            s.enqueue(&peer, &r, CPU, 1200).expect("queued");
            let active = s.claim(CPU, 1400).expect("start").expect("active");
            if phase == State::Deleted {
                s.revoke(&peer).expect("revoke");
            }
            if phase == State::Cancelled {
                s.cancel_run(&peer, id, 1400).expect("cancel");
            }
            let text = if phase == State::Failed {
                "wrong"
            } else {
                "apple"
            };
            s.finish_run(
                &active,
                Some(text),
                phase != State::Unknown,
                if phase == State::Expired { 1800 } else { 1401 },
            )
            .expect("finish");
            if phase == State::Deleted {
                assert!(s.run(&peer, id, 1402).is_err());
            } else {
                assert_eq!(s.run(&peer, id, 1402).expect("read").state, phase);
            }
            empty(&s, id);
        }
    }
}
