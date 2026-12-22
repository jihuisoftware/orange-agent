use network_relay::Relay;
use std::time::Duration;

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let [port, seconds, coordinator, caller, node]: [String; 5] = std::env::args()
        .skip(1)
        .collect::<Vec<_>>()
        .try_into()
        .map_err(|_| "usage: network-relay PORT SECONDS COORDINATOR_ID CALLER_ID NODE_ID")?;
    let relay = Relay::start(
        port.parse()?,
        [coordinator, caller, node],
        Duration::from_secs(seconds.parse()?),
    )
    .await?;
    println!("{}", relay.url());
    relay.wait().await?;
    Ok(())
}
