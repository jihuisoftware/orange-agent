//! Content-addressed immutable uploads. Each part has a unique position in an
//! approved manifest. Only a committed, never-started row may be dispatched.
use super::super::{
    wire::{TTL, digest},
    workspace_wire::{Begin, Commit, MAX_OUTPUT, Workspace, WorkspaceReceipt},
};
use super::{Error, Result, Store};
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

pub(super) fn open(db: &Connection) -> Result<()> {
    db.execute_batch("CREATE TABLE IF NOT EXISTS workspaces(
        id TEXT PRIMARY KEY,peer TEXT NOT NULL,proof TEXT NOT NULL,state TEXT NOT NULL,
        manifest TEXT,due INTEGER NOT NULL,deadline INTEGER NOT NULL,expires INTEGER NOT NULL,
        lease TEXT,output TEXT,sha TEXT,
        CHECK((state='running')=(lease IS NOT NULL)),
        CHECK((state IN ('uploading','queued'))=(manifest IS NOT NULL)),
        CHECK((state='completed')=(output IS NOT NULL)),CHECK((output IS NULL)=(sha IS NULL)));
        CREATE TABLE IF NOT EXISTS workspace_parts(
        workspace TEXT NOT NULL,ordinal INTEGER NOT NULL,body BLOB NOT NULL,PRIMARY KEY(workspace,ordinal));
        CREATE INDEX IF NOT EXISTS workspace_due ON workspaces(state,due);
        CREATE UNIQUE INDEX IF NOT EXISTS one_workspace ON workspaces((1)) WHERE state='running';
        CREATE TRIGGER IF NOT EXISTS purge_workspace AFTER UPDATE OF state ON workspaces
        WHEN NEW.state NOT IN ('uploading','queued') BEGIN
          DELETE FROM workspace_parts WHERE workspace=NEW.id;
        END;
        UPDATE workspaces SET state='unknown',lease=NULL WHERE state='running';")?;
    Ok(())
}
pub(in crate::owned) struct Work {
    pub id: String,
    pub peer: String,
    pub lease: String,
    pub deadline: i64,
    pub required: String,
    pub vm_pin: Option<String>,
    pub module: Vec<u8>,
    pub input: Vec<u8>,
}

fn manifest(db: &Connection, peer: &str, id: &str, state: &str) -> Result<Workspace> {
    let (raw,proof,due,deadline)=db.query_row("SELECT manifest,proof,due,deadline FROM workspaces
        WHERE id=?1 AND peer=?2 AND state=?3 AND EXISTS(SELECT 1 FROM peers WHERE id=?2 AND revoked=0)",
        params![id,peer,state],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,i64>(2)?,r.get::<_,i64>(3)?)))
        .optional()?.ok_or(Error::Missing)?;
    let w: Workspace = serde_json::from_str(&raw).map_err(|_| Error::Config)?;
    if !w.valid()
        || w.id != id
        || w.peer != peer
        || w.start_at != due
        || w.deadline != deadline
        || w.fingerprint() != proof
    {
        return Err(Error::Conflict);
    }
    Ok(w)
}

fn materialize(db: &Connection, w: &Workspace) -> Result<(Vec<u8>, Vec<u8>)> {
    let mut cargo = std::collections::BTreeMap::new();
    let mut module = vec![];
    let mut input = (w.files.len() as u32).to_le_bytes().to_vec();
    for (index, spec) in w.items().enumerate() {
        let body: Vec<u8> = db
            .query_row(
                "SELECT body FROM workspace_parts WHERE workspace=? AND ordinal=?",
                params![w.id, index as i64],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(Error::Conflict)?;
        if body.len() != spec.bytes as usize || digest(&body) != spec.sha256 {
            return Err(Error::Conflict);
        }
        if w.cargo() {
            cargo.insert(
                spec.name.clone(),
                String::from_utf8(body.clone()).map_err(|_| Error::Conflict)?,
            );
        }
        if index == 0 {
            module = body;
            continue;
        }
        input.extend((spec.name.len() as u32).to_le_bytes());
        input.extend(spec.bytes.to_le_bytes());
        input.extend(spec.name.as_bytes());
        input.extend(body);
    }
    if w.cargo() {
        crate::owned::workspace_wire::cargo_snapshot(&cargo).ok_or(Error::Denied)?;
    }
    Ok((module, input))
}

impl Store {
    pub fn sweep_workspaces(&self, at: i64) -> Result<()> {
        self.db.execute("UPDATE workspaces SET state='expired',manifest=NULL,output=NULL,sha=NULL
            WHERE (state IN ('uploading','completed') AND expires<=?1) OR (state='queued' AND deadline<=?1)",[at])?;
        Ok(())
    }
    pub fn workspace(&self, peer: &str, id: &str, at: i64) -> Result<WorkspaceReceipt> {
        self.sweep_workspaces(at)?;
        let mut view = self
            .db
            .query_row(
                "SELECT proof,state,expires,output,sha FROM workspaces
          WHERE id=?1 AND peer=?2 AND EXISTS(SELECT 1 FROM peers WHERE id=?2 AND revoked=0)",
                params![id, peer],
                |r| {
                    Ok(WorkspaceReceipt {
                        id: id.to_string(),
                        peer: peer.to_string(),
                        device: self.device.clone(),
                        fingerprint: r.get(0)?,
                        state: r.get(1)?,
                        expires: r.get(2)?,
                        result: r.get(3)?,
                        sha256: r.get(4)?,
                        received: vec![],
                    })
                },
            )
            .optional()?
            .ok_or(Error::Missing)?;
        if view.result.as_ref().map(digest) != view.sha256 {
            return Err(Error::Conflict);
        }
        view.received = self
            .db
            .prepare("SELECT ordinal FROM workspace_parts WHERE workspace=? ORDER BY ordinal")?
            .query_map([id], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        Ok(view)
    }
    pub fn begin_workspace(&self, peer: &str, req: &Begin, at: i64) -> Result<WorkspaceReceipt> {
        let w = &req.workspace;
        if !w.valid()
            || w.device != self.device
            || w.peer != peer
            || w.approval("upload") != req.approval
        {
            return Err(Error::Denied);
        }
        match self.workspace(peer, &w.id, at) {
            Ok(old) if old.fingerprint == w.fingerprint() => return Ok(old),
            Ok(_) => return Err(Error::Conflict),
            Err(Error::Missing) => (),
            Err(e) => return Err(e),
        }
        if w.approve_by <= at
            || w.approve_by > at + TTL
            || w.start_at < at - TTL
            || w.deadline <= at
            || w.deadline > at + 86400
        {
            return Err(Error::Denied);
        }
        let raw = serde_json::to_string(w).map_err(|_| Error::Config)?;
        if self.paused()? || self.db.execute("INSERT OR IGNORE INTO workspaces(id,peer,proof,state,manifest,due,deadline,expires)
            SELECT ?1,?2,?3,'uploading',?4,?5,?6,?7 WHERE EXISTS(SELECT 1 FROM peers WHERE id=?2 AND revoked=0)
            AND (SELECT count(*) FROM workspaces WHERE state IN ('uploading','queued','running'))<12
            AND (SELECT count(*) FROM workspaces WHERE peer=?2 AND state IN ('uploading','queued','running'))<3",
            params![w.id,peer,w.fingerprint(),raw,w.start_at,w.deadline,w.deadline.min(at+900)])?!=1{return Err(Error::Busy);}
        self.workspace(peer, &w.id, at)
    }
    pub fn require_workspace_profile(
        &self,
        peer: &str,
        id: &str,
        pin: Option<&str>,
        cargo: Option<&str>,
    ) -> Result<()> {
        let w = manifest(&self.db, peer, id, "uploading")?;
        if w.vm_pin().is_some() && w.vm_pin() != if w.cargo() { cargo } else { pin } {
            return Err(Error::Denied);
        }
        Ok(())
    }
    pub fn part(
        &self,
        peer: &str,
        id: &str,
        index: u32,
        bytes: &[u8],
        at: i64,
    ) -> Result<WorkspaceReceipt> {
        self.sweep_workspaces(at)?;
        if self.paused()? {
            return Err(Error::Busy);
        }
        let w = manifest(&self.db, peer, id, "uploading")?;
        let spec = w.items().nth(index as usize).ok_or(Error::Config)?;
        if bytes.len() != spec.bytes as usize
            || digest(bytes) != spec.sha256
            || (w.vm_pin().is_some() && (std::str::from_utf8(bytes).is_err() || bytes.contains(&0)))
            || (w.vm_pin().is_none() && index == 0 && !bytes.starts_with(b"\0asm\x01\0\0\0"))
        {
            return Err(Error::Conflict);
        }
        if self.db.execute(
            "INSERT OR IGNORE INTO workspace_parts VALUES(?,?,?)",
            params![id, index, bytes],
        )? == 0
        {
            let stored: Vec<u8> = self.db.query_row(
                "SELECT body FROM workspace_parts WHERE workspace=? AND ordinal=?",
                params![id, index],
                |r| r.get(0),
            )?;
            if stored != bytes {
                return Err(Error::Conflict);
            }
        }
        self.workspace(peer, id, at)
    }
    pub fn commit_workspace(
        &self,
        peer: &str,
        id: &str,
        req: &Commit,
        at: i64,
    ) -> Result<WorkspaceReceipt> {
        self.sweep_workspaces(at)?;
        if self.paused()? {
            return Err(Error::Busy);
        }
        let tx = self.db.unchecked_transaction()?;
        let w = manifest(&tx, peer, id, "uploading")?;
        if w.approval("execute") != req.approval || w.device != self.device {
            return Err(Error::Denied);
        }
        materialize(&tx, &w)?;
        if tx.execute("UPDATE workspaces SET state='queued',expires=deadline WHERE id=? AND state='uploading'",[id])?!=1{return Err(Error::Conflict);}
        tx.commit()?;
        self.workspace(peer, id, at)
    }
    pub fn delete_workspace(&self, peer: &str, id: &str, at: i64) -> Result<WorkspaceReceipt> {
        self.workspace(peer, id, at)?;
        self.db.execute("UPDATE workspaces SET state='deleted',manifest=NULL,lease=NULL,output=NULL,sha=NULL WHERE id=? AND peer=?",params![id,peer])?;
        self.workspace(peer, id, at)
    }
    pub fn claim_workspace(&self, at: i64) -> Result<Option<Work>> {
        self.sweep_workspaces(at)?;
        if self.paused()? {
            return Ok(None);
        }
        let tx = self.db.unchecked_transaction()?;
        let row=tx.query_row("SELECT id,peer FROM workspaces WHERE state='queued' AND due<=?
            AND EXISTS(SELECT 1 FROM peers WHERE id=workspaces.peer AND revoked=0)
            AND NOT EXISTS(SELECT 1 FROM workspaces WHERE state='running') ORDER BY due,rowid LIMIT 1",
            [at],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?))).optional()?;
        let Some((id, peer)) = row else {
            return Ok(None);
        };
        let w = manifest(&tx, &peer, &id, "queued")?;
        if w.device != self.device {
            return Err(Error::Conflict);
        }
        let (module, input) = materialize(&tx, &w)?;
        let lease = Uuid::new_v4().to_string();
        if tx.execute("UPDATE workspaces SET state='running',manifest=NULL,lease=? WHERE id=? AND state='queued'",params![lease,id])?!=1{
            return Err(Error::Conflict);
        }
        tx.commit()?;
        Ok(Some(Work {
            id,
            peer,
            lease,
            deadline: w.deadline,
            vm_pin: w.vm_pin().map(str::to_owned),
            required: w.required,
            module,
            input,
        }))
    }
    pub fn finish_workspace(
        &self,
        work: &Work,
        output: Option<&str>,
        clean: bool,
        at: i64,
    ) -> Result<()> {
        let verified = output.filter(|t| {
            t.len() <= MAX_OUTPUT
                && !t.trim().is_empty()
                && !t.contains('\0')
                && t.contains(&work.required)
        });
        let state = if !clean {
            "unknown"
        } else if at >= work.deadline {
            "expired"
        } else if verified.is_some() {
            "completed"
        } else {
            "failed"
        };
        let answer = verified.filter(|_| state == "completed");
        if self.db.execute(
            "UPDATE workspaces SET state=?1,lease=NULL,output=?2,sha=?3,expires=?4
            WHERE id=?5 AND peer=?6 AND lease=?7 AND state='running'
            AND EXISTS(SELECT 1 FROM peers WHERE id=?6 AND revoked=0)",
            params![
                state,
                answer,
                answer.map(digest),
                at + 86400,
                work.id,
                work.peer,
                work.lease
            ],
        )? != 1
            && !self.db.query_row(
                "SELECT EXISTS(SELECT 1 FROM workspaces WHERE id=? AND peer=? AND state='deleted')",
                params![work.id, work.peer],
                |r| r.get::<_, bool>(0),
            )?
        {
            return Err(Error::Conflict);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::fixture;
    use super::*;
    use crate::owned::workspace_wire::{FileSpec, PROFILE};
    const PROGRAM: &[u8] = b"\0asm\x01\0\0\0";
    fn sample(peer: &str, device: &str) -> Begin {
        let w = Workspace {
            id: Uuid::new_v4().to_string(),
            peer: peer.into(),
            device: device.into(),
            profile: PROFILE.into(),
            module: FileSpec {
                name: "program.wasm".into(),
                bytes: 8,
                sha256: digest(PROGRAM),
            },
            files: vec![FileSpec {
                name: "src/note.txt".into(),
                bytes: 4,
                sha256: digest("note"),
            }],
            required: "ok".into(),
            approve_by: 1300,
            start_at: 1400,
            deadline: 2000,
        };
        Begin {
            approval: w.approval("upload"),
            workspace: w,
        }
    }
    fn ready(store: &Store, peer: &str) -> Begin {
        let r = sample(peer, &store.device);
        let id = &r.workspace.id;
        store.begin_workspace(peer, &r, 1200).expect("begin");
        store.part(peer, id, 0, PROGRAM, 1200).expect("code");
        store.part(peer, id, 1, b"note", 1200).expect("part");
        store
            .commit_workspace(
                peer,
                id,
                &Commit {
                    approval: r.workspace.approval("execute"),
                },
                1200,
            )
            .expect("commit");
        r
    }
    fn empty(s: &Store) {
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM workspace_parts", [], |r| r
                .get::<_, i64>(0))
                .expect("parts"),
            0
        );
        assert_eq!(s.db.query_row("SELECT count(*) FROM workspaces WHERE manifest IS NOT NULL OR output IS NOT NULL OR lease IS NOT NULL",[],|r|r.get::<_,i64>(0)).expect("state"),0);
    }
    #[test]
    fn cargo_requires_approved_tree_and_matching_profile() {
        use crate::owned::workspace_wire::{CARGO_PIN, CARGO_PROFILE};
        let (_d, s, q) = fixture();
        let peer = &q.question.peer;
        let bytes = [
            "[package]\nname='example'\nversion='0.1.0'",
            "version=4\n[[package]]\nname='example'\nversion='0.1.0'",
            "#[test]fn works(){}",
        ];
        let spec = |name: &str, body: &str| FileSpec {
            name: name.into(),
            bytes: body.len() as u32,
            sha256: digest(body),
        };
        for reject in [true, false] {
            let mut request = sample(peer, &s.device);
            let w = &mut request.workspace;
            let lock = if reject { "version=4" } else { bytes[1] };
            w.profile = CARGO_PROFILE.into();
            w.required.clear();
            w.module = spec("Cargo.toml", bytes[0]);
            w.files = vec![spec("Cargo.lock", lock), spec("src/lib.rs", bytes[2])];
            request.approval = w.approval("upload");
            let auth = Commit {
                approval: w.approval("execute"),
            };
            let id = w.id.clone();
            s.begin_workspace(peer, &request, 1200).expect("review");
            assert!(
                s.require_workspace_profile(peer, &id, Some(CARGO_PIN), None)
                    .is_err()
            );
            assert!(
                s.require_workspace_profile(peer, &id, None, Some(&"0".repeat(64)))
                    .is_err()
            );
            s.require_workspace_profile(peer, &id, None, Some(CARGO_PIN))
                .expect("confirmed profile");
            s.part(peer, &id, 0, bytes[0].as_bytes(), 1201)
                .expect("manifest");
            assert!(s.commit_workspace(peer, &id, &auth, 1201).is_err());
            assert!(s.part(peer, &id, 1, b"changed", 1202).is_err());
            s.part(peer, &id, 1, lock.as_bytes(), 1202).expect("lock");
            s.part(peer, &id, 2, bytes[2].as_bytes(), 1203)
                .expect("source");
            if reject {
                assert!(s.commit_workspace(peer, &id, &auth, 1204).is_err());
                assert!(s.claim_workspace(1400).expect("queue").is_none());
            } else {
                s.commit_workspace(peer, &id, &auth, 1204).expect("commit");
                assert!(s.commit_workspace(peer, &id, &auth, 1205).is_err());
                let work = s.claim_workspace(1400).expect("queue").expect("claim");
                assert_eq!(work.vm_pin.as_deref(), Some(CARGO_PIN));
                assert!(s.claim_workspace(1401).expect("lease").is_none());
            }
            s.delete_workspace(peer, &id, 1402).expect("delete");
            empty(&s);
        }
    }
    #[test]
    fn native_manifest_binds_the_profile_and_rust_sources() {
        use crate::owned::workspace_wire::RUST_VM;
        let (_dir, store, question) = fixture();
        let peer = &question.question.peer;
        let mut r = sample(peer, &store.device);
        let pin = digest("image");
        r.workspace.profile = format!("{RUST_VM}{pin}");
        r.workspace.required.clear();
        r.workspace.module.name = "src/lib.rs".into();
        r.workspace.files[0].name = "src/note.rs".into();
        let code = b"mod note;";
        r.workspace.module.bytes = code.len() as u32;
        r.workspace.module.sha256 = digest(code);
        assert!(r.workspace.valid());
        assert!(store.begin_workspace(peer, &r, 1200).is_err());
        r.approval = r.workspace.approval("upload");
        for name in [
            "src/lib.rs",
            "src/../../escape.rs",
            "src/a.rs/extra.rs",
            "src/build.sh",
            "Cargo.toml",
            "src/.private.rs",
        ] {
            let mut bad = r.workspace.clone();
            bad.files[0].name = name.into();
            assert!(!bad.valid());
        }
        store.begin_workspace(peer, &r, 1200).expect("begin");
        let id = &r.workspace.id;
        assert!(
            store
                .require_workspace_profile(peer, id, None, None)
                .is_err()
        );
        assert!(
            store
                .require_workspace_profile(peer, id, Some(&digest("changed")), None)
                .is_err()
        );
        store
            .require_workspace_profile(peer, id, Some(&pin), None)
            .expect("pinned");
        store.part(peer, id, 0, code, 1200).expect("Rust entry");
        store.part(peer, id, 1, b"note", 1200).expect("Rust source");
        store
            .commit_workspace(
                peer,
                id,
                &Commit {
                    approval: r.workspace.approval("execute"),
                },
                1201,
            )
            .expect("confirm");
        let work = store.claim_workspace(1400).expect("claim").expect("work");
        assert_eq!(work.vm_pin, Some(pin));
        assert_eq!(work.module, code);
        assert_eq!(store.db.query_row("SELECT lease FROM workspaces WHERE id=? AND state='running' AND manifest IS NULL",[id],|r|r.get::<_,String>(0)).expect("live lease"),work.lease);
        store.delete_workspace(peer, id, 1401).expect("removed");
        empty(&store);
        store
            .finish_workspace(&work, Some("late"), true, 1402)
            .expect("drop late reply");
        empty(&store);
    }
    #[test]
    fn manifest_identity_and_tampering() {
        let (_d, s, q) = fixture();
        let peer = &q.question.peer;
        let mut r = sample(peer, &s.device);
        for bad in [
            "../a",
            "/abs",
            "a/.git/secret",
            "a//b",
            "a\\b",
            "program.wasm",
        ] {
            r.workspace.files[0].name = bad.into();
            assert!(!r.workspace.valid());
        }
        let mut r = sample(peer, &s.device);
        r.workspace.files.push(r.workspace.files[0].clone());
        assert!(!r.workspace.valid());
        r.workspace.files.pop();
        r.workspace.required = "changed".into();
        assert!(s.begin_workspace(peer, &r, 1200).is_err());
        r.approval = r.workspace.approval("upload");
        assert!(s.begin_workspace(peer, &r, 1300).is_err());
        let id = &r.workspace.id;
        s.begin_workspace(peer, &r, 1200).expect("begin");
        assert!(s.part(peer, id, 1, b"evil", 1210).is_err());
        assert!(s.part("other", id, 1, b"note", 1210).is_err());
        s.part(peer, id, 1, b"note", 1210).expect("content");
        assert!(
            s.commit_workspace(
                peer,
                id,
                &Commit {
                    approval: r.workspace.approval("execute")
                },
                1210
            )
            .is_err()
        );
        assert!(s.delete_workspace("other", id, 1210).is_err());
        assert!(s.workspace("other", id, 1210).is_err());
        assert_eq!(
            s.workspace(peer, id, 2000).expect("expired").state,
            "expired"
        );
        empty(&s);
    }
    #[test]
    fn resume_by_digest_and_never_replay_started_code() {
        let (dir, s, q) = fixture();
        let peer = &q.question.peer;
        let r = sample(peer, &s.device);
        let id = &r.workspace.id;
        let reopen = |s: Store| {
            drop(s);
            Store::open(&dir.path().join("node.sqlite"), r.workspace.device.clone()).expect("open")
        };
        s.begin_workspace(peer, &r, 1200).expect("begin");
        s.part(peer, id, 1, b"note", 1201).expect("upload");
        let s = reopen(s);
        assert_eq!(s.workspace(peer, id, 1210).expect("resume").received, [1]);
        assert_eq!(
            s.part(peer, id, 1, b"note", 1210)
                .expect("duplicate")
                .received,
            [1]
        );
        s.part(peer, id, 0, PROGRAM, 1210).expect("module");
        assert!(
            s.commit_workspace(
                peer,
                id,
                &Commit {
                    approval: r.approval.clone()
                },
                1210
            )
            .is_err()
        );
        let execute = Commit {
            approval: r.workspace.approval("execute"),
        };
        s.commit_workspace(peer, id, &execute, 1210)
            .expect("approved");
        assert!(s.commit_workspace(peer, id, &execute, 1210).is_err());
        let s = reopen(s);
        assert!(s.claim_workspace(1399).expect("time").is_none());
        s.pause(true).expect("pause");
        assert!(s.claim_workspace(1400).expect("paused").is_none());
        s.pause(false).expect("resume");
        let run = s.claim_workspace(1400).expect("claim").expect("work");
        assert!(run.input.ends_with(b"src/note.txtnote"));
        let s = reopen(s);
        assert_eq!(s.workspace(peer, id, 1401).expect("lost").state, "unknown");
        assert!(s.finish_workspace(&run, Some("ok"), true, 1402).is_err());
        assert!(s.claim_workspace(1410).expect("fenced").is_none());
        empty(&s);
    }
    #[test]
    fn terminal_states_and_revoke_win() {
        for state in [
            "deleted",
            "revoked",
            "completed",
            "unknown",
            "failed",
            "expired",
        ] {
            let (_d, mut s, q) = fixture();
            let peer = &q.question.peer;
            let r = ready(&s, peer);
            let id = &r.workspace.id;
            let work = s.claim_workspace(1400).expect("claim").expect("work");
            if state == "deleted" {
                s.delete_workspace(peer, id, 1401).expect("forget");
            }
            if state == "revoked" {
                s.revoke(peer).expect("revoke");
            }
            s.finish_workspace(
                &work,
                Some(if state == "failed" { "no" } else { "ok" }),
                state != "unknown",
                if state == "expired" { 2001 } else { 1402 },
            )
            .expect("finish");
            if state == "revoked" {
                assert!(s.workspace(peer, id, 1410).is_err());
            } else {
                let r = s.workspace(peer, id, 1410).expect("view");
                assert_eq!(r.state, state);
                if state == "completed" {
                    assert_eq!(r.sha256, Some(digest("ok")));
                    assert_eq!(
                        s.workspace(peer, id, r.expires).expect("purge").state,
                        "expired"
                    );
                } else {
                    assert!(r.result.is_none());
                }
            }
            empty(&s);
        }
    }
}
