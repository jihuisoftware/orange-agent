use network_coordinator::{Authority, serve};
use network_relay::Relay;
use orange_network::{
    Error, Network, Role, SecretKey,
    protocol::{Control, Decision, Operation, Refusal, Reply},
};
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

async fn exercise(relayed: bool, adaptive: bool) -> Result<(), Box<dyn std::error::Error>> {
    let c = SecretKey::generate();
    let u = SecretKey::generate();
    let a = SecretKey::generate();
    let ids = [
        c.public().to_string(),
        u.public().to_string(),
        a.public().to_string(),
    ];
    let pins = ids.clone();
    let relay = if relayed {
        Some(Relay::start(0, ids, Duration::from_secs(90)).await?)
    } else {
        None
    };
    let url = relay.as_ref().map(Relay::url);
    let new_peer = async |key, role| match &url {
        Some(url) if adaptive && role != Role::Coordinator => {
            let peer = if role == Role::Caller {
                &pins[1]
            } else {
                &pins[2]
            };
            Network::adaptive(
                key,
                role,
                url,
                std::net::Ipv4Addr::LOCALHOST,
                &pins[0],
                peer,
            )
            .await
        }
        Some(url) => Network::relay_only(key, role, url).await,
        None => Network::local_direct(key, role).await,
    };
    let coordinator = new_peer(c, Role::Coordinator).await.inspect_err(|_| {
        if let Some(r) = &relay {
            eprintln!(
                "coordinator admission failed, bytes={} denied={}",
                r.used_bytes(),
                r.denied()
            );
        }
    })?;
    let node = new_peer(u, Role::Node).await?;
    let caller = new_peer(a, Role::Caller).await?;
    let server = coordinator.destination()?;
    let target = node.destination()?;
    for endpoint in [&caller, &node, &coordinator] {
        assert_eq!(
            endpoint.direct_sockets().is_empty(),
            relayed && (!adaptive || endpoint.id() == coordinator.id())
        );
        assert!(
            endpoint
                .direct_sockets()
                .iter()
                .all(|addr| addr.ip().is_loopback())
        );
    }
    if let Some(r) = &relay {
        let result = tokio::time::timeout(
            Duration::from_secs(if adaptive { 10 } else { 3 }),
            new_peer(SecretKey::generate(), Role::Caller),
        )
        .await;
        assert!(!matches!(result, Ok(Ok(_))));
        assert!(
            r.denied() > 0,
            "unauthorized endpoint must reach the relay ACL"
        );
    }
    let temp = tempfile::tempdir()?;
    let mut store = Authority::open(&temp.path().join("private.db"))?;
    let b = store.propose(caller.id(), node.id())?;
    let service = tokio::spawn({
        let ep = coordinator.clone();
        async move { serve(&ep, store).await }
    });
    let approve = Control::Approve { binding: b.clone() };
    assert_eq!(
        caller.control(&server, approve.clone()).await?,
        Decision::Pending
    );
    assert!(matches!(
        caller
            .request(&server, &target, &b, Operation::Describe, String::new())
            .await,
        Err(Error::Rejected(Refusal::Denied))
    ));
    assert_eq!(node.control(&server, approve).await?, Decision::Ready);
    let Decision::Present { presence, .. } = node
        .control(&server, Control::Open { binding: b.clone() })
        .await?
    else {
        panic!("no lease")
    };
    let calls = Arc::new(AtomicUsize::new(0));
    let listener = tokio::spawn({
        let (node, coordinator, binding, observed) =
            (node.clone(), server.clone(), b.clone(), calls.clone());
        async move {
            node.serve_node(coordinator, binding, presence, move |op, text| {
                observed.fetch_add(1, Ordering::Relaxed);
                async move {
                    assert_eq!(op, Operation::Describe);
                    assert_eq!(text, "probe-1");
                    Reply::Ok {
                        payload: "reply-1".into(),
                    }
                }
            })
            .await
        }
    });
    assert_eq!(
        caller
            .request(&server, &target, &b, Operation::Describe, "probe-1".into())
            .await?,
        "reply-1"
    );
    if adaptive {
        let initial = caller.selected_data_path();
        assert!(initial.is_some());
        for _ in 0..35 {
            if caller.selected_data_path() == Some("direct") {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        assert_eq!(caller.selected_data_path(), Some("direct"));
        println!(
            "adaptive: initial={initial:?} selected={:?}",
            caller.selected_data_path()
        );
    }
    assert_eq!(
        node.control(&server, Control::Revoke { binding: b.clone() })
            .await?,
        Decision::Revoked
    );
    assert!(matches!(
        caller
            .request(&server, &target, &b, Operation::Describe, "probe-2".into())
            .await,
        Err(Error::Rejected(Refusal::Stale))
    ));
    assert_eq!(calls.load(Ordering::Relaxed), 1);
    tokio::join!(node.close(), caller.close(), coordinator.close());
    listener.await??;
    service.await??;
    if let Some(relay) = relay {
        relay.shutdown().await?;
    }
    Ok(())
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn relay_only_no_direct_and_no_unregistered_client() -> Result<(), Box<dyn std::error::Error>>
{
    exercise(true, false).await
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn direct_loopback_no_relay() -> Result<(), Box<dyn std::error::Error>> {
    exercise(false, false).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn approved_adaptive_connection_still_requires_both_votes_and_one_permit()
-> Result<(), Box<dyn std::error::Error>> {
    exercise(true, true).await
}
