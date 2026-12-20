use super::*;
fn m(n: i64) -> Money {
    Money(Credits::new(n).expect("test money"))
}
fn offer(friend: bool) -> Policy {
    Policy {
        provider: "alice".into(),
        node: "hidden_node_1".into(),
        region: "jp".into(),
        model_version: "qwen".into(),
        model_sha256: "a".repeat(64),
        policy_epoch: 2,
        enabled: true,
        source: if friend {
            Source::FriendGrant
        } else {
            Source::PublicListing
        },
        source_id: if friend {
            "grant".into()
        } else {
            "listing".into()
        },
        source_revision: 4,
        subject: friend.then(|| "bob".into()),
        start: 90,
        end: 180,
        stopped: false,
        jobs_left: 1,
        credits_left: m(if friend { 0 } else { 500 }),
        price_version: "price1".into(),
        fee_bps: 1500,
        meter_digest: "b".repeat(64),
        input_price: m(if friend { 0 } else { 100 }),
        output_price: m(if friend { 0 } else { 200 }),
        output_limit: 512,
        context_tokens: 4096,
        approved_free: friend,
    }
}
fn query() -> Search {
    Search {
        scope: Scope {
            friends: true,
            public: true,
        },
        region: "jp".into(),
        model_version: "qwen".into(),
        input_units: 1000,
        output_limit: 100,
        maximum: m(150),
        preference: Preference::Balanced,
    }
}
#[test]
fn friend_and_public_are_independent_for_three_accounts() {
    for grant in [false, true] {
        for listed in [false, true] {
            let mut f = offer(true);
            let mut l = offer(false);
            f.stopped = !grant;
            l.stopped = !listed;
            for (who, f_ok, l_ok) in [
                ("alice", false, false),
                ("bob", grant, listed),
                ("charlie", false, listed),
            ] {
                assert_eq!(f.eligible(who, &query(), 100).is_ok(), f_ok);
                assert_eq!(l.eligible(who, &query(), 100).is_ok(), l_ok);
            }
        }
    }
}
#[test]
fn no_fallback_to_public_or_reuse_after_pause_or_price_change() {
    let mut f = offer(true);
    let mut l = offer(false);
    let (p, fee) = f.eligible("bob", &query(), 100).expect("friend");
    assert_eq!(fee, m(0));
    let (other, charge) = l.eligible("bob", &query(), 100).expect("public");
    assert_eq!(charge, m(120));
    assert_ne!(p.digest(), other.digest());
    assert!(l.recheck_reserved("bob", &p, 101).is_err());
    f.jobs_left = 0;
    assert_eq!(f.eligible("bob", &query(), 101), Err(Ineligible::Quota));
    assert!(f.recheck_reserved("bob", &p, 101).is_ok());
    l.stopped = true;
    assert!(l.recheck_reserved("bob", &other, 101).is_err());
    assert!(f.recheck_reserved("bob", &p, 101).is_ok());
    f.enabled = false;
    assert!(f.recheck_reserved("bob", &p, 101).is_err());
    f.enabled = true;
    f.policy_epoch += 1;
    assert!(f.recheck_reserved("bob", &p, 102).is_err());
    l.stopped = false;
    l.price_version = "price2".into();
    assert!(l.recheck_reserved("bob", &other, 101).is_err());
}
#[test]
fn amounts_visibility_and_delegation_fail_closed() {
    let mut f = offer(true);
    let mut q = query();
    let l = offer(false);
    let (placement, estimate) = l.eligible("charlie", &q, 100).expect("visible");
    let view = placement
        .project("temporary".into(), estimate, None, 200)
        .expect("directory projection");
    assert_eq!(view.valid_until, 180);
    let mut tariff = crate::pricing::TextPriceView {
        price_version: placement.price_version.clone(),
        model_version: placement.model_version.clone(),
        node_id: placement.node.clone(),
        meter_profile_digest: placement.meter_digest.clone(),
        input_price: placement.input_price,
        output_price: placement.output_price,
        output_limit: placement.output_limit.to_string(),
        fee_bps: placement.fee_bps,
    };
    assert!(view.matches_rate(&tariff));
    tariff.price_version.push('2');
    assert!(!view.matches_rate(&tariff));
    let raw = serde_json::to_string(&view).expect("public view");
    for hidden in [
        "hidden_node_1",
        "alice",
        "charlie",
        "source_id",
        "binding",
        "price1",
    ] {
        assert!(!raw.contains(hidden));
    }
    let mut body = serde_json::to_value(&q).expect("query");
    body["prompt"] = "no".into();
    assert!(serde_json::from_value::<Search>(body).is_err());
    q.maximum = m(119);
    assert_eq!(l.eligible("charlie", &q, 110), Err(Ineligible::Budget));
    q.scope = q.scope.restrict(Scope::default());
    assert_eq!(f.eligible("bob", &q, 103), Err(Ineligible::Denied));
    assert_eq!(l.eligible("bob", &q, 103), Err(Ineligible::Denied));
    f.approved_free = false;
    assert_eq!(f.eligible("bob", &query(), 101), Err(Ineligible::Invalid));
    f.approved_free = true;
    assert_eq!(f.eligible("bob", &query(), 180), Err(Ineligible::Stale));
    f.subject = None;
    assert_eq!(f.eligible("bob", &query(), 101), Err(Ineligible::Denied));
}

#[test]
fn placement_ties_model_to_context_and_amount() {
    let mut f = offer(true);
    let (p, _) = f.eligible("bob", &query(), 100).expect("private");
    f.context_tokens = 1099;
    assert_eq!(
        f.eligible("bob", &query(), 100),
        Err(Ineligible::Unavailable)
    );
    assert_eq!(f.recheck_reserved("bob", &p, 100), Err(Ineligible::Stale));
    let mut invalid = query();
    invalid.input_units = u32::MAX;
    assert_eq!(f.eligible("bob", &invalid, 100), Err(Ineligible::Invalid));
}
