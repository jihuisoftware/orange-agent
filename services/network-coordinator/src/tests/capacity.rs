//! Bounded synthetic control transitions. No real-world concurrency, relay,
//! bandwidth or inference throughput is inferred from this serial loop.
use super::*;
use std::time::Instant;

fn measure(samples: &mut Vec<u128>, run: impl FnOnce()) {
    let start = Instant::now();
    run();
    samples.push(start.elapsed().as_nanos());
}
fn stats(mut samples: Vec<u128>) -> serde_json::Value {
    assert!(samples.len() >= 100);
    samples.sort_unstable();
    let rank = |percent: usize| samples[(samples.len() * percent).div_ceil(100) - 1];
    serde_json::json!({"samples":samples.len(),"p50_ns":rank(50),"p95_ns":rank(95),"p99_ns":rank(99)})
}

fn scenario(n: usize, durable: bool) {
    let tmp = tempfile::tempdir().expect("scratch");
    let path = tmp.path().join("control.sqlite");
    let mut db = if durable {
        Authority::open(&path).expect("durable")
    } else {
        Authority::init(Connection::open_in_memory().expect("memory")).expect("schema")
    };
    let mut enrollment = Vec::with_capacity(n);
    let mut requests = Vec::with_capacity(n);
    let mut claims = Vec::with_capacity(n);
    let mut revocations = Vec::with_capacity(n);
    let mut sessions = Vec::with_capacity(n);
    let start = Instant::now();
    for i in 0..n {
        measure(&mut enrollment, || {
            let b = db
                .propose(format!("{:064x}", 1 + 2 * i), format!("{:064x}", 2 + 2 * i))
                .expect("one pair");
            approve(&mut db, &b, now().expect("approval time"));
            sessions.push(b);
        });
    }
    let t = now().expect("logical origin");
    let mut pending = Vec::with_capacity(n);
    for b in &sessions {
        let presence = open(&mut db, b, t);
        let renew = Control::Renew {
            binding: b.clone(),
            presence,
            sequence: 1,
        };
        assert!(matches!(
            db.at(&b.node, renew.clone(), t + 1),
            Ok(Decision::Present { .. })
        ));
        assert_eq!(db.at(&b.node, renew, t + 1), Err(Refusal::Stale));
        measure(&mut requests, || pending.push(issue(&mut db, b, t + 2)));
    }
    let permits = |db: &Authority| {
        db.db
            .query_row("SELECT count(*) FROM permits", [], |r| r.get::<_, i64>(0))
            .expect("outstanding")
    };
    assert_eq!(permits(&db), n as i64);
    if durable {
        drop(db);
        db = Authority::open(&path).expect("restart with pending requests");
    }
    for (b, permit) in sessions.iter().zip(pending) {
        let claim = Control::Claim { permit };
        assert_eq!(db.at(&b.caller, claim.clone(), t + 3), Err(Refusal::Denied));
        measure(&mut claims, || {
            assert_eq!(db.at(&b.node, claim.clone(), t + 3), Ok(Decision::Granted))
        });
        assert_eq!(db.at(&b.node, claim, t + 3), Err(Refusal::Used));
        let old = issue(&mut db, b, t + 4);
        measure(&mut revocations, || {
            assert_eq!(
                db.at(&b.caller, Control::Revoke { binding: b.clone() }, t + 5),
                Ok(Decision::Revoked)
            )
        });
        assert_eq!(
            db.at(&b.node, Control::Claim { permit: old }, t + 5),
            Err(Refusal::Stale)
        );
        assert!(!db.relay_allowed_at(b, t + 5).expect("transport closed"));
    }
    assert_eq!(permits(&db), 0);
    let active: i64 = db
        .db
        .query_row(
            "SELECT count(*) FROM bindings WHERE revoked=0 OR live_until!=0",
            [],
            |r| r.get(0),
        )
        .expect("active");
    assert_eq!(active, 0);
    println!(
        "NETWORK_AUTHORITY {}",
        serde_json::json!({"sessions":n,"durable":durable,"restart":durable,"elapsed_ms":start.elapsed().as_millis(),
        "enroll":stats(enrollment),"locate":stats(requests),"claim":stats(claims),"revoke":stats(revocations),"unexpected_decisions":0,"remaining_permits":0})
    );
}

#[test]
fn bounded_control_session_ladder() {
    for count in [100, 1000, 10000] {
        scenario(count, false);
    }
    scenario(100, true);
}

#[test]
fn expiry_backlog_does_not_block_same_pair_or_restore_old_authority() {
    let (mut db, b) = setup();
    let t = now().expect("clock");
    approve(&mut db, &b, t);
    open(&mut db, &b, t);
    let mut old = Vec::new();
    for n in 0..5 {
        let other = db
            .propose(format!("{:064x}", 3 + 2 * n), format!("{:064x}", 4 + 2 * n))
            .expect("other");
        approve(&mut db, &other, t);
        open(&mut db, &other, t);
        for _ in 0..16 {
            old.push(issue(&mut db, &other, t));
        }
    }
    let mut latest = Vec::new();
    for _ in 0..16 {
        latest.push(issue(&mut db, &b, t + 1));
    }
    let later = t + PERMIT_SECONDS + 1;
    let _ = issue(&mut db, &b, later);
    let remaining: i64 = db
        .db
        .query_row("SELECT count(*) FROM permits", [], |row| row.get(0))
        .expect("count");
    assert_eq!(remaining, 49);
    assert_eq!(
        db.at(
            &b.node,
            Control::Claim {
                permit: latest.pop().unwrap()
            },
            later
        ),
        Err(Refusal::Stale)
    );
    let other = old.pop().unwrap();
    let peer = other.binding.node.clone();
    assert_eq!(
        db.at(&peer, Control::Claim { permit: other }, later),
        Err(Refusal::Stale)
    );
    let mut pending = Vec::new();
    for n in 0..70 {
        pending.push(
            db.propose(
                format!("{:064x}", 200 + 2 * n),
                format!("{:064x}", 201 + 2 * n),
            )
            .expect("pending"),
        );
    }
    db.db
        .execute("UPDATE bindings SET expires=? WHERE caller_ok=0", [t - 1])
        .expect("logical expiry");
    let last = pending.pop().unwrap();
    let fresh = db
        .propose(last.caller.clone(), last.node.clone())
        .expect("same pair renewed");
    assert!(db.relay_allowed(&fresh).expect("fresh"));
    assert!(!db.relay_allowed(&last).expect("expired"));
    assert!(
        db.relay_allowed_at(&b, t + PRESENCE_SECONDS)
            .expect("unaffected")
    );
    let unresolved: i64 = db
        .db
        .query_row(
            "SELECT count(*) FROM bindings WHERE revoked=0 AND expires<? AND caller_ok=0",
            [t],
            |r| r.get(0),
        )
        .expect("bounded");
    assert_eq!(unresolved, 37);
}
