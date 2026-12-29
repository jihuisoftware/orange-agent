//! Read-only directory for the Studio picker. The chosen peer and model are
//! pinned when the user selects a result. Sending still has its own preflight.
use super::*;
use crate::api::studio::StudioModelOption as Entry;

/// The worker can impose a higher floor. Never turn a negative readiness
/// observation into an idle one by applying this lower bound.
fn gpu_floor_mib(sha: &str) -> Option<u32> {
    match sha {
        MODEL => Some(1024),
        QWEN35_9B => Some(10500),
        QWEN3_14B => Some(13500),
        _ => None,
    }
}

fn local_entry(h: &Host, id: &str) -> Result<Entry> {
    let model = h
        .model
        .as_ref()
        .filter(|m| m.view.model_id == id)
        .ok_or_else(changed)?;
    let identity = model.identity.as_ref().ok_or_else(changed)?;
    if identity.connection_id().map_err(|_| changed())? != id {
        return Err(changed());
    }
    Ok(Entry {
        path_label: None,
        network_review: None,
        free_mib: None,
        local_model_id: Some(id.into()),
        device: None,
        model_sha256: identity.model_sha256.clone(),
        context_tokens: model.view.context_tokens,
        availability: "idle".into(),
        latency_ms: None,
        recommended: false,
    })
}

pub(super) fn eligibility<'a>(d: &OwnedDevice, state: &'a str, free: Option<u32>) -> &'a str {
    if d.state != "ready" || !supported_model(&d.backend, &d.model_sha256) {
        return "invalid";
    }
    match (state, d.backend.as_str()) {
        ("idle", "nvidia-llama.cpp") => match (free, gpu_floor_mib(&d.model_sha256)) {
            (Some(value), Some(min)) if value >= min => "idle",
            (Some(_), Some(_)) => "memory_low",
            _ => "probe_unavailable",
        },
        ("owner_wait", backend) if backend != "nvidia-llama.cpp" => "invalid",
        _ => state,
    }
}

fn observed(d: OwnedDevice, state: &str, free: Option<u32>, latency: Option<u32>) -> Entry {
    let availability = eligibility(&d, state, free);
    Entry {
        path_label: None,
        network_review: None,
        free_mib: free,
        local_model_id: None,
        model_sha256: d.model_sha256.clone(),
        device: Some(d),
        context_tokens: 4096,
        availability: availability.into(),
        latency_ms: latency,
        recommended: false,
    }
}

async fn probe(handle: String, d: OwnedDevice) -> Vec<Entry> {
    let Ok(items) = studio_models(handle.clone(), d.peer.clone()).await else {
        return vec![observed(d, "unreachable", None, None)];
    };
    let reading = pool::readiness(handle, d.peer).await;
    items
        .into_iter()
        .map(|item| match &reading {
            Ok(r) if r.peer == item.peer => {
                observed(item, &r.state, r.free_mib, Some(r.latency_ms))
            }
            _ => observed(item, "unreachable", None, None),
        })
        .collect()
}

/// Prefer an idle local model to avoid external transfers. Otherwise choose an
/// eligible 9B device first, then other approved GPU and CPU options. Latency
/// breaks ties within a tier; it does not predict generation speed.
fn rank(entries: &mut [Entry]) {
    entries.sort_by_key(|e| {
        let tier = match e.device.as_ref() {
            None => 0,
            Some(d) if d.model_sha256 == QWEN35_9B => 1,
            Some(d) if d.backend == "nvidia-llama.cpp" => 2,
            Some(_) => 3,
        };
        (
            e.availability != "idle",
            tier,
            e.latency_ms,
            e.device.as_ref().map(|d| d.peer.clone()),
            e.model_sha256.clone(),
        )
    });
    for (i, e) in entries.iter_mut().enumerate() {
        e.recommended = i == 0 && e.availability == "idle";
    }
}

pub(crate) async fn options(
    handle: String,
    local_model_id: Option<String>,
    include_owned: bool,
) -> Result<Vec<Entry>> {
    let mut entries = vec![];
    if include_owned {
        let peers = devices(handle.clone()).await?;
        let mut probes = tokio::task::JoinSet::new();
        for peer in peers.into_iter().filter(|d| d.state == "ready") {
            if probes.len() >= 4 {
                entries.extend(
                    probes
                        .join_next()
                        .await
                        .ok_or_else(changed)?
                        .map_err(storage)?,
                );
            }
            probes.spawn(probe(handle.clone(), peer));
        }
        while let Some(result) = probes.join_next().await {
            entries.extend(result.map_err(storage)?);
        }
    }
    local(&handle, move |h| {
        if include_owned {
            let db = db(h)?;
            // A peer may be revoked or re-paired during a slower peer's probe.
            for e in &mut entries {
                let d = e.device.as_ref().ok_or_else(changed)?;
                let origin = access(&db, &d.peer)?.view;
                if origin.state != "ready"
                    || origin.device != d.device
                    || origin.endpoint != d.endpoint
                    || origin.backend != d.backend
                    || (origin.model_sha256 != d.model_sha256
                        && !valid_alternate(&origin, &d.model_sha256))
                {
                    return Err(changed());
                }
                match network::admission_path(&db, &d.peer) {
                    Ok((review, label)) => {
                        e.path_label = Some(label);
                        e.network_review = review;
                    }
                    Err(e1) if e1.code == "NETWORK_LINK_PENDING" => {
                        e.availability = "link_pending".into();
                        e.path_label = Some("网络授权待核对".into());
                    }
                    Err(error) => return Err(error),
                }
            }
        }
        if let Some(id) = local_model_id {
            entries.push(local_entry(h, &id)?);
        }
        rank(&mut entries);
        Ok(entries)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    fn gpu(peer: &str, free: u32) -> Entry {
        observed(
            OwnedDevice {
                peer: peer.into(),
                device: "d".into(),
                backend: "nvidia-llama.cpp".into(),
                state: "ready".into(),
                endpoint: "https://127.0.0.1:443".into(),
                model_sha256: QWEN35_9B.into(),
            },
            "idle",
            Some(free),
            Some(40),
        )
    }
    #[test]
    fn profile_floors_do_not_override_queue_or_driver_state() {
        let mut d = gpu("owner", 16003).device.unwrap();
        for (sha, minimum) in [(MODEL, 1024), (QWEN35_9B, 10500), (QWEN3_14B, 13500)] {
            d.model_sha256 = sha.to_owned();
            assert_eq!(eligibility(&d, "idle", Some(minimum)), "idle");
            assert_eq!(eligibility(&d, "idle", Some(minimum - 1)), "memory_low");
            assert_eq!(eligibility(&d, "idle", None), "probe_unavailable");
            for state in [
                "paused",
                "owner_wait",
                "busy",
                "scheduled",
                "quarantined",
                "memory_low",
                "unreachable",
            ] {
                assert_eq!(eligibility(&d, state, Some(16003)), state);
            }
        }
        d.backend = "cpu-llama.cpp".into();
        assert_eq!(eligibility(&d, "idle", Some(16003)), "invalid");
        d.model_sha256 = MODEL.into();
        assert_eq!(eligibility(&d, "idle", None), "idle");
        assert_eq!(eligibility(&d, "owner_wait", None), "invalid");
    }
    #[test]
    fn local_first_excludes_low_memory_and_has_stable_ties() {
        let mut entries = vec![gpu("c", 11000), gpu("b", 10500), gpu("a", 10499)];
        rank(&mut entries);
        assert_eq!(entries[0].device.as_ref().expect("gpu").peer, "b");
        assert_eq!(entries[2].availability, "memory_low");
        assert_eq!(entries[2].free_mib, Some(10499));
        assert_eq!(entries.iter().filter(|x| x.recommended).count(), 1);
        entries.push(Entry {
            path_label: None,
            network_review: None,
            free_mib: None,
            local_model_id: Some("local".into()),
            device: None,
            model_sha256: MODEL.into(),
            context_tokens: 4096,
            availability: "idle".into(),
            latency_ms: None,
            recommended: false,
        });
        rank(&mut entries);
        assert!(entries[0].device.is_none() && entries[0].recommended);
        assert_eq!(entries.iter().filter(|x| x.recommended).count(), 1);
        for e in &mut entries {
            e.availability = "busy".into();
        }
        rank(&mut entries);
        assert!(!entries.iter().any(|x| x.recommended));
    }
}
