//! Identity verification is an explicit GET to one already paired, pinned peer.
//! Submission errors retain their original "outcome unknown" semantics.
use super::*;

fn transport_failure(error: reqwest::Error) -> BridgeError {
    failure(if error.is_timeout() {
        "OWNED_CHECK_TIMEOUT"
    } else if error.is_connect() {
        "OWNED_CHECK_CONNECT"
    } else {
        "OWNED_CHECK_INTERRUPTED"
    })
}

fn check_status(status: u16) -> Result<()> {
    Err(failure(match status {
        200 => return Ok(()),
        403 => "OWNED_DENIED",
        404 | 405 => "OWNED_CHECK_PROTOCOL",
        429 | 503 => "OWNED_CHECK_BUSY",
        409 => "OWNED_CHANGED",
        _ => "OWNED_CHECK_SERVICE",
    }))
}

pub(super) async fn inspect(handle: &str, a: &Access) -> Result<Device> {
    if let Some(link) = &a.network {
        return link.rpc(handle, Operation::Describe, String::new()).await;
    }
    let response = a
        .request(Method::GET, "device")?
        .send()
        .await
        .map_err(transport_failure)?;
    check_status(response.status().as_u16())?;
    response_body(response, transport_failure)
        .await
        .map_err(|e| {
            if e.code == "OWNED_INVALID" {
                failure("OWNED_CHECK_PROTOCOL")
            } else {
                e
            }
        })
}

pub(super) fn finish(db: &Connection, a: &Access, remote: &Device) -> Result<OwnedDevice> {
    if !network::same(a, &access(db, &a.view.peer)?) {
        return Err(changed());
    }
    a.verify(remote).map_err(|_| {
        failure(
            if remote.peer != a.view.peer || remote.device != a.view.device {
                "OWNED_CHECK_IDENTITY"
            } else if remote.protocol != PROTOCOL {
                "OWNED_CHECK_PROTOCOL"
            } else {
                "OWNED_CHECK_MODEL"
            },
        )
    })?;
    let next = match a.view.state.as_str() {
        "ready" | "pairing" => "ready",
        "revoking" | "revoke_required" => "revoke_required",
        _ => return Err(changed()),
    };
    // The host actor serializes this finalization. No stale verification can
    // re-enable a revoked device, replace a newer binding or clear a revocation.
    let updated = db
        .execute(
            "UPDATE owned_peers SET state=?1
         WHERE peer=?2 AND state=?3 AND endpoint=?4 AND device=?5
           AND backend=?6 AND cert=?7 AND secret=?8 AND model_sha256=?9",
            params![
                next,
                a.view.peer,
                a.view.state,
                a.view.endpoint,
                a.view.device,
                a.view.backend,
                a.cert,
                a.key,
                a.view.model_sha256
            ],
        )
        .map_err(storage)?;
    if updated != 1 {
        return Err(changed());
    }
    Ok(access(db, &a.view.peer)?.view)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paired_gpu_ignores_a_different_allowlisted_model() {
        let (db, _, mut remote) = setup("pairing");
        db.execute(
            "UPDATE owned_peers SET backend='nvidia-llama.cpp',model_sha256=?1",
            [QWEN3_14B],
        )
        .expect("set expected");
        let access = access(&db, "test").expect("access");
        remote.backend = "nvidia-llama.cpp".into();
        remote.model_sha256 = QWEN35_9B.into();
        assert_eq!(
            finish(&db, &access, &remote).expect_err("wrong model").code,
            "OWNED_CHECK_MODEL"
        );
        remote.model_sha256 = QWEN3_14B.into();
        assert_eq!(
            finish(&db, &access, &remote)
                .expect("same device and model")
                .model_sha256,
            QWEN3_14B
        );
    }
    fn setup(state: &str) -> (Connection, Access, Device) {
        let db = Connection::open_in_memory().expect("open test database");
        network::install(&db).expect("network tables");
        db.execute_batch(
            "CREATE TABLE owned_peers(peer TEXT PRIMARY KEY,state TEXT,endpoint TEXT,
            device TEXT,backend TEXT,cert TEXT,secret TEXT,model_sha256 TEXT);",
        )
        .expect("initialize test schema");
        db.execute(
            "INSERT INTO owned_peers VALUES('test',?,'https://127.0.0.1:1','device',
                    'cpu-llama.cpp','cert','secret',?)",
            [state, MODEL],
        )
        .expect("apply fixture change");
        let a = access(&db, "test").expect("load paired device");
        let remote = Device {
            protocol: PROTOCOL.into(),
            device: a.view.device.clone(),
            peer: "test".into(),
            model_sha256: MODEL.into(),
            backend: cpu_backend(),
            context: 4096,
        };
        (db, a, remote)
    }

    #[test]
    fn checks_cannot_turn_a_pending_revocation_into_ready() {
        for (state, next) in [
            ("ready", "ready"),
            ("pairing", "ready"),
            ("revoking", "revoke_required"),
            ("revoke_required", "revoke_required"),
        ] {
            let (db, a, info) = setup(state);
            assert_eq!(
                finish(&db, &a, &info)
                    .expect("finish approved operation")
                    .state,
                next
            );
        }
    }

    #[test]
    fn late_identity_result_is_bound_to_the_original_authorization() {
        for update in [
            "state='revoking'",
            "state='revoked',secret=''",
            "secret='new'",
            "cert='different'",
            "device='new'",
            "backend='nvidia-llama.cpp'",
            "model_sha256='other'",
            "endpoint='https://127.0.0.1:2'",
        ] {
            let (db, a, info) = setup("pairing");
            db.execute_batch(&format!("UPDATE owned_peers SET {update}"))
                .expect("initialize test schema");
            let previous = db.total_changes();
            assert_eq!(
                finish(&db, &a, &info)
                    .expect_err("reject mismatched device reply")
                    .code,
                "OWNED_CHANGED"
            );
            assert_eq!(db.total_changes(), previous);
        }
    }

    #[test]
    fn incompatible_response_does_not_authorize_pairing() {
        let (db, a, info) = setup("pairing");
        for (field, reason) in [
            ("device", "OWNED_CHECK_IDENTITY"),
            ("peer", "OWNED_CHECK_IDENTITY"),
            ("protocol", "OWNED_CHECK_PROTOCOL"),
            ("backend", "OWNED_CHECK_MODEL"),
            ("model_sha256", "OWNED_CHECK_MODEL"),
            ("context", "OWNED_CHECK_MODEL"),
        ] {
            let mut wrong = serde_json::to_value(&info).expect("encode test data");
            wrong[field] = if field == "context" {
                serde_json::json!(1)
            } else {
                serde_json::json!("unexpected")
            };
            let err = finish(
                &db,
                &a,
                &serde_json::from_value(wrong).expect("decode test data"),
            )
            .expect_err("reject mismatched device reply");
            assert_eq!(err.code, reason);
            assert_eq!(
                access(&db, "test").expect("load paired device").view.state,
                "pairing"
            );
        }
    }

    #[test]
    fn only_explicit_denial_can_retire_credentials() {
        for status in 100..600 {
            match status {
                200 => check_status(status).expect("validate status"),
                403 => assert_eq!(
                    check_status(status)
                        .expect_err("reject mismatched device reply")
                        .code,
                    "OWNED_DENIED"
                ),
                _ => assert_ne!(
                    check_status(status)
                        .expect_err("reject mismatched device reply")
                        .code,
                    "OWNED_DENIED"
                ),
            }
        }
    }
}
