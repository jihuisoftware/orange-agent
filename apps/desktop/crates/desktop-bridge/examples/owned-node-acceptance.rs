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
    let availability = inspect_owned_readiness(handle.clone(), peer.clone()).await?;
    assert_eq!(availability.state, "idle");
    assert_eq!(availability.peer, peer);
    assert!(availability.expires_unix.is_none());
    let pool = std::env::args().nth(2).as_deref() == Some("--gpu-pool");
    if pool {
        assert_eq!(info.backend, "nvidia-llama.cpp");
        assert_eq!(availability.minimum_mib, Some(2048));
        assert!(
            availability
                .free_mib
                .is_some_and(|free| free >= 2048 && Some(free) <= availability.total_mib)
        );
    }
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
    let reviewed = if pool {
        let member = owned_pool_members(handle.clone())
            .await?
            .pop()
            .ok_or("member")?;
        assert_eq!(member.device.peer, peer);
        configure_pool_member(
            handle.clone(),
            peer.clone(),
            member.revision,
            true,
            "test".into(),
        )
        .await?;
        let item = probe_owned_pool(handle.clone())
            .await?
            .pop()
            .ok_or("capacity")?;
        assert_eq!(item.peer, peer);
        assert_eq!(item.state, "idle");
        assert_eq!(item.minimum_mib, availability.minimum_mib);
        assert!(item.expires_unix.is_some());
        assert_eq!(item.model_sha256, info.model_sha256);
        review_pool_profile(
            handle.clone(),
            peer.clone(),
            item.observation,
            item.model_sha256,
            question.clone(),
            256,
            None,
        )
        .await?
    } else {
        review_owned_text(handle.clone(), peer.clone(), question.clone()).await?
    };
    assert_eq!(reviewed.model_sha256, info.model_sha256);
    assert_eq!(reviewed.question.as_ref(), Some(&question));
    let id = reviewed.review_id;
    if pool {
        confirm_pool_task(handle.clone(), id.clone(), reviewed.digest.clone()).await?;
        assert!(
            confirm_pool_task(handle.clone(), id.clone(), reviewed.digest.clone())
                .await
                .is_err()
        );
    } else {
        confirm_owned_action(handle.clone(), id.clone(), reviewed.digest.clone()).await?;
        assert!(
            confirm_owned_action(handle.clone(), id.clone(), reviewed.digest.clone())
                .await
                .is_err()
        );
    }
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
        serde_json::json!({"gpu_pool":pool,"free_mib":availability.free_mib,"minimum_mib":availability.minimum_mib,"total_mib":availability.total_mib,"model":info.model_sha256,"passed":true,"reopened":true,"verified_text":true,"one_use":true,"revoked":true,"untrusted_endpoint_rejected":true})
    );
    Ok(())
}
