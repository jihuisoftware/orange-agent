//! Only completed turns. The sealed data lives separately from its disposable
//! key. The source session owns that key via ON DELETE CASCADE, even when an
//! older desktop build deletes the session without attaching the vault.
use super::*;
use crate::api::resources::SessionBackup;
use crate::host::resources;
use ring::{
    aead,
    rand::{SecureRandom, SystemRandom},
};
use rusqlite::TransactionBehavior;
use sha2::{Digest, Sha256};
pub(in crate::host) const FILE: &str = "conversation-backups.sqlite";
const MAX: usize = 2 * 1024 * 1024;

fn damaged() -> BridgeError {
    failure("BACKUP_INVALID")
}
fn disk<T>(_: T) -> BridgeError {
    failure("BACKUP_STORAGE")
}

pub(in crate::host) fn connect(root: &Path) -> Result<Connection> {
    let c = db(root)?;
    let path = root.join(FILE);
    let v = personal_jobs::private_db(root, FILE)?;
    v.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA auto_vacuum=FULL;")
        .map_err(disk)?;
    drop(v);
    c.execute(
        "ATTACH DATABASE ? AS vault",
        [path.to_str().ok_or_else(damaged)?],
    )
    .map_err(disk)?;
    c.execute_batch("PRAGMA vault.synchronous=FULL; PRAGMA vault.secure_delete=ON;
      CREATE TABLE IF NOT EXISTS vault.sealed_v1(
        id TEXT PRIMARY KEY,body BLOB NOT NULL CHECK(length(body) BETWEEN 17 AND 2097152));
      CREATE TABLE IF NOT EXISTS main.studio_backup_keys_v1(
        id TEXT PRIMARY KEY,session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
        revision TEXT NOT NULL,source_rev TEXT NOT NULL,created INTEGER NOT NULL,
        turns INTEGER NOT NULL CHECK(turns BETWEEN 1 AND 64),bytes INTEGER NOT NULL,
        secret BLOB NOT NULL CHECK(length(secret)=32),UNIQUE(session,source_rev));").map_err(disk)?;
    Ok(c)
}

async fn run<T: Send + 'static>(
    handle: String,
    work: impl FnOnce(&Host, &Connection) -> Result<T> + Send + 'static,
) -> Result<T> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        let mut c = connect(&h.root)?;
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(disk)?;
        let result = work(h, &tx)?;
        tx.commit().map_err(disk)?;
        Ok(result)
    })
    .await
}
fn cipher(secret: &[u8]) -> Result<aead::LessSafeKey> {
    Ok(aead::LessSafeKey::new(
        aead::UnboundKey::new(&aead::AES_256_GCM, secret).map_err(|_| damaged())?,
    ))
}
fn aad(id: &str, sid: &str, project: &str, revision: &str) -> Result<aead::Aad<Vec<u8>>> {
    Ok(aead::Aad::from(
        serde_json::to_vec(&("oa.turns.v1", id, sid, project, revision)).map_err(disk)?,
    ))
}
#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Body {
    turns: Vec<StudioTurn>,
    model: String,
}
fn validate(b: &Body) -> Result<()> {
    if !(1..=64).contains(&b.turns.len())
        || b.model.is_empty()
        || b.model.len() > 256
        || b.turns.iter().any(|t| {
            t.question.trim().is_empty()
                || t.question.len()
                    > if t.usage.as_ref().is_some_and(|u| {
                        super::super::gateway::external_model(
                            u.selection.protocol.trim_start_matches("partial:"),
                        )
                    }) {
                        super::super::gateway::limits::CHAT_INPUT
                    } else {
                        3000
                    }
                || t.answer.trim().is_empty()
                || t.answer.len() > t.usage.as_ref().map_or(32768, answer_bytes)
        })
    {
        return Err(damaged());
    }
    Ok(())
}
fn save(c: &Connection, room: StudioSession) -> Result<String> {
    let head = room.head;
    if head.unconfirmed || room.turns.is_empty() {
        return Err(failure("BACKUP_NOT_READY"));
    }
    let payload = Body {
        turns: room.turns,
        model: room.model_id.ok_or_else(damaged)?,
    };
    validate(&payload)?;
    let id = key();
    let mut bytes = serde_json::to_vec(&payload).map_err(disk)?;
    let mut secret = [0_u8; 32];
    SystemRandom::new().fill(&mut secret).map_err(disk)?;
    // Exactly one encryption per independent random key. Never update ciphertext.
    cipher(&secret)?
        .seal_in_place_append_tag(
            aead::Nonce::assume_unique_for_key([0; 12]),
            aad(&id, &head.id, &head.project_id, &head.revision)?,
            &mut bytes,
        )
        .map_err(disk)?;
    let count: i64 = c
        .query_row("SELECT count(*) FROM vault.sealed_v1", [], |r| r.get(0))
        .map_err(disk)?;
    if bytes.len() > MAX || count >= 32 {
        return Err(failure("BACKUP_LIMIT"));
    }
    if c.execute(
        "INSERT OR IGNORE INTO studio_backup_keys_v1 VALUES(?,?,?,?,?,?,?,?)",
        params![
            id,
            head.id,
            key(),
            head.revision,
            runs::now()?,
            head.turn_count,
            bytes.len() as u32,
            secret.as_slice()
        ],
    )
    .map_err(disk)?
        != 1
    {
        return Err(failure("BACKUP_DUPLICATE"));
    }
    c.execute(
        "INSERT INTO vault.sealed_v1 VALUES(?,?)",
        params![id, bytes],
    )
    .map_err(disk)?;
    Ok(id)
}
pub(crate) async fn create(handle: String, session: String, revision: String) -> Result<String> {
    run(handle, move |h, c| {
        resources::admit(&h.root, MAX as u64)?;
        let room = load(h, c, &session)?;
        if room.head.revision != revision {
            return Err(changed());
        }
        save(c, room)
    })
    .await
}
struct Record {
    meta: SessionBackup,
    sid: String,
    project: String,
    title: String,
    source: String,
    pending: bool,
}
fn record(c: &Connection, id: &str) -> Result<Record> {
    c.query_row("SELECT k.id,k.revision,s.revision,k.created,k.turns,k.bytes,k.session,s.project,s.title,k.source_rev,s.pending IS NOT NULL
       FROM studio_backup_keys_v1 k JOIN studio_sessions_v1 s ON s.id=k.session WHERE k.id=?",[id],|r|Ok(Record{
        meta:SessionBackup{id:r.get(0)?,revision:r.get(1)?,session_revision:r.get(2)?,
        created_unix:r.get::<_,i64>(3)?.to_string(),turns:r.get(4)?,bytes:r.get(5)?,valid:false},
        sid:r.get(6)?,project:r.get(7)?,title:r.get(8)?,source:r.get(9)?,pending:r.get(10)?,
       })).optional().map_err(disk)?.ok_or_else(changed)
}
fn decode(c: &Connection, b: &Record) -> Result<Body> {
    let (secret, mut body): (Vec<u8>, Vec<u8>) = c
        .query_row(
            "SELECT secret,body FROM vault.sealed_v1 v JOIN studio_backup_keys_v1 k USING(id)
          WHERE id=? AND length(body)=k.bytes AND length(body)<=2097152 AND length(secret)=32",
            [&b.meta.id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(disk)?
        .ok_or_else(damaged)?;
    let plaintext = cipher(&secret)?
        .open_in_place(
            aead::Nonce::assume_unique_for_key([0; 12]),
            aad(&b.meta.id, &b.sid, &b.project, &b.source)?,
            &mut body,
        )
        .map_err(|_| damaged())?;
    let content: Body = serde_json::from_slice(plaintext).map_err(|_| damaged())?;
    validate(&content)?;
    if content.turns.len() != b.meta.turns as usize {
        return Err(damaged());
    }
    Ok(content)
}
pub(crate) async fn list(handle: String, session: String) -> Result<Vec<SessionBackup>> {
    run(handle, move |h, c| {
        let project: String = c
            .query_row(
                "SELECT project FROM studio_sessions_v1 WHERE id=?",
                [&session],
                |r| r.get(0),
            )
            .optional()
            .map_err(disk)?
            .ok_or_else(changed)?;
        access(h, c, &project)?;
        let mut q = c
            .prepare(
                "SELECT id FROM studio_backup_keys_v1 WHERE session=? ORDER BY rowid DESC LIMIT 32",
            )
            .map_err(disk)?;
        let mut out = vec![];
        for id in q
            .query_map([session], |r| r.get::<_, String>(0))
            .map_err(disk)?
        {
            let mut b = record(c, &id.map_err(disk)?)?;
            b.meta.valid = match decode(c, &b) {
                Ok(_) => true,
                Err(e) if e.code == "BACKUP_INVALID" => false,
                Err(e) => return Err(e),
            };
            out.push(b.meta);
        }
        Ok(out)
    })
    .await
}
fn branch(c: &Connection, b: Record, revision: &str, session_revision: &str) -> Result<String> {
    if b.meta.revision != revision || b.meta.session_revision != session_revision || b.pending {
        return Err(changed());
    }
    let content = decode(c, &b)?;
    let new = insert(
        c,
        &b.project,
        &format!("恢复 · {}", b.title.chars().take(70).collect::<String>()),
    )?;
    for (i, turn) in content.turns.into_iter().enumerate() {
        c.execute(
            "INSERT INTO studio_turns_v1 VALUES(?,?,?,?)",
            params![new, i as u32 + 1, turn.question, turn.answer],
        )
        .map_err(disk)?;
        if let Some(usage) = turn.usage {
            c.execute(
                "INSERT INTO studio_usage_v1 VALUES(?,?,?)",
                params![
                    new,
                    i as u32 + 1,
                    serde_json::to_string(&usage).map_err(disk)?
                ],
            )
            .map_err(disk)?;
        }
    }
    ensure(
        c.execute(
            "UPDATE studio_sessions_v1 SET model=? WHERE id=?",
            params![content.model, new],
        )
        .map_err(disk)?,
    )?;
    // Consume the reviewed version in the same transaction as the new branch.
    ensure(
        c.execute(
            "UPDATE studio_backup_keys_v1 SET revision=? WHERE id=? AND revision=?",
            params![key(), b.meta.id, revision],
        )
        .map_err(disk)?,
    )?;
    Ok(new)
}
pub(crate) async fn restore(
    handle: String,
    id: String,
    revision: String,
    session_revision: String,
) -> Result<String> {
    run(handle, move |h, c| {
        resources::admit(&h.root, MAX as u64)?;
        let b = record(c, &id)?;
        access(h, c, &b.project)?;
        branch(c, b, &revision, &session_revision)
    })
    .await
}
pub(crate) async fn forget(handle: String, id: String, revision: String) -> Result<()> {
    run(handle, move |h, c| {
        let b = record(c, &id)?;
        access(h, c, &b.project)?;
        ensure(
            c.execute(
                "DELETE FROM studio_backup_keys_v1 WHERE id=? AND revision=?",
                params![id, revision],
            )
            .map_err(disk)?,
        )?;
        c.execute("DELETE FROM vault.sealed_v1 WHERE id=?", [id])
            .map_err(disk)?;
        Ok(())
    })
    .await
}
const ORPHANS: &str =
    "NOT EXISTS (SELECT 1 FROM main.studio_backup_keys_v1 k WHERE k.id=sealed_v1.id)";
pub(in crate::host) fn orphans(c: &Connection) -> Result<(u32, u64, String)> {
    let mut hash = Sha256::new();
    let mut q = c
        .prepare(&format!(
            "SELECT id,length(body) FROM vault.sealed_v1 WHERE {ORPHANS} ORDER BY id"
        ))
        .map_err(disk)?;
    let (mut count, mut total) = (0u32, 0u64);
    for row in q
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, u32>(1)?)))
        .map_err(disk)?
    {
        let (id, bytes) = row.map_err(disk)?;
        count += 1;
        total = total.checked_add(u64::from(bytes)).ok_or_else(damaged)?;
        hash.update(serde_json::to_vec(&(id, bytes)).map_err(disk)?);
    }
    Ok((count, total, hex::encode(hash.finalize())))
}
fn purge(c: &Connection, digest: &str) -> Result<u32> {
    let (count, _, expected) = orphans(c)?;
    if count == 0 || expected != digest {
        return Err(changed());
    }
    if c.execute(&format!("DELETE FROM vault.sealed_v1 WHERE {ORPHANS}"), [])
        .map_err(disk)?
        != count as usize
    {
        return Err(changed());
    }
    Ok(count)
}
pub(crate) async fn clean(handle: String, digest: String) -> Result<u32> {
    run(handle, move |_, c| purge(c, &digest)).await
}

#[cfg(test)]
mod tests {
    use super::*;
    fn seed(c: &Connection) -> (String, String) {
        let sid = insert(c, "personal", "example").expect("insert test record");
        c.execute(
            "INSERT INTO studio_turns_v1 VALUES(?,1,'unique private question','private text')",
            [&sid],
        )
        .expect("apply fixture change");
        c.execute(
            "UPDATE studio_sessions_v1 SET model='local',draft='never copied' WHERE id=?",
            [&sid],
        )
        .expect("apply fixture change");
        let id = save(c, read(c, &sid).expect("read snapshot")).expect("save snapshot");
        (sid, id)
    }
    #[test]
    fn reopened_backup_restores_after_loss_of_turn_only_once_without_draft() {
        let dir = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("resolve test directory"),
        )
        .expect("create private test directory");
        let c = connect(dir.path()).expect("connect to test store");
        let (sid, id) = seed(&c);
        assert!(save(&c, read(&c, &sid).expect("read snapshot")).is_err());
        c.execute("DELETE FROM studio_turns_v1", [])
            .expect("apply fixture change");
        drop(c);
        let bytes = std::fs::read(dir.path().join(FILE)).expect("read snapshot");
        assert!(!bytes.windows(7).any(|w| w == b"private"));
        let c = connect(dir.path()).expect("connect to test store");
        let b = record(&c, &id).expect("record test data");
        let rev = b.meta.revision.clone();
        let room = b.meta.session_revision.clone();
        let new = branch(&c, b, &rev, &room).expect("create test branch");
        assert_eq!(
            read(&c, &new).expect("read snapshot").turns[0].answer,
            "private text"
        );
        assert!(read(&c, &new).expect("read snapshot").draft.is_empty());
        assert!(read(&c, &sid).expect("read snapshot").turns.is_empty());
        assert!(branch(&c, record(&c, &id).expect("record test data"), &rev, &room).is_err());
    }
    #[test]
    fn original_deletion_invalidates_ciphertext_and_cleanup_checks_exact_selection() {
        let dir = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("resolve test directory"),
        )
        .expect("create private test directory");
        let c = connect(dir.path()).expect("connect to test store");
        let (sid, id) = seed(&c);
        let (_, other) = seed(&c);
        drop(c);
        let old = db(dir.path()).expect("open test database");
        old.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [sid])
            .expect("apply fixture change");
        drop(old);
        let c = connect(dir.path()).expect("connect to test store");
        assert!(record(&c, &id).is_err());
        let (n, _, digest) = orphans(&c).expect("find orphaned snapshots");
        assert_eq!(n, 1);
        assert!(purge(&c, "unrelated").is_err());
        assert_eq!(purge(&c, &digest).expect("purge test data"), 1);
        assert!(purge(&c, &digest).is_err());
        assert!(decode(&c, &record(&c, &other).expect("record test data")).is_ok());
    }
    #[test]
    fn tampering_and_pending_source_cannot_create_a_branch() {
        let dir = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("resolve test directory"),
        )
        .expect("create private test directory");
        let c = connect(dir.path()).expect("connect to test store");
        let (sid, id) = seed(&c);
        let b = record(&c, &id).expect("record test data");
        c.execute(
            "UPDATE studio_sessions_v1 SET pending='busy' WHERE id=?",
            [&sid],
        )
        .expect("apply fixture change");
        assert!(
            branch(
                &c,
                record(&c, &id).expect("record test data"),
                &b.meta.revision,
                &b.meta.session_revision
            )
            .is_err()
        );
        c.execute(
            "UPDATE studio_sessions_v1 SET pending=NULL WHERE id=?",
            [sid],
        )
        .expect("apply fixture change");
        c.execute("UPDATE vault.sealed_v1 SET body=zeroblob(length(body))", [])
            .expect("apply fixture change");
        assert!(
            branch(
                &c,
                record(&c, &id).expect("record test data"),
                &b.meta.revision,
                &b.meta.session_revision
            )
            .is_err()
        );
        assert_eq!(
            c.query_row("SELECT count(*) FROM studio_sessions_v1", [], |r| r
                .get::<_, i32>(0))
                .expect("read stored state"),
            1
        );
    }
    #[test]
    fn sqlite_full_fault_rolls_back_both_key_and_payload() {
        let dir = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("resolve test directory"),
        )
        .expect("create private test directory");
        let mut c = connect(dir.path()).expect("connect to test store");
        let sid = insert(&c, "personal", "room").expect("insert test record");
        c.execute(
            "INSERT INTO studio_turns_v1 VALUES(?,1,'question',?)",
            params![sid, "z".repeat(16000)],
        )
        .expect("apply fixture change");
        c.execute("UPDATE studio_sessions_v1 SET model='local'", [])
            .expect("apply fixture change");
        let pages: i64 = c
            .query_row("PRAGMA vault.page_count", [], |r| r.get(0))
            .expect("read stored state");
        let ceiling: i64 = c
            .query_row(&format!("PRAGMA vault.max_page_count={pages}"), [], |r| {
                r.get(0)
            })
            .expect("read stored state");
        assert_eq!(ceiling, pages);
        let tx = c.transaction().expect("start transaction");
        let error = save(&tx, read(&tx, &sid).expect("read snapshot"))
            .expect_err("reject invalid snapshot");
        assert_eq!(error.code, "BACKUP_STORAGE");
        drop(tx);
        drop(c);
        let c = connect(dir.path()).expect("connect to test store");
        for table in ["studio_backup_keys_v1", "vault.sealed_v1"] {
            assert_eq!(
                c.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r
                    .get::<_, u32>(0))
                    .expect("read stored state"),
                0
            );
        }
        assert_eq!(
            read(&c, &sid).expect("read snapshot").turns[0].answer.len(),
            16000
        );
    }
}
