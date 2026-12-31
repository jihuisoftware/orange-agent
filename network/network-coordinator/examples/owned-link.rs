//! End-to-end pilot adapter. The SDK never sees a URL to dial on behalf of
//! the caller. Only this local adapter owns a dedicated loopback v1 pairing.
//! No pairing, shell, filesystem, plan or generic HTTP operation is exported.
#[cfg(unix)]
#[path = "../../../server/contracts/personal-node/pool_v4.rs"]
pub mod pool_wire;
#[cfg(unix)]
#[path = "../../../server/contracts/personal-node/v1.rs"]
pub mod wire;

#[cfg(unix)]
mod pilot {
    use super::{pool_wire, wire};
    use network_coordinator::provisioning as local;
    use orange_network::{
        Destination, Network, Role,
        protocol::{Binding, Control, Decision, Operation, Refusal, Reply},
    };
    use reqwest::{Client, Method};
    use serde::Deserialize;
    use std::{
        io::Read,
        net::SocketAddrV4,
        path::Path,
        sync::Arc,
        time::{Duration, SystemTime, UNIX_EPOCH},
    };
    type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Target {
        binding: Binding,
        endpoint: String,
        cert_hex: String,
        device: String,
        peer: String,
        key: String,
    }
    struct LocalNode {
        target: Target,
        client: Client,
    }
    impl LocalNode {
        fn load(path: &Path, binding: &Binding) -> Result<Self> {
            let target: Target = serde_json::from_slice(&local::read(path, 24576)?)?;
            let addr: SocketAddrV4 = target
                .endpoint
                .strip_prefix("https://")
                .ok_or("expected TLS")?
                .parse()?;
            if !addr.ip().is_loopback()
                || addr.port() == 0
                || target.endpoint != format!("https://{addr}")
                || target.binding != *binding
                || !wire::uuid4(&target.peer)
                || !wire::hex64(&target.key)
            {
                return Err("invalid local pairing".into());
            }
            let der = hex::decode(&target.cert_hex)?;
            if wire::digest(&der) != target.device {
                return Err("invalid local pin".into());
            }
            let client = Client::builder()
                .https_only(true)
                .no_proxy()
                .tls_built_in_root_certs(false)
                .add_root_certificate(reqwest::Certificate::from_der(&der)?)
                .redirect(reqwest::redirect::Policy::none())
                .retry(reqwest::retry::never())
                .connect_timeout(Duration::from_secs(3))
                .timeout(Duration::from_secs(10))
                .build()?;
            Ok(Self { target, client })
        }
        fn verify(&self, d: &wire::Device) -> bool {
            d.peer == self.target.peer
                && d.device == self.target.device
                && d.protocol == wire::PROTOCOL
                && d.context == 4096
                && wire::supported_model(&d.backend, &d.model_sha256)
        }
        async fn dispatch(&self, op: Operation, text: String) -> Reply {
            let denied = || Reply::Rejected {
                reason: Refusal::Denied,
            };
            let mut expected = None;
            let mut body = None;
            let (method, path) = match op {
                Operation::Describe if text.is_empty() => (Method::GET, "device".to_owned()),
                Operation::Models if text.is_empty() => (Method::GET, "studio-models".to_owned()),
                Operation::Readiness if text.is_empty() => (Method::GET, "readiness".to_owned()),
                Operation::Get | Operation::Forget | Operation::Cancel if wire::uuid4(&text) => {
                    expected = Some((text.clone(), None));
                    match op {
                        Operation::Cancel => (Method::POST, format!("tasks/{text}/cancel")),
                        Operation::Forget => (Method::DELETE, format!("tasks/{text}")),
                        _ => (Method::GET, format!("tasks/{text}")),
                    }
                }
                Operation::Submit => {
                    let Ok(request) = serde_json::from_str::<wire::Submission>(&text) else {
                        return denied();
                    };
                    let Ok(clock) = SystemTime::now().duration_since(UNIX_EPOCH) else {
                        return denied();
                    };
                    let at = clock.as_secs() as i64;
                    let q = &request.question;
                    if !q.valid()
                        || q.peer != self.target.peer
                        || q.device != self.target.device
                        || q.expires <= at
                        || q.expires > at + wire::TTL
                        || q.approval() != request.approval
                    {
                        return denied();
                    }
                    expected = Some((q.id.clone(), Some(request.approval.clone())));
                    body = Some(request);
                    (Method::POST, "tasks".to_owned())
                }
                _ => return denied(),
            };
            let mut request = self
                .client
                .request(method, format!("{}/v1/{path}", self.target.endpoint))
                .bearer_auth(&self.target.key);
            if let Some(submit) = body {
                request = request.json(&submit);
            }
            let Ok(mut response) = request.send().await else {
                return Reply::Unknown;
            };
            match response.status().as_u16() {
                200 => (),
                403 => return denied(),
                409 => {
                    return Reply::Rejected {
                        reason: Refusal::Stale,
                    };
                }
                503 => {
                    return Reply::Rejected {
                        reason: Refusal::Busy,
                    };
                }
                _ => return Reply::Unknown,
            }
            let interactive = op == Operation::Models
                && response
                    .headers()
                    .get("x-orange-interactive")
                    .and_then(|v| v.to_str().ok())
                    == Some(wire::INTERACTIVE);
            let mut bytes = Vec::new();
            loop {
                match response.chunk().await {
                    Ok(None) => break,
                    Ok(Some(part)) if bytes.len() + part.len() <= 128 * 1024 => {
                        bytes.extend_from_slice(&part)
                    }
                    _ => return Reply::Unknown,
                }
            }
            let valid =
                match op {
                    Operation::Describe => serde_json::from_slice::<wire::Device>(&bytes)
                        .is_ok_and(|d| self.verify(&d)),
                    Operation::Models => serde_json::from_slice::<Vec<wire::Device>>(&bytes)
                        .is_ok_and(|ds| {
                            (1..=2).contains(&ds.len()) && ds.iter().all(|d| self.verify(d))
                        }),
                    Operation::Readiness => serde_json::from_slice::<pool_wire::Capacity>(&bytes)
                        .is_ok_and(|c| self.verify(&c.device) && c.valid_readiness()),
                    _ => serde_json::from_slice::<wire::Receipt>(&bytes).is_ok_and(|r| {
                        r.peer == self.target.peer
                            && r.device == self.target.device
                            && expected.is_some_and(|(id, hash)| {
                                id == r.id && hash.is_none_or(|h| r.approval == h)
                            })
                    }),
                };
            if !valid {
                return Reply::Unknown;
            }
            if interactive {
                let Ok(profiles) = serde_json::from_slice(&bytes) else {
                    return Reply::Unknown;
                };
                let catalog = wire::NetworkModels::Studio {
                    profiles,
                    interactive: wire::INTERACTIVE.into(),
                };
                let Ok(payload) = serde_json::to_string(&catalog) else {
                    return Reply::Unknown;
                };
                return Reply::Ok { payload };
            }
            match String::from_utf8(bytes) {
                Ok(payload) => Reply::Ok { payload },
                Err(_) => Reply::Unknown,
            }
        }
    }

    pub async fn run() -> Result<()> {
        let args: Vec<_> = std::env::args().skip(1).collect();
        let [mode, dir, relay, authority, path, route @ ..] = args.as_slice() else {
            return Err(
                "expected serve/call PRIVATE_DIR RELAY COORDINATOR_ID BINDING_JSON [BIND_IP PEER]"
                    .into(),
            );
        };
        // Optional addresses are provided only by the local operator. Never
        // parse a direct candidate from question content or relay replies.
        let direct = match route {
            [] => None,
            [ip, other] => Some((ip.parse::<std::net::Ipv4Addr>()?, other)),
            _ => return Err("invalid local routing configuration".into()),
        };
        let dir = Path::new(dir);
        let b = local::binding(Path::new(path))?;
        let key = local::key(dir)?;
        let id = key.public().to_string();
        let control = Destination::relayed(authority, relay)?;
        match mode.as_str() {
            "serve" if id == b.node => {
                let local = Arc::new(LocalNode::load(&dir.join("target.json"), &b)?);
                let side = if let Some((bind, peer)) = direct {
                    Some(
                        Network::private_direct(key.clone(), Role::Node, bind, peer.parse()?)
                            .await?,
                    )
                } else {
                    None
                };
                let net = Network::relay_only(key, Role::Node, relay).await?;
                let Decision::Present { presence, .. } = net
                    .control(&control, Control::Open { binding: b.clone() })
                    .await?
                else {
                    return Err("node not admitted".into());
                };
                let dispatch = move |op, text| {
                    let adapter = local.clone();
                    async move { adapter.dispatch(op, text).await }
                };
                let server = net.serve_node(
                    control.clone(),
                    b.clone(),
                    presence.clone(),
                    dispatch.clone(),
                );
                let direct_server = async {
                    match &side {
                        Some(link) => {
                            net.serve_node_over(
                                link,
                                control.clone(),
                                b.clone(),
                                presence.clone(),
                                dispatch,
                            )
                            .await
                        }
                        None => std::future::pending().await,
                    }
                };
                tokio::pin!(server, direct_server);
                let mut interval = tokio::time::interval(Duration::from_secs(12));
                interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                interval.tick().await;
                let mut sequence = 0;
                if let Some(link) = &side {
                    let sockets = link.direct_sockets();
                    let [addr] = sockets.as_slice() else {
                        return Err("unexpected sockets".into());
                    };
                    println!("READY {addr}");
                } else {
                    println!("READY");
                }
                loop {
                    tokio::select! {
                        res=&mut server=>{res?;break;}
                        res=&mut direct_server=>{res?;break;}
                        sig=tokio::signal::ctrl_c()=>{sig?;break;}
                        _=interval.tick()=>{
                            sequence+=1;
                            let decision=net.control(&control,Control::Renew{binding:b.clone(),presence:presence.clone(),sequence}).await?;
                            if !matches!(decision,Decision::Present{presence:p,..} if p==presence){return Err("lost lease".into());}
                        }
                    }
                }
                let _ = net
                    .control(
                        &control,
                        Control::Close {
                            binding: b.clone(),
                            presence: presence.clone(),
                        },
                    )
                    .await;
                if let Some(link) = &side {
                    link.close().await;
                }
                net.close().await;
            }
            "call" if id == b.caller => {
                #[derive(Deserialize)]
                #[serde(deny_unknown_fields)]
                struct Request {
                    operation: Operation,
                    payload: String,
                }
                let mut data = Vec::new();
                std::io::stdin().take(24577).read_to_end(&mut data)?;
                if data.len() > 24576 {
                    return Err("oversized request".into());
                }
                let req: Request = serde_json::from_slice(&data)?;
                let net = Network::relay_only(key.clone(), Role::Caller, relay).await?;
                let result = if let Some((bind, candidate)) = direct {
                    let addr = candidate.parse::<SocketAddrV4>()?;
                    let dest = Destination::direct(&b.node, addr)?;
                    let data = Network::private_direct(key, Role::Caller, bind, *addr.ip()).await?;
                    let response = net
                        .request_over(&data, &control, &dest, &b, req.operation, req.payload)
                        .await;
                    data.close().await;
                    response
                } else {
                    let dest = Destination::relayed(&b.node, relay)?;
                    net.request(&control, &dest, &b, req.operation, req.payload)
                        .await
                };
                net.close().await;
                println!("{}", result?);
            }
            _ => return Err("wrong endpoint or role".into()),
        }
        Ok(())
    }
}
#[cfg(unix)]
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    pilot::run().await
}
#[cfg(not(unix))]
fn main() -> Result<(), &'static str> {
    Err("requires a Unix host")
}
