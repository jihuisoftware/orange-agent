#[cfg(unix)]
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    use network_coordinator::{Authority, provisioning as local, serve};
    use orange_network::{
        Destination, Network, Role,
        protocol::{Control, Decision},
    };
    use std::path::Path;
    let args: Vec<_> = std::env::args().skip(1).collect();
    let [command, folder, params @ ..] = args.as_slice() else {
        return Err("expected COMMAND PRIVATE_DIR [parameters]".into());
    };
    let dir = Path::new(folder);
    local::root(dir)?;
    let db = dir.join("bindings.sqlite");
    const USAGE: &str = "keygen/id DIR | propose DIR CALLER NODE | offer DIR BINDING_JSON REQUEST_JSON RELAY [ [--adaptive] CALLER_IP NODE_IP ] | managed DIR BINDING_JSON SECONDS [LOOPBACK_PORT [BYTE_LIMIT]] | traffic DIR BINDING_JSON | receipt DIR BINDING_JSON | retire DIR BINDING_JSON CALLER NODE | serve DIR RELAY | \
        approve/revoke DIR RELAY COORDINATOR_ID BINDING_JSON EXPECTED_PARTNER";
    match (command.as_str(), params) {
        ("keygen", []) => println!("{}", local::create(dir)?),
        ("id", []) => println!("{}", local::key(dir)?.public()),
        ("propose", [caller, node]) => {
            let coordinator = local::key(dir)?.public().to_string();
            for id in [caller, node] {
                if *id == coordinator {
                    return Err("coordinator cannot be a party".into());
                }
                orange_network::identity(id)?;
            }
            let b = Authority::open(&db)?.propose(caller.clone(), node.clone())?;
            println!("{}", serde_json::to_string(&b)?);
        }
        ("offer", [binding, request, relay, ips @ ..]) => {
            let approval = local::offer(dir, Path::new(binding), Path::new(request), relay, ips)?;
            println!("{}", serde_json::to_string(&approval)?);
        }
        ("receipt", [binding]) => {
            let b = local::binding(Path::new(binding))?;
            let key = local::key(dir)?;
            let receipt = Authority::open(&db)?.withdrawal_receipt(&b, &key)?;
            println!("{receipt}");
        }
        ("traffic", [binding]) => {
            let b = local::binding(Path::new(binding))?;
            let usage = Authority::open(&db)?
                .traffic_usage(&b)?
                .ok_or("binding has no traffic allowance")?;
            println!("{}", serde_json::to_string(&usage)?);
        }
        ("retire", [binding, caller, node]) => {
            let b = local::binding(Path::new(binding))?;
            if &b.caller != caller || &b.node != node {
                return Err("binding does not match the selected endpoints".into());
            }
            Authority::open(&db)?.retire(&b)?;
            println!("revoked");
        }
        ("managed", [binding, seconds, port @ ..]) if port.len() <= 2 => {
            use std::time::Duration;
            // An operator may restore a single existing binding at the
            // approved URL. Never fall back to another port or public bind.
            let byte_limit = port.get(1).map(|value| value.parse::<u64>()).transpose()?;
            let port = match port.first() {
                None => 0,
                Some(value) => value
                    .parse::<u16>()
                    .ok()
                    .filter(|p| *p >= 1024 && p.to_string() == *value)
                    .ok_or("expected a loopback port from 1024 through 65535")?,
            };
            let b = local::binding(Path::new(binding))?;
            let auth = Authority::open(&db)?;
            let observer = Authority::open(&db)?;
            if !observer.relay_allowed(&b)? {
                return Err("binding unavailable".into());
            }
            let key = local::key(dir)?;
            let lifetime = Duration::from_secs(seconds.parse()?);
            if lifetime.is_zero() || lifetime > Duration::from_secs(3600) {
                return Err("relay lifetime must be 1..3600 seconds".into());
            }
            let group = [key.public().to_string(), b.caller.clone(), b.node.clone()];
            let traffic = Authority::open(&db)?.relay_traffic(&b, byte_limit)?;
            let mut relay =
                network_relay::Relay::with_traffic(port, group, lifetime, traffic).await?;
            let url = relay.url();
            let net = Network::relay_only(key, Role::Coordinator, &url).await?;
            if !observer.relay_allowed(&b)? {
                return Err("binding expired".into());
            }
            println!("{url}");
            let stopped = tokio::select! {
                result=network_coordinator::serve_binding(&net,auth,b,observer)=>result,
                _=relay.closed()=>Ok(()),
                _=tokio::signal::ctrl_c()=>Ok(()),
            };
            // Deliver the QUIC close while the relay is still reachable.
            net.close().await;
            match relay.shutdown().await {
                Ok(()) => {}
                Err(network_relay::Error::Withdrawn) => {
                    eprintln!("Managed relay closed after confirmed withdrawal")
                }
                Err(error) => return Err(format!("managed relay shutdown failed: {error}").into()),
            }
            stopped
                .map_err(|error| format!("managed coordinator stopped unexpectedly: {error:?}"))?;
        }
        ("serve", [relay]) => {
            let auth = Authority::open(&db)?;
            let net = Network::relay_only(local::key(dir)?, Role::Coordinator, relay).await?;
            println!("READY {}", net.id());
            tokio::select! { result=serve(&net,auth)=>result?, sig=tokio::signal::ctrl_c()=>sig?, }
            net.close().await;
        }
        ("approve" | "revoke", [relay, coordinator, binding, expected]) => {
            let b = local::binding(Path::new(binding))?;
            let key = local::key(dir)?;
            let id = key.public().to_string();
            if !((id == b.caller && *expected == b.node) || (id == b.node && *expected == b.caller))
            {
                return Err("binding does not match the selected partner".into());
            }
            let server = Destination::relayed(coordinator, relay)?;
            let net = Network::relay_only(key, Role::Caller, relay).await?;
            let request = if command == "approve" {
                Control::Approve { binding: b }
            } else {
                Control::Revoke { binding: b }
            };
            let reply = net.control(&server, request).await?;
            net.close().await;
            if !matches!(
                (&reply, command.as_str()),
                (Decision::Ready | Decision::Pending, "approve") | (Decision::Revoked, "revoke")
            ) {
                return Err("unexpected decision".into());
            }
            println!("{}", serde_json::to_string(&reply)?);
        }
        _ => return Err(USAGE.into()),
    }
    Ok(())
}

#[cfg(not(unix))]
fn main() -> Result<(), &'static str> {
    Err("private provisioning requires a Unix host")
}
