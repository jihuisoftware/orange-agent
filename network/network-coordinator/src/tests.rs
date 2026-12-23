mod capacity;
use super::*;
use orange_network_protocol::Operation;
fn setup() -> (Authority, Binding) {
    let mut db = Authority::init(Connection::open_in_memory().expect("sqlite")).expect("schema");
    let b = db.propose("1".repeat(64), "2".repeat(64)).expect("invite");
    (db, b)
}
fn approve(db: &mut Authority, b: &Binding, t: i64) {
    let op = Control::Approve { binding: b.clone() };
    assert_eq!(db.at(&b.caller, op.clone(), t), Ok(Decision::Pending));
    assert_eq!(db.at(&b.node, op, t), Ok(Decision::Ready));
}
fn open(db: &mut Authority, b: &Binding, t: i64) -> String {
    match db.at(&b.node, Control::Open { binding: b.clone() }, t) {
        Ok(Decision::Present { presence, .. }) => presence,
        _ => panic!("missing session"),
    }
}
fn locate(b: &Binding) -> Control {
    Control::Locate {
        binding: b.clone(),
        operation: Operation::Describe,
        request_hash: "a".repeat(64),
    }
}
fn issue(db: &mut Authority, b: &Binding, t: i64) -> Permit {
    match db.at(&b.caller, locate(b), t) {
        Ok(Decision::Located { permit }) => permit,
        _ => panic!("missing grant"),
    }
}
#[test]
fn owner_approval_expires_and_rejects_forged_roles() {
    let (mut a, b) = setup();
    let t = now().expect("time");
    let op = Control::Approve { binding: b.clone() };
    assert_eq!(a.at(&"3".repeat(64), op.clone(), t), Err(Refusal::Denied));
    assert_eq!(a.at(&b.caller, op.clone(), t), Ok(Decision::Pending));
    assert_eq!(
        a.at(&b.node, Control::Open { binding: b.clone() }, t),
        Err(Refusal::Denied)
    );
    assert_eq!(a.at(&b.node, op, t + 301), Err(Refusal::Stale));
}
#[test]
fn disconnect_fences_all_pending_operations() {
    let (mut a, b) = setup();
    let t = now().expect("time");
    approve(&mut a, &b, t);
    assert_eq!(a.at(&b.caller, locate(&b), t), Err(Refusal::Offline));
    let session = open(&mut a, &b, t);
    let renew = Control::Renew {
        binding: b.clone(),
        presence: session.clone(),
        sequence: 1,
    };
    assert!(a.at(&b.node, renew.clone(), t + 1).is_ok());
    assert_eq!(a.at(&b.node, renew, t + 2), Err(Refusal::Stale));
    let old = issue(&mut a, &b, t + 3);
    open(&mut a, &b, t + 4);
    assert_eq!(
        a.at(&b.node, Control::Claim { permit: old }, t + 5),
        Err(Refusal::Stale)
    );
    assert_eq!(
        a.at(
            &b.node,
            Control::Close {
                binding: b.clone(),
                presence: session
            },
            t + 5
        ),
        Err(Refusal::Stale)
    );
    let expired = issue(&mut a, &b, t + 5);
    assert_eq!(
        a.at(&b.node, Control::Claim { permit: expired }, t + 20),
        Err(Refusal::Stale)
    );
    assert_eq!(a.at(&b.caller, locate(&b), t + 49), Err(Refusal::Offline));
}
#[test]
fn scoped_claim_survives_restart_and_rejects_replay() {
    let dir = tempfile::tempdir().expect("temporary profile");
    let path = dir.path().join("bindings.sqlite");
    let mut a = Authority::open(&path).expect("open");
    let b = a.propose("a".repeat(64), "b".repeat(64)).expect("propose");
    let t = now().expect("time");
    approve(&mut a, &b, t);
    open(&mut a, &b, t);
    let p = issue(&mut a, &b, t);
    let claim = Control::Claim { permit: p.clone() };
    let mut changed = p;
    changed.operation = Operation::Submit;
    assert!(
        a.at(&b.node, Control::Claim { permit: changed }, t)
            .is_err()
    );
    assert_eq!(a.at(&b.caller, claim.clone(), t), Err(Refusal::Denied));
    assert_eq!(a.at(&b.node, claim.clone(), t), Ok(Decision::Granted));
    drop(a);
    let mut a = Authority::open(&path).expect("reopen");
    assert_eq!(a.at(&b.node, claim, t), Err(Refusal::Used));
    let late = issue(&mut a, &b, t);
    let revoke = Control::Revoke { binding: b.clone() };
    assert_eq!(a.at(&b.caller, revoke.clone(), t), Ok(Decision::Revoked));
    assert_eq!(a.at(&b.caller, revoke, t), Ok(Decision::Revoked));
    assert_eq!(
        a.at(&b.node, Control::Claim { permit: late }, t),
        Err(Refusal::Stale)
    );
    assert_eq!(a.at(&b.caller, locate(&b), t), Err(Refusal::Stale));
}

#[test]
fn independent_writers_can_only_consume_one_permit_once() {
    let dir = tempfile::tempdir().expect("profile");
    let path = dir.path().join("authority.db");
    let mut db = Authority::open(&path).expect("open");
    let b = db.propose("a".repeat(64), "b".repeat(64)).expect("propose");
    let clock = now().expect("clock");
    approve(&mut db, &b, clock);
    open(&mut db, &b, clock);
    let call = Control::Claim {
        permit: issue(&mut db, &b, clock),
    };
    let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
    let racers = [db, Authority::open(&path).expect("reopen")].map(|mut authority| {
        let gate = barrier.clone();
        let call = call.clone();
        let peer = b.node.clone();
        std::thread::spawn(move || {
            gate.wait();
            authority.at(&peer, call, clock)
        })
    });
    let result = racers.map(|r| r.join().expect("join"));
    assert!(result.contains(&Ok(Decision::Granted)));
    assert!(result.contains(&Err(Refusal::Used)));
}

#[test]
fn bounded_pending_permits_are_cleared_on_close() {
    let (mut db, b) = setup();
    let t = now().expect("time");
    approve(&mut db, &b, t);
    let presence = open(&mut db, &b, t);
    for _ in 0..16 {
        issue(&mut db, &b, t);
    }
    assert_eq!(db.at(&b.caller, locate(&b), t), Err(Refusal::Busy));
    let p = issue(&mut db, &b, t + PERMIT_SECONDS);
    let close = Control::Close {
        binding: b.clone(),
        presence,
    };
    assert_eq!(
        db.at(&b.caller, close.clone(), t + 16),
        Err(Refusal::Denied)
    );
    assert_eq!(db.at(&b.node, close, t + 16), Ok(Decision::Closed));
    assert_eq!(
        db.at(&b.node, Control::Claim { permit: p }, t + 17),
        Err(Refusal::Stale)
    );
}

#[test]
fn relay_scope_expires_and_old_group_cannot_reopen() -> Result<()> {
    let (mut db, b) = setup();
    let at = now()?;
    assert!(db.relay_allowed(&b)?);
    let mut wrong = b.clone();
    wrong.node = "3".repeat(64);
    assert!(!db.relay_allowed(&wrong)?);
    assert!(!db.relay_allowed_at(&b, at + CHALLENGE_SECONDS + 1)?);
    approve(&mut db, &b, at);
    assert!(db.relay_allowed_at(&b, at + CHALLENGE_SECONDS + 1)?);
    db.decide(&b.node, Control::Revoke { binding: b.clone() })?;
    assert!(!db.relay_allowed(&b)?);
    let next = db.propose(b.caller.clone(), b.node.clone())?;
    assert!(db.relay_allowed(&next)?);
    assert!(!db.relay_allowed(&b)?);
    Ok(())
}

#[test]
fn receipt_survives_reopen_but_cannot_retire_or_cross_bindings() {
    use orange_network::{SecretKey, verify_withdrawal};
    let folder = tempfile::tempdir().expect("private state");
    let path = folder.path().join("bindings.sqlite");
    let authority = SecretKey::generate();
    let key = authority.public().to_string();
    let caller = SecretKey::generate().public().to_string();
    let node = SecretKey::generate().public().to_string();
    let mut db = Authority::open(&path).expect("open");
    let binding = db.propose(caller.clone(), node.clone()).expect("pair");
    assert_eq!(
        db.withdrawal_receipt(&binding, &authority),
        Err(Refusal::Denied)
    );
    assert_eq!(db.relay_allowed(&binding), Ok(true));
    db.retire(&binding).expect("retire");
    drop(db);
    let mut db = Authority::open(&path).expect("reopen");
    let replacement = db.propose(caller, node).expect("new enrollment");
    let receipt = db
        .withdrawal_receipt(&binding, &authority)
        .expect("withdrawn");
    verify_withdrawal(&key, &binding, &receipt).expect("original");
    assert_eq!(
        db.withdrawal_receipt(&binding, &authority),
        Ok(receipt.clone())
    );
    assert_eq!(
        db.withdrawal_receipt(&replacement, &authority),
        Err(Refusal::Denied)
    );
    assert_eq!(db.relay_allowed(&replacement), Ok(true));
    assert!(verify_withdrawal(&key, &replacement, &receipt).is_err());
    let other = SecretKey::generate().public().to_string();
    assert!(verify_withdrawal(&other, &binding, &receipt).is_err());
    let mut stale = binding.clone();
    stale.epoch += 1;
    assert!(verify_withdrawal(&key, &stale, &receipt).is_err());
    let mut reversed = binding.clone();
    std::mem::swap(&mut reversed.node, &mut reversed.caller);
    assert!(verify_withdrawal(&key, &reversed, &receipt).is_err());
    for malformed in [
        "",
        "ow1.",
        &receipt[4..],
        &format!("{receipt}00"),
        &receipt.to_uppercase(),
    ] {
        assert!(verify_withdrawal(&key, &binding, malformed).is_err());
    }
}
