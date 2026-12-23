use super::*;
use crate::checkpoints::{CheckpointError, CheckpointRef};

#[test]
fn history_keeps_the_original_read_boundary_across_restart_and_new_saves() {
    let f = Fixture::new();
    let mut journal = f.open();
    f.start(&mut journal);
    let owner = "alice";
    let run = "run-1";
    let empty = journal
        .checkpoint_history(owner, run, 1, None)
        .expect("empty history");
    assert!(empty.anchor.is_none() && empty.checkpoints.is_empty() && empty.next_cursor.is_none());
    assert!(
        journal
            .read_checkpoint(owner, run, "missing")
            .expect("authorized lookup")
            .is_none()
    );

    for (id, parent) in [
        ("first", None),
        ("second", Some("first")),
        ("third", Some("second")),
        ("fourth", Some("third")),
    ] {
        journal
            .connection
            .execute(
                "INSERT INTO events(run_id,kind) VALUES(?,'fixture.pause')",
                [run],
            )
            .expect("new committed fact");
        journal
            .save_checkpoint(owner, run, id, parent)
            .expect("capture");
    }
    let page = journal
        .checkpoint_history(owner, run, 2, None)
        .expect("first page");
    assert_eq!(
        page.checkpoints
            .iter()
            .map(|c| c.checkpoint_id.as_str())
            .collect::<Vec<_>>(),
        ["fourth", "third"]
    );
    let entry: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/runtime-checkpoint.v1.json"
    ))
    .expect("entry schema");
    let schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/runtime-checkpoint-history.v1.json"
    ))
    .expect("page schema");
    let registry = jsonschema::Registry::new()
        .add("urn:orange:runtime-checkpoint:v1", entry)
        .expect("offline entry")
        .prepare()
        .expect("local registry");
    let validator = jsonschema::options()
        .with_registry(&registry)
        .build(&schema)
        .expect("offline page contract");
    let mut wire = serde_json::to_value(&page).expect("page JSON");
    assert!(validator.is_valid(&wire));
    wire["checkpoints"][0]["snapshot"]["prompt"] = serde_json::json!("unexpected contents");
    assert!(!validator.is_valid(&wire));
    let cursor = page.next_cursor.expect("older records");
    let anchor = page.anchor.expect("fixed anchor");
    assert_eq!(anchor, cursor.anchor);
    let original = journal
        .read_checkpoint(owner, run, "second")
        .expect("lookup")
        .expect("old receipt");
    assert_eq!(original.parent_checkpoint_id.as_deref(), Some("first"));
    assert!(matches!(
        journal.verify_checkpoint_resume(owner, run, "second"),
        Err(CheckpointError::Conflict)
    ));
    journal
        .connection
        .execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'fixture.pause')",
            [run],
        )
        .expect("new event");
    journal
        .save_checkpoint(owner, run, "fifth", Some("fourth"))
        .expect("concurrent append");
    drop(journal);
    let journal = f.open();
    let next = journal
        .checkpoint_history(owner, run, 2, Some(&cursor))
        .expect("same cut after reopen");
    assert_eq!(next.anchor, Some(anchor));
    assert_eq!(next.checkpoints[0], original);
    assert_eq!(next.checkpoints[1].checkpoint_id, "first");
    assert!(next.next_cursor.is_none());
    let fresh = journal
        .checkpoint_history(owner, run, 1, None)
        .expect("new browse");
    assert_eq!(fresh.checkpoints[0].checkpoint_id, "fifth");
    let mut invalid = cursor.clone();
    invalid.before = CheckpointRef::from(&fresh.checkpoints[0]);
    assert!(matches!(
        journal.checkpoint_history(owner, run, 1, Some(&invalid)),
        Err(CheckpointError::Conflict)
    ));
    invalid = cursor.clone();
    invalid.before.record_hash = "f".repeat(64);
    assert!(matches!(
        journal.checkpoint_history(owner, run, 1, Some(&invalid)),
        Err(CheckpointError::Conflict)
    ));
    invalid = cursor.clone();
    invalid.schema_version = 2;
    assert!(matches!(
        journal.checkpoint_history(owner, run, 1, Some(&invalid)),
        Err(CheckpointError::Incompatible)
    ));
    invalid = cursor.clone();
    invalid.run_id = "another-run".into();
    assert!(matches!(
        journal.checkpoint_history(owner, run, 1, Some(&invalid)),
        Err(CheckpointError::Conflict)
    ));
    for size in [0, 51] {
        assert!(matches!(
            journal.checkpoint_history(owner, run, size, None),
            Err(CheckpointError::Invalid)
        ));
    }
    assert!(matches!(
        journal.read_checkpoint("other", run, "second"),
        Err(CheckpointError::Forbidden)
    ));
    journal.revoke_run(owner, run).expect("withdraw");
    assert!(matches!(
        journal.checkpoint_history(owner, run, 2, Some(&cursor)),
        Err(CheckpointError::Forbidden)
    ));
    assert!(matches!(
        journal.read_checkpoint(owner, run, "second"),
        Err(CheckpointError::Forbidden)
    ));
}

#[test]
fn historical_lookup_and_paging_refuse_a_corrupt_later_head() {
    let f = Fixture::new();
    let mut journal = f.open();
    f.start(&mut journal);
    journal
        .save_checkpoint("alice", "run-1", "first", None)
        .expect("first");
    journal
        .connection
        .execute(
            "INSERT INTO events(run_id,kind) VALUES('run-1','fixture.pause')",
            [],
        )
        .expect("event");
    journal
        .save_checkpoint("alice", "run-1", "second", Some("first"))
        .expect("second");
    journal
        .connection
        .execute("UPDATE runtime_checkpoint_heads SET depth=9", [])
        .expect("simulate corrupted head");
    assert!(matches!(
        journal.read_checkpoint("alice", "run-1", "first"),
        Err(CheckpointError::Incompatible)
    ));
    assert!(matches!(
        journal.checkpoint_history("alice", "run-1", 1, None),
        Err(CheckpointError::Incompatible)
    ));
}

#[test]
fn offline_checkpoint_reader_never_starts_or_migrates_a_journal() {
    use crate::{JournalError, checkpoints::CheckpointReader};
    let f = Fixture::new();
    let path = f.private.path().join("journal.sqlite");
    assert!(CheckpointReader::open(&path).is_err());
    assert!(!path.exists() && !path.with_extension("host-lock").exists());
    let mut host = f.open();
    f.start(&mut host);
    let saved = host
        .save_checkpoint("alice", "run-1", "first", None)
        .expect("fixture: save checkpoint");
    assert!(matches!(
        CheckpointReader::open(&path),
        Err(JournalError::Busy)
    ));
    drop(host);
    let reader = CheckpointReader::open(&path).expect("fixture: open");
    assert!(matches!(Journal::open(&path), Err(JournalError::Busy)));
    assert_eq!(
        reader
            .read_checkpoint("alice", "run-1", "first")
            .expect("fixture: read checkpoint"),
        Some(saved)
    );
    assert!(
        reader
            .checkpoint_history("intruder", "run-1", 1, None)
            .is_err()
    );
    drop(reader);
    let db = rusqlite::Connection::open(&path).expect("fixture: open");
    db.pragma_update(None, "user_version", 36)
        .expect("fixture: pragma update");
    drop(db);
    assert!(matches!(
        CheckpointReader::open(&path),
        Err(JournalError::UnsupportedVersion)
    ));
    let db = rusqlite::Connection::open(&path).expect("fixture: open");
    assert_eq!(
        db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
            .expect("fixture: query row"),
        36
    );
}
