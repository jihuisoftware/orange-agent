//! Test-owned temporary host. The driver must supply its own loopback pairing offer.
use orange_desktop_bridge::api::{host::*, owned_node::*};
use std::{error::Error, fs, path::Path, time::Duration};
use tokio::time::sleep;

async fn open(path: &str) -> Result<String, BridgeError> {
    for _ in 0..100 {
        match initialize_host(path.into()) {
            Err(e) if e.code == "HOST_BUSY" => sleep(Duration::from_millis(25)).await,
            result => return result.map(|host| host.handle),
        }
    }
    initialize_host(path.into()).map(|host| host.handle)
}
#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn Error>> {
    let root = std::env::args()
        .nth(1)
        .ok_or("temporary directory required")?;
    let root = Path::new(&root).canonicalize()?;
    assert!(
        root.file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|s| s.starts_with("oa-own-"))
    );
    let state = root.join("client");
    let state = state.to_str().ok_or("invalid path")?;
    let offer = fs::read_to_string(root.join("pair.json"))?;
    let hello: serde_json::Value = serde_json::from_str(&offer)?;
    assert!(
        hello["endpoint"]
            .as_str()
            .is_some_and(|s| s.starts_with("https://127.0.0.1:"))
    );
    let handle = open(state).await?;
    let mut bad = hello.clone();
    bad["endpoint"] = "https://unreviewed.invalid:443".into();
    assert!(
        review_owned_model_pair(handle.clone(), bad.to_string())
            .await
            .is_err()
    );
    let proposal = review_owned_model_pair(handle.clone(), offer.clone()).await?;
    assert_eq!(proposal.device, hello["device"]);
    assert!(proposal.question.is_none());
    discard_owned_review(handle.clone(), proposal.review_id.clone()).await?;
    assert!(
        confirm_owned_action(handle.clone(), proposal.review_id, proposal.digest)
            .await
            .is_err()
    );
    assert!(list_owned_devices(handle.clone()).await?.is_empty());
    let proposal = review_owned_model_pair(handle.clone(), offer).await?;
    let peer = proposal.peer.clone();
    confirm_owned_action(handle.clone(), proposal.review_id, proposal.digest).await?;
    let info = inspect_owned_device(handle.clone(), peer.clone()).await?;
    assert_eq!(info.state, "ready");
    let denied = review_owned_text(handle.clone(), peer.clone(), "never send".into()).await?;
    assert!(
        confirm_owned_action(handle.clone(), denied.review_id, "0".repeat(64))
            .await
            .is_err()
    );
    assert!(
        list_owned_tasks(handle.clone(), peer.clone())
            .await?
            .is_empty()
    );
    let marker = format!(
        "ORANGE_{}",
        &uuid::Uuid::new_v4().simple().to_string()[..12]
    );
    let question = format!("Repeat this exact verification token without commentary: {marker}");
    let reviewed = review_owned_text(handle.clone(), peer.clone(), question.clone()).await?;
    assert_eq!(reviewed.question.as_ref(), Some(&question));
    let id = reviewed.review_id;
    confirm_owned_action(handle.clone(), id.clone(), reviewed.digest.clone()).await?;
    assert!(
        confirm_owned_action(handle.clone(), id.clone(), reviewed.digest.clone())
            .await
            .is_err()
    );
    close_host(handle)?;
    let handle = open(state).await?;
    let peers = list_owned_devices(handle.clone()).await?;
    assert_eq!(peers.len(), 1);
    assert_eq!(peers[0].peer, peer);
    let tasks = list_owned_tasks(handle.clone(), peer.clone()).await?;
    assert_eq!(tasks.len(), 1);
    assert_eq!(tasks[0].id, id);
    assert!(tasks[0].result.is_none());
    let answer = tokio::time::timeout(Duration::from_secs(150), async {
        loop {
            let r = inspect_owned_task(handle.clone(), peer.clone(), id.clone()).await?;
            assert_eq!(r.approval, reviewed.digest);
            if r.phase != "running" {
                return Ok::<_, BridgeError>(r);
            }
            sleep(Duration::from_millis(250)).await;
        }
    })
    .await??;
    assert_eq!(answer.phase, "completed");
    assert!(
        answer
            .result
            .as_deref()
            .is_some_and(|s| s.contains(&marker))
    );
    let erased = forget_owned_task(handle.clone(), peer.clone(), id.clone()).await?;
    assert_eq!(erased.phase, "deleted");
    assert!(erased.result.is_none());
    let pending = review_owned_text(
        handle.clone(),
        peer.clone(),
        "not authorized after revocation".into(),
    )
    .await?;
    revoke_owned_device(handle.clone(), peer.clone()).await?;
    assert!(
        confirm_owned_action(handle.clone(), pending.review_id, pending.digest)
            .await
            .is_err()
    );
    assert!(inspect_owned_task(handle.clone(), peer, id).await.is_err());
    assert!(list_owned_devices(handle.clone()).await?.is_empty());
    close_host(handle)?;
    println!(
        "{}",
        serde_json::json!({"passed":true,"reopened":true,"verified_text":true,"one_use":true,"revoked":true,"untrusted_endpoint_rejected":true})
    );
    Ok(())
}
