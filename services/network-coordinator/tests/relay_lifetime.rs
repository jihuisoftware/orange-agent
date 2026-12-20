//! Real encrypted loopback sockets, synthetic read requests. The caller,
//! coordinator and node have separate identities. No model or real job.
use network_coordinator::{Authority, serve_binding};
use network_relay::{BLOCK_BYTES, Relay};
use orange_network::{
    Network, Role, SecretKey,
    protocol::{Control, Decision, Operation, Reply},
};
use std::{
    error::Error,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::time::timeout;

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn presence_renewal_and_external_withdrawal() -> Result<(), Box<dyn Error>> {
    let long = std::env::var("ORANGE_RELAY_SOAK").as_deref() == Ok("1");
    let (count, interval) = if long {
        (120, Duration::from_millis(520))
    } else {
        (10, Duration::from_millis(25))
    };
    let temp = tempfile::tempdir()?;
    let path = temp.path().join("authority.sqlite");
    let db = || Authority::open(&path);
    let [c, n, a] = std::array::from_fn(|_| SecretKey::generate());
    let ids = [
        c.public().to_string(),
        n.public().to_string(),
        a.public().to_string(),
    ];
    let binding = db()?.propose(ids[2].clone(), ids[1].clone())?;
    let traffic = db()?.relay_traffic(&binding, Some(16 * 1024 * 1024))?;
    let relay = Relay::with_traffic(0, ids, Duration::from_secs(200), traffic).await?;
    let url = relay.url();
    let coordinator = Network::relay_only(c, Role::Coordinator, &url).await?;
    let node = Network::relay_only(n, Role::Node, &url).await?;
    let caller = Network::relay_only(a, Role::Caller, &url).await?;
    for ep in [&coordinator, &node, &caller] {
        assert!(ep.direct_sockets().is_empty());
    }
    let server = coordinator.destination()?;
    let target = node.destination()?;
    let control = tokio::spawn({
        let auth = db()?;
        let observer = db()?;
        let scope = binding.clone();
        let coordinator = coordinator.clone();
        async move { serve_binding(&coordinator, auth, scope, observer).await }
    });
    let approve = Control::Approve {
        binding: binding.clone(),
    };
    assert_eq!(
        caller.control(&server, approve.clone()).await?,
        Decision::Pending
    );
    assert_eq!(node.control(&server, approve).await?, Decision::Ready);
    let Decision::Present { presence, .. } = node
        .control(
            &server,
            Control::Open {
                binding: binding.clone(),
            },
        )
        .await?
    else {
        panic!("no presence");
    };
    let calls = Arc::new(AtomicUsize::new(0));
    let listen = tokio::spawn({
        let node = node.clone();
        let server = server.clone();
        let id = binding.clone();
        let active = presence.clone();
        let calls = calls.clone();
        async move {
            node.serve_node(server, id, active, move |op, text| {
                calls.fetch_add(1, Ordering::Relaxed);
                async move {
                    assert_eq!(op, Operation::Describe);
                    Reply::Ok { payload: text }
                }
            })
            .await
        }
    });
    let started = Instant::now();
    let mut renew = Instant::now();
    let mut seq = 0;
    let mut timings = Vec::new();
    for i in 0..count {
        if renew.elapsed() >= Duration::from_secs(12) {
            seq += 1;
            let tick = Control::Renew {
                binding: binding.clone(),
                presence: presence.clone(),
                sequence: seq,
            };
            let status = node.control(&server, tick).await?;
            assert!(matches!(status,Decision::Present{presence:current,..} if current==presence));
            renew = Instant::now();
        }
        let stamp = Instant::now();
        let payload = format!("sample-{i}");
        let response = caller
            .request(
                &server,
                &target,
                &binding,
                Operation::Describe,
                payload.clone(),
            )
            .await?;
        timings.push(stamp.elapsed().as_micros());
        assert_eq!(payload, response);
        tokio::time::sleep(interval).await;
    }
    let duration = started.elapsed().as_millis();
    if long {
        assert!(seq >= 5 && duration >= 60000);
    }
    let bytes = relay.used_bytes();
    let usage = db()?.traffic_usage(&binding)?.expect("metered binding");
    assert!(bytes > 0);
    assert!(u64::from(usage.reserved_bytes) >= bytes);
    assert!(u64::from(usage.reserved_bytes) - bytes < BLOCK_BYTES);
    let revoking = Instant::now();
    db()?.retire(&binding)?;
    assert!(!db()?.relay_allowed(&binding)?);
    timeout(Duration::from_secs(4), control).await???;
    relay.shutdown().await?;
    let delay = revoking.elapsed().as_millis();
    assert!(
        tokio::net::TcpStream::connect(url.trim_start_matches("http://").trim_end_matches('/'))
            .await
            .is_err()
    );
    assert!(db()?.relay_traffic(&binding, None).is_err());
    assert_eq!(calls.load(Ordering::Relaxed), count);
    tokio::join!(node.close(), caller.close(), coordinator.close());
    listen.await??;
    if long {
        timings.sort_unstable();
        println!(
            "NETWORK_RELAY_SOAK samples={count} local_only=true duration_ms={duration} renewals={seq} p50_us={} p95_us={} p99_us={} used_bytes={bytes} reserved_bytes={} retirement_ms={delay} duplicate_calls=0 errors=0",
            timings[59], timings[113], timings[118], usage.reserved_bytes
        );
    }
    Ok(())
}
