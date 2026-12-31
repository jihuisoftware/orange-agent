//! Local editor checkpoints are revision-checked like turns, but cannot start inference.
use super::*;
use crate::{api::owned_node::OwnedDevice, host::owned_node};

fn lookup(c: &Connection, peer: &str, device: &str, sha: &str) -> Result<OwnedDevice> {
    // Read only public identity fields, never a credential. Missing/revoked devices
    // must keep the conversation blocked until the user explicitly selects a target.
    let mut target = c
        .query_row(
            "SELECT peer,device,endpoint,state,backend,model_sha256 FROM owned_peers
         WHERE peer=? AND device=? AND state='ready'",
            params![peer, device],
            owned_node::public,
        )
        .optional()
        .map_err(storage)?
        .unwrap_or_else(|| OwnedDevice {
            peer: peer.into(),
            device: device.into(),
            model_sha256: sha.into(),
            state: "unavailable".into(),
            endpoint: String::new(),
            backend: String::new(),
        });
    if target.model_sha256 != sha {
        // Extra studio models are checked against the authenticated catalog before every send.
        if !owned_node::valid_alternate(&target, sha) {
            return Err(invalid());
        }
        target.model_sha256 = sha.to_owned();
    }
    Ok(target)
}

pub(super) fn preferred(c: &Connection, project: &str) -> Result<Option<OwnedDevice>> {
    let row: Option<(String, String, String)> = c
        .query_row(
            "SELECT peer,device,model_sha FROM studio_preferred_device_v1 WHERE project=?",
            [project],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
        .map_err(storage)?;
    row.map(|(peer, device, sha)| lookup(c, &peer, &device, &sha))
        .transpose()
}

pub(super) fn seed_preferred(c: &Connection, project: &str, id: &str) -> Result<()> {
    c.execute(
        "INSERT INTO studio_editor_v1(session,peer,device,model_sha,local_profile,protocol,output_limit,recent_device)
         SELECT s.id,p.peer,p.device,p.model_sha,'current',?,0,0
         FROM studio_preferred_device_v1 p JOIN studio_sessions_v1 s ON p.project=s.project
         WHERE p.project=? AND s.id=? AND s.pending IS NULL AND s.draft='' AND s.archived=0
           AND NOT EXISTS(SELECT 1 FROM studio_turns_v1 WHERE session=s.id)",
        params![super::super::gateway::CHAT,project,id],
    ).map_err(storage)?;
    Ok(())
}

fn write_preferred(
    c: &Connection,
    project: &str,
    revision: &str,
    target: Option<&OwnedDevice>,
) -> Result<()> {
    if let Some(d) = target {
        let actual = lookup(c, &d.peer, &d.device, &d.model_sha256)?;
        if actual.state != "ready"
            || d.state != "ready"
            || actual.endpoint != d.endpoint
            || actual.backend != d.backend
        {
            return Err(failure("STUDIO_DEVICE_UNAVAILABLE"));
        }
    }
    ensure(
        c.execute(
            "UPDATE studio_projects_v1 SET revision=? WHERE id=? AND revision=?",
            params![key(), project, revision],
        )
        .map_err(storage)?,
    )?;
    if let Some(d) = target {
        c.execute(
            "INSERT OR REPLACE INTO studio_preferred_device_v1(project,peer,device,model_sha)
          VALUES(?,?,?,?)",
            params![project, d.peer, d.device, d.model_sha256],
        )
        .map_err(storage)?;
    } else {
        c.execute(
            "DELETE FROM studio_preferred_device_v1 WHERE project=?",
            [project],
        )
        .map_err(storage)?;
    }
    Ok(())
}

pub(crate) async fn set_preferred(
    handle: String,
    project: String,
    revision: String,
    device: Option<OwnedDevice>,
) -> Result<()> {
    local(handle, move |h, c| {
        access(h, c, &project)?;
        write_preferred(c, &project, &revision, device.as_ref())
    })
    .await
}

pub(super) fn read_defaults(c: &Connection, id: &str) -> Result<Option<StudioPreferences>> {
    let row = c
        .query_row(
            "SELECT peer,device,model_sha,local_profile,protocol,output_limit,recent_device
        FROM studio_editor_v1 WHERE session=?",
            [id],
            |r| {
                Ok((
                    r.get::<_, Option<String>>(0)?,
                    r.get::<_, Option<String>>(1)?,
                    r.get::<_, Option<String>>(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                ))
            },
        )
        .optional()
        .map_err(storage)?;
    let Some((peer, device, sha, local_profile, protocol, output_limit, recent_device)) = row
    else {
        return Ok(None);
    };
    let device = match (peer, device, sha) {
        (None, None, None) => None,
        (Some(p), Some(d), Some(m)) => Some(lookup(c, &p, &d, &m)?),
        _ => return Err(invalid()),
    };
    let prefs = StudioPreferences {
        device,
        local_profile,
        protocol,
        output_limit,
        recent_device,
    };
    validate(&prefs)?;
    Ok(Some(prefs))
}

fn validate(prefs: &StudioPreferences) -> Result<()> {
    // Zero is the saved automatic preference, never a dispatch limit.
    let external = super::super::gateway::external_model(&prefs.local_profile);
    if external {
        super::super::gateway::limits::check(prefs.output_limit)?;
    } else if prefs.output_limit != 0 {
        super::super::gateway::chat_budget(prefs.output_limit)?;
    }
    if external && prefs.device.is_some()
        || !external
            && !matches!(
                prefs.local_profile.as_str(),
                "general" | "coder" | "current"
            )
        || !matches!(
            prefs.protocol.as_str(),
            super::super::gateway::CHAT | super::super::gateway::RESPONSES
        )
        || (prefs.recent_device && prefs.device.is_none() && !external)
    {
        return Err(invalid());
    }
    Ok(())
}

pub(super) fn store(
    c: &Connection,
    room: &StudioSession,
    draft: &str,
    prefs: &StudioPreferences,
    local_model: Option<&str>,
) -> Result<()> {
    validate(prefs)?;
    queue::before_edit(c, &room.head.id, "draft")?;
    let cap = if super::super::gateway::external_model(&prefs.local_profile) {
        super::super::gateway::limits::CHAT_INPUT
    } else {
        3000
    };
    if room.head.archived || room.head.unconfirmed || draft.len() > cap || draft.contains('\0') {
        return Err(invalid());
    }
    let d = prefs.device.as_ref();
    if let Some(target) = d {
        let actual = lookup(c, &target.peer, &target.device, &target.model_sha256)?;
        if actual.state != "ready"
            || actual.backend != target.backend
            || actual.endpoint != target.endpoint
            || target.state != "ready"
        {
            return Err(failure("STUDIO_DEVICE_UNAVAILABLE"));
        }
    }
    let model = if d.is_none()
        && !super::super::gateway::external_model(&prefs.local_profile)
        && !draft.is_empty()
    {
        local_model
    } else {
        None
    };
    ensure(
        c.execute(
            "UPDATE studio_sessions_v1 SET revision=?,draft=?,model=COALESCE(model,?),updated=?
         WHERE id=? AND project=? AND revision=? AND archived=0 AND pending IS NULL",
            params![
                key(),
                draft,
                model,
                runs::now()?,
                room.head.id,
                room.head.project_id,
                room.head.revision
            ],
        )
        .map_err(storage)?,
    )?;
    c.execute(
        "INSERT OR REPLACE INTO studio_editor_v1
        (session,peer,device,model_sha,local_profile,protocol,output_limit,recent_device)
        VALUES(?,?,?,?,?,?,?,?)",
        params![
            room.head.id,
            d.map(|x| &x.peer),
            d.map(|x| &x.device),
            d.map(|x| &x.model_sha256),
            prefs.local_profile,
            prefs.protocol,
            prefs.output_limit,
            prefs.recent_device
        ],
    )
    .map_err(storage)?;
    touch(c, &room.head.project_id)
}

pub(crate) async fn checkpoint(
    handle: String,
    project: String,
    id: Option<String>,
    revision: Option<String>,
    draft: String,
    prefs: StudioPreferences,
) -> Result<StudioSession> {
    local(handle, move |h, c| {
        access(h, c, &project)?;
        super::super::resources::before_dispatch(c)?;
        let room = match (id, revision) {
            (None, None) if !draft.is_empty() => read(c, &insert(c, &project, "新会话")?)?,
            (Some(sid), Some(rev)) => {
                let current = load(h, c, &sid)?;
                if current.head.project_id != project || current.head.revision != rev {
                    return Err(changed());
                }
                current
            }
            _ => return Err(invalid()),
        };
        store(
            c,
            &room,
            &draft,
            &prefs,
            h.model.as_ref().map(|m| m.view.model_id.as_str()),
        )?;
        read(c, &room.head.id)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    fn prefs() -> StudioPreferences {
        StudioPreferences {
            device: None,
            local_profile: "general".into(),
            protocol: "responses".into(),
            output_limit: 128,
            recent_device: false,
        }
    }
    #[test]
    fn project_default_pins_pair_and_model_without_copying_consent() {
        let tmp = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        let c = db(tmp.path()).unwrap();
        c.execute_batch("CREATE TABLE owned_peers(peer TEXT,device TEXT,endpoint TEXT,state TEXT,backend TEXT,model_sha256 TEXT);
          INSERT INTO owned_peers VALUES('p','box','https://127.0.0.1:43138','ready','nvidia-llama.cpp','74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db');
          INSERT INTO studio_projects_v1(id,revision,title) VALUES('other','initial','other');").unwrap();
        let digest = "02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d";
        let gpu = lookup(&c, "p", "box", digest).unwrap();
        write_preferred(&c, "personal", "initial", Some(&gpu)).unwrap();
        assert!(write_preferred(&c, "personal", "initial", None).is_err());
        assert!(preferred(&c, "other").unwrap().is_none());
        let id = insert(&c, "personal", "empty").unwrap();
        seed_preferred(&c, "personal", &id).unwrap();
        drop(c);
        let c = db(tmp.path()).unwrap();
        let session = read(&c, &id).unwrap();
        let p = session.preferences.unwrap();
        assert_eq!(p.device.unwrap().model_sha256, digest);
        assert!(!p.recent_device && !session.head.unconfirmed && session.turns.is_empty());
        c.execute("UPDATE owned_peers SET state='revoked'", [])
            .unwrap();
        assert_eq!(
            preferred(&c, "personal").unwrap().unwrap().state,
            "unavailable"
        );
        assert!(write_preferred(&c, "other", "initial", Some(&gpu)).is_err());
        let rev: String = c
            .query_row(
                "SELECT revision FROM studio_projects_v1 WHERE id='personal'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        write_preferred(&c, "personal", &rev, None).unwrap();
        assert!(preferred(&c, "personal").unwrap().is_none());
        assert_eq!(
            read_defaults(&c, &id)
                .unwrap()
                .unwrap()
                .device
                .unwrap()
                .state,
            "unavailable"
        );
    }
    #[test]
    fn stale_and_pending_writes_fail_and_deleting_a_session_removes_its_preferences() {
        let tmp = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        let c = db(tmp.path()).unwrap();
        let id = insert(&c, "personal", "sample").unwrap();
        let previous = read(&c, &id).unwrap();
        store(&c, &previous, "local only", &prefs(), Some("model")).unwrap();
        assert!(store(&c, &previous, "stale", &prefs(), None).is_err());
        drop(c);
        let c = db(tmp.path()).unwrap();
        let saved = read(&c, &id).unwrap();
        assert_eq!(saved.draft, "local only");
        assert_eq!(saved.preferences.unwrap().output_limit, 128);
        assert_eq!(saved.model_id.as_deref(), Some("model"));
        c.execute(
            "UPDATE studio_sessions_v1 SET pending='in-flight' WHERE id=?",
            [&id],
        )
        .unwrap();
        assert!(store(&c, &read(&c, &id).unwrap(), "overwrite", &prefs(), None).is_err());
        c.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [&id])
            .unwrap();
        assert!(read_defaults(&c, &id).unwrap().is_none());
    }
    #[test]
    fn revoked_peer_does_not_fall_back_to_local_or_a_repaired_device() {
        let tmp = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        let c = db(tmp.path()).unwrap();
        c.execute_batch("CREATE TABLE owned_peers(peer TEXT,device TEXT,endpoint TEXT,state TEXT,backend TEXT,model_sha256 TEXT);
          INSERT INTO owned_peers VALUES('a','card','https://192.168.0.1:1','ready','nvidia-llama.cpp','74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db');").unwrap();
        let sha = "02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d".to_owned();
        let mut p = prefs();
        p.device = Some(lookup(&c, "a", "card", &sha).unwrap());
        p.recent_device = true;
        let id = insert(&c, "personal", "remote").unwrap();
        store(&c, &read(&c, &id).unwrap(), "draft", &p, Some("local")).unwrap();
        c.execute_batch("UPDATE owned_peers SET state='revoked';
            INSERT INTO owned_peers VALUES('b','card','https://192.168.0.1:1','ready','nvidia-llama.cpp','74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db');").unwrap();
        let room = read(&c, &id).unwrap();
        assert!(room.model_id.is_none());
        let device = room.preferences.as_ref().unwrap().device.as_ref().unwrap();
        assert_eq!(device.state, "unavailable");
        assert!(device.endpoint.is_empty());
        assert!(store(&c, &room, "overwrite", &p, None).is_err());
    }
}
