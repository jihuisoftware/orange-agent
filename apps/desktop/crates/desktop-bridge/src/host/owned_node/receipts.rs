//! The initial local row is a reservation, not an execution outcome.
//! Only a verified response can report terminal unknown. Reads never dispatch.
use super::*;

pub(super) fn begin(
    db: &Connection,
    peer: &str,
    id: &str,
    action: Action,
) -> Result<(String, i64)> {
    let (approval, rev, phase): (String, i64, String) = db
        .query_row(
            "SELECT approval,revision,phase FROM owned_tasks WHERE peer=? AND id=?",
            params![peer, id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(changed)?;
    let next = match action {
        Action::Read => return Ok((approval, rev)),
        Action::Cancel if matches!(phase.as_str(), "running" | "waiting_gpu") => "cancel_pending",
        Action::Delete
            if matches!(
                phase.as_str(),
                "completed" | "failed" | "cancelled" | "expired" | "delete_pending"
            ) || (phase == "unknown" && rev > 0) =>
        {
            "delete_pending"
        }
        _ => return Err(changed()),
    };
    let number = rev.checked_add(1).ok_or_else(changed)?;
    let count = db
        .execute(
            "UPDATE owned_tasks SET phase=?,revision=?
        WHERE id=? AND peer=? AND approval=? AND revision=? AND phase=?",
            params![next, number, id, peer, approval, rev, phase],
        )
        .map_err(storage)?;
    if count != 1 {
        return Err(changed());
    }
    Ok((approval, number))
}

pub(super) fn commit(
    db: &Connection,
    device: &OwnedDevice,
    id: String,
    proof: String,
    revision: i64,
    r: Receipt,
) -> Result<OwnedTask> {
    if r.device != device.device
        || r.peer != device.peer
        || id != r.id
        || proof != r.approval
        || (r.phase == Phase::WaitingGpu && device.backend != "nvidia-llama.cpp")
        || (r.phase == Phase::Completed) != r.result.is_some()
        || r.result
            .as_ref()
            .is_some_and(|t| t.trim().is_empty() || t.len() > 32768 || t.contains('\0'))
    {
        return Err(invalid());
    }
    if r.result.is_some() && r.expires <= now()? {
        return Err(changed());
    }
    let incoming = serde_json::to_value(r.phase).map_err(storage)?;
    let name = incoming.as_str().ok_or_else(invalid)?;
    // A lost DELETE acknowledgement must not make a later GET disclose
    // content. Another DELETE needs a fresh explicit decision by the user.
    let phase: String = db
        .query_row(
            "UPDATE owned_tasks SET phase=CASE
             WHEN phase='delete_pending' AND ?1!='deleted' THEN 'delete_pending' ELSE ?1 END,
             revision=revision+1
         WHERE id=?2 AND peer=?3 AND approval=?4 AND revision=?5
           AND phase IN ('unconfirmed','waiting_gpu','running','cancel_pending','cancelling','delete_pending',
                         'unknown','completed','failed','cancelled','expired','deleted')
           AND (phase NOT IN ('deleted','cancelled','expired','failed') OR ?1=phase OR ?1='deleted')
           AND (phase!='running' OR ?1!='waiting_gpu')
           AND (phase!='completed' OR ?1 IN ('completed','expired','deleted'))
           AND (phase!='unknown' OR revision=0 OR ?1 IN ('unknown','deleted'))
           AND (phase!='cancelling' OR ?1 IN ('cancelling','cancelled','unknown','deleted'))
           AND EXISTS(SELECT 1 FROM owned_peers WHERE peer=?3 AND state='ready'
             AND device=?6 AND endpoint=?7 AND backend=?8 AND model_sha256=?9)
         RETURNING phase",
            params![
                name,
                id,
                r.peer,
                proof,
                revision,
                device.device,
                device.endpoint,
                device.backend,
                device.model_sha256
            ],
            |row| row.get(0),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(changed)?;
    let pending = phase == "delete_pending";
    Ok(OwnedTask {
        pool_model: None,
        id,
        peer: r.peer,
        approval: proof,
        phase,
        result: if pending { None } else { r.result },
        expires_unix: if pending {
            None
        } else {
            Some(r.expires.to_string())
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture(state: &str, revision: i64) -> Connection {
        let c = Connection::open_in_memory().expect("open test database");
        c.execute_batch("CREATE TABLE owned_tasks(id TEXT PRIMARY KEY,peer TEXT,approval TEXT,phase TEXT,revision INTEGER);
          CREATE TABLE owned_peers(peer TEXT PRIMARY KEY,state TEXT,device TEXT,endpoint TEXT,backend TEXT,model_sha256 TEXT);
          INSERT INTO owned_peers VALUES('peer','ready','node','endpoint','cpu-llama.cpp','model');").expect("initialize test schema");
        c.execute(
            "INSERT INTO owned_tasks VALUES('job','peer','grant',?,?)",
            params![state, revision],
        )
        .expect("apply fixture change");
        c
    }
    fn save(c: &Connection, revision: i64, phase: Phase) -> Result<OwnedTask> {
        save_backend(c, revision, phase, cpu_backend())
    }
    fn save_backend(
        c: &Connection,
        revision: i64,
        phase: Phase,
        backend: String,
    ) -> Result<OwnedTask> {
        let device = OwnedDevice {
            device: "node".into(),
            peer: "peer".into(),
            endpoint: "endpoint".into(),
            state: "ready".into(),
            backend,
            model_sha256: "model".into(),
        };
        let result = (phase == Phase::Completed).then(|| "unpublished".to_string());
        let r = Receipt {
            id: "job".into(),
            peer: "peer".into(),
            device: "node".into(),
            approval: "grant".into(),
            phase,
            result,
            partial: None,
            expires: i64::MAX,
        };
        commit(c, &device, "job".into(), "grant".into(), revision, r)
    }

    #[test]
    fn waiting_is_gpu_only_cancellable_and_cannot_replace_started_work() {
        let c = fixture("unconfirmed", 0);
        assert!(save(&c, 0, Phase::WaitingGpu).is_err());
        c.execute("UPDATE owned_peers SET backend='nvidia-llama.cpp'", [])
            .unwrap();
        let gpu = |revision, phase| save_backend(&c, revision, phase, "nvidia-llama.cpp".into());
        assert_eq!(gpu(0, Phase::WaitingGpu).unwrap().phase, "waiting_gpu");
        assert!(begin(&c, "peer", "job", Action::Delete).is_err());
        let (_, rev) = begin(&c, "peer", "job", Action::Cancel).unwrap();
        assert!(gpu(1, Phase::Running).is_err());
        assert_eq!(gpu(rev, Phase::Cancelled).unwrap().phase, "cancelled");
        assert!(gpu(rev + 1, Phase::WaitingGpu).is_err());
        let running = fixture("running", 2);
        running
            .execute("UPDATE owned_peers SET backend='nvidia-llama.cpp'", [])
            .unwrap();
        assert!(save_backend(&running, 2, Phase::WaitingGpu, "nvidia-llama.cpp".into()).is_err());
    }

    #[test]
    fn missing_acknowledgement_is_query_only() {
        for initial in ["unconfirmed", "unknown"] {
            let c = fixture(initial, 0);
            for command in [Action::Cancel, Action::Delete] {
                assert!(begin(&c, "peer", "job", command).is_err());
            }
            let (_, rev) = begin(&c, "peer", "job", Action::Read).expect("start operation");
            assert_eq!(rev, 0);
            assert_eq!(
                save(&c, rev, Phase::Running)
                    .expect("persist receipt")
                    .phase,
                "running"
            );
            assert_eq!(
                save(&c, 1, Phase::Completed)
                    .expect("persist receipt")
                    .result
                    .as_deref(),
                Some("unpublished")
            );
        }
    }

    #[test]
    fn confirmed_unknown_can_only_stay_unknown_or_be_deleted() {
        let c = fixture("running", 1);
        let unknown = save(&c, 1, Phase::Unknown).expect("persist receipt");
        assert!(unknown.result.is_none());
        assert!(save(&c, 2, Phase::Completed).is_err());
        assert!(save(&c, 2, Phase::Running).is_err());
        assert_eq!(
            save(&c, 2, Phase::Unknown).expect("persist receipt").phase,
            "unknown"
        );
        let (_, rev) = begin(&c, "peer", "job", Action::Delete).expect("start operation");
        assert_eq!(
            save(&c, rev, Phase::Deleted)
                .expect("persist receipt")
                .phase,
            "deleted"
        );
        assert!(save(&c, rev + 1, Phase::Completed).is_err());
    }

    #[test]
    fn late_completion_never_reopens_a_pending_delete() {
        let c = fixture("completed", 7);
        let (_, before) = begin(&c, "peer", "job", Action::Read).expect("start operation");
        let (_, del) = begin(&c, "peer", "job", Action::Delete).expect("start operation");
        assert!(save(&c, before, Phase::Completed).is_err());
        let (_, check) = begin(&c, "peer", "job", Action::Read).expect("start operation");
        assert_eq!(check, del);
        let hidden = save(&c, check, Phase::Completed).expect("persist receipt");
        assert_eq!(hidden.phase, "delete_pending");
        assert!(hidden.result.is_none() && hidden.expires_unix.is_none());
        let (_, retry) = begin(&c, "peer", "job", Action::Delete).expect("start operation");
        assert!(save(&c, check, Phase::Deleted).is_err());
        assert_eq!(
            save(&c, retry, Phase::Deleted)
                .expect("persist receipt")
                .phase,
            "deleted"
        );
        assert!(begin(&c, "peer", "job", Action::Delete).is_err());
    }

    #[test]
    fn receipt_requires_original_authority_and_known_phase() {
        for update in [
            "UPDATE owned_peers SET state='revoked'",
            "UPDATE owned_peers SET endpoint='changed'",
            "UPDATE owned_tasks SET approval='some-other-grant'",
            "UPDATE owned_tasks SET phase='unexpected'",
        ] {
            let c = fixture("running", 1);
            c.execute_batch(update).expect("initialize test schema");
            let before = c.total_changes();
            assert!(save(&c, 1, Phase::Completed).is_err());
            assert_eq!(before, c.total_changes());
        }
    }
}
