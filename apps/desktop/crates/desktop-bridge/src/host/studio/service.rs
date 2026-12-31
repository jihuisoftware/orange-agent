//! A desktop remembers a reference to a daemon job, never its socket path,
//! approval ticket, request, or response. The daemon remains the executor.
use super::*;
#[cfg(unix)]
use orange_agent_host::ipc::{self, Command};
use orange_agent_host::journal::fingerprint;
use sha2::{Digest, Sha256};

pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch("CREATE TABLE IF NOT EXISTS studio_service_links_v1(
        tag TEXT PRIMARY KEY, scope TEXT NOT NULL,
        session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
        input_key TEXT NOT NULL, phase TEXT NOT NULL, device INTEGER NOT NULL,
        codex INTEGER NOT NULL, output_limit INTEGER NOT NULL CHECK(output_limit IN (64,128,256,512)),
        UNIQUE(session,input_key));
        CREATE INDEX IF NOT EXISTS service_by_scope_v1 ON studio_service_links_v1(scope);
        CREATE TABLE IF NOT EXISTS studio_mission_checks_v1(
            tag TEXT PRIMARY KEY REFERENCES studio_service_links_v1(tag) ON DELETE CASCADE,
            objective_hash TEXT NOT NULL, versions TEXT NOT NULL
        ) WITHOUT ROWID;")
        .map_err(storage)
}

fn input_key(room: &StudioSession, text: &str) -> String {
    fingerprint(&[
        "studio-service-turn-v1",
        &room.head.id,
        &room.head.turn_count.to_string(),
        text.trim(),
    ])
}

fn tag(fields: &[&str]) -> Result<String> {
    let body = serde_json::to_vec(fields).map_err(storage)?;
    Ok(hex::encode(Sha256::digest(body)))
}

fn job_tag(profile: &str, job: &str) -> Result<String> {
    tag(&["service", profile, job])
}

// Mission phases use a separate namespace on the existing service link.
// Store no raw daemon identifier. A matching UUID in the single-turn queue
// must never address a delegated mission.
fn mission_tag(profile: &str, id: &str) -> Result<String> {
    tag(&["studio-mission-v1", profile, id])
}

fn required() -> BridgeError {
    failure("STUDIO_SERVICE_PENDING")
}
fn denied() -> BridgeError {
    failure("STUDIO_SERVICE_DENIED")
}

pub(super) fn ensure_free(c: &Connection, room: &StudioSession, text: &str) -> Result<()> {
    let busy: bool = c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM studio_service_links_v1
        WHERE session=? AND input_key=? AND phase NOT IN ('done','failed','cancelled','mission:accepted','mission:cancelled','mission:expired','mission:deleted'))",
            params![room.head.id, input_key(room, text)],
            |r| r.get(0),
        )
        .map_err(storage)?;
    if busy {
        return Err(required());
    }
    Ok(())
}

fn session(
    h: &Host,
    c: &Connection,
    project: &str,
    revision: &str,
    sid: &str,
) -> Result<StudioSession> {
    let room = load(h, c, sid)?;
    if room.head.project_id != project
        || room.head.archived
        || !c
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM studio_projects_v1 WHERE id=? AND revision=?)",
                params![project, revision],
                |r| r.get::<_, bool>(0),
            )
            .map_err(storage)?
    {
        return Err(changed());
    }
    Ok(room)
}

pub(crate) async fn list(
    handle: String,
    project: String,
    revision: String,
    sid: String,
) -> Result<Vec<StudioServiceLink>> {
    local(handle,move|h,c|{
        let room=session(h,c,&project,&revision,&sid)?;
        let current=input_key(&room,&room.draft);
        let mut q=c.prepare("SELECT tag,scope,phase,device,codex,output_limit,input_key=?1
            FROM studio_service_links_v1 WHERE session=?2
            ORDER BY input_key=?1 DESC, phase IN ('unknown','unconfirmed','review','mission:uncertain','mission:unconfirmed','mission:review') DESC,rowid DESC").map_err(storage)?;
        let rows=q.query_map(params![current,sid],|r|Ok(StudioServiceLink{
            tag:r.get(0)?,scope:r.get(1)?,session_id:sid.clone(),phase:r.get(2)?,
            device:r.get(3)?,codex:r.get(4)?,output_limit:r.get(5)?,same_input:r.get(6)?,
        })).map_err(storage)?.collect::<rusqlite::Result<Vec<_>>>().map_err(storage)?;
        access(h,c,&project)?;
        Ok(rows)
    }).await
}

#[cfg(unix)]
pub(in crate::host) struct Offer {
    source: StudioServiceSource,
    scope: String,
    instance: String,
    ticket_hash: String,
    mission: bool,
    job: String,
    limit: u32,
    device: bool,
    codex: bool,
    expires: std::time::Instant,
}

// The desktop and the daemon independently validate the selected text.
// Rebuild the handoff locally instead of trusting Flutter-supplied excerpts.
#[cfg(unix)]
fn inspect(
    h: &Host,
    c: &Connection,
    src: &StudioServiceSource,
    limit: u32,
) -> Result<(String, String)> {
    let o = &src.origin;
    let room = session(h, c, &o.project_id, &o.project_revision, &o.session_id)?;
    if room.head.revision != o.session_revision
        || room.head.unconfirmed
        || room.draft.trim().is_empty()
        || orange_agent_host::journal::active(c, &o.session_id)
            .map_err(storage)?
            .is_some()
    {
        return Err(changed());
    }
    tasks::before_background(c, &room)?;
    let key = input_key(&room, &room.draft);
    if c.query_row(
        "SELECT EXISTS(SELECT 1 FROM studio_service_links_v1 WHERE session=? AND input_key=?)",
        params![o.session_id, key],
        |r| r.get::<_, bool>(0),
    )
    .map_err(storage)?
    {
        return Err(required());
    }
    let selection = StudioContext {
        ordinals: src.ordinals.clone(),
        protocol: crate::host::gateway::CHAT.into(),
        output_limit: limit,
    };
    device::check_selected(&room.draft, &room.turns, &selection)?;
    for ordinal in &selection.ordinals {
        let turn = ordinal
            .checked_sub(1)
            .and_then(|n| room.turns.get(n as usize))
            .ok_or_else(invalid)?;
        if !turn.usage.as_ref().is_some_and(|u| {
            matches!(
                u.selection.protocol.as_str(),
                "chat_completions" | "responses"
            )
        }) {
            return Err(failure("TEXT_LOCAL_ONLY"));
        }
    }
    let text = device::queued_text(&room, &selection)?;
    crate::host::gateway::allow_outbound(&text)?;
    Ok((key, text))
}

#[cfg(unix)]
fn reserve(h: &Host, c: &Connection, offer: &Offer, profile: &str) -> Result<String> {
    let (input, _) = inspect(h, c, &offer.source, offer.limit)?;
    let (id, phase) = if offer.mission {
        if !offer.source.ordinals.is_empty() || offer.codex || offer.limit != 256 {
            return Err(denied());
        }
        (mission_tag(profile, &offer.job)?, "mission:unconfirmed")
    } else {
        (job_tag(profile, &offer.job)?, "unconfirmed")
    };
    if offer.expires <= std::time::Instant::now() {
        return Err(denied());
    }
    let inserted = c
        .execute(
            "INSERT OR IGNORE INTO studio_service_links_v1
        (tag,scope,session,input_key,phase,device,codex,output_limit)
        VALUES(?,?,?,?,?,?,?,?)",
            params![
                id,
                offer.scope,
                offer.source.origin.session_id,
                input,
                phase,
                offer.device,
                offer.codex,
                offer.limit
            ],
        )
        .map_err(storage)?;
    if inserted != 1 {
        return Err(required());
    }
    Ok(id)
}

// Responses are authorized observations, not a request to recover work.
// In particular an old long-poll cannot turn a terminal job into a queued one.
fn observe(c: &Connection, scope: &str, id: &str, row: &serde_json::Value) -> Result<()> {
    let text = row["phase"].as_str().ok_or_else(denied)?;
    let phase = match text {
        "paused" if row["issue"] == "APPROVAL_EXPIRED" => "review",
        "queued" | "running" | "stopping" | "paused" | "done" | "cancelled" | "failed"
        | "unknown" => text,
        _ => return Err(denied()),
    };
    let device = row["device"].as_bool().ok_or_else(denied)?;
    let codex = row["codex"].as_bool().ok_or_else(denied)?;
    let limit = row["limit"].as_i64().ok_or_else(denied)?;
    if !c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM studio_service_links_v1
         WHERE scope=? AND tag=? AND device=? AND codex=? AND output_limit=?)",
            params![scope, id, device, codex, limit],
            |r| r.get::<_, bool>(0),
        )
        .map_err(storage)?
    {
        return Err(denied());
    }
    c.execute(
        "UPDATE studio_service_links_v1 SET phase=?1 WHERE scope=?2 AND tag=?3
        AND phase<>?1
        AND phase NOT IN ('done','failed','cancelled','mission:accepted','mission:cancelled','mission:expired','mission:deleted')
        AND (phase!='unknown' OR ?1 IN ('done','failed','cancelled'))
        AND (phase NOT IN ('running','stopping') OR ?1 NOT IN ('queued','paused','review'))",
        params![phase, scope, id],
    )
    .map_err(storage)?;
    Ok(())
}

fn check_link(h: &Host, c: &Connection, scope: &str, id: &str) -> Result<()> {
    let project: String = c
        .query_row(
            "SELECT s.project FROM studio_service_links_v1 l
        JOIN studio_sessions_v1 s ON s.id=l.session WHERE l.scope=? AND l.tag=? AND s.archived=0",
            params![scope, id],
            |r| r.get(0),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(denied)?;
    access(h, c, &project)?;
    Ok(())
}

#[cfg(unix)]
mod client;
#[cfg(unix)]
pub(crate) use client::request;

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::{api::goals::GoalOrigin, host::HostRegistry};
    use std::time::{Duration, Instant};

    #[test]
    fn source_matches_exact_draft_and_replay_survives_reopen_without_the_ticket() {
        let root = tempfile::tempdir().unwrap();
        let profile = root.path().join("profile");
        let mut registry = HostRegistry::default();
        let handle = registry.initialize(&profile).unwrap().handle;
        let h = registry.current(&handle).unwrap();
        let mut c = db(&h.root).unwrap();
        let sid = insert(&c, "personal", "test").unwrap();
        c.execute(
            "UPDATE studio_sessions_v1 SET draft='one private question' WHERE id=?",
            [&sid],
        )
        .unwrap();
        let project_revision: String = c
            .query_row(
                "SELECT revision FROM studio_projects_v1 WHERE id='personal'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let room = read(&c, &sid).unwrap();
        let src = StudioServiceSource {
            origin: GoalOrigin {
                project_id: "personal".into(),
                project_revision,
                session_id: sid.clone(),
                session_revision: room.head.revision.clone(),
            },
            ordinals: vec![],
        };
        let profile = "/private/tmp/synthetic-agent-profile";
        let mut offer = Offer {
            source: src.clone(),
            job: key(),
            ticket_hash: "ephemeral".into(),
            mission: false,
            instance: key(),
            scope: tag(&["daemon-profile-v1", profile]).unwrap(),
            limit: 256,
            codex: false,
            device: true,
            expires: Instant::now() + Duration::from_secs(10),
        };
        offer.source.origin.session_revision = key();
        assert!(reserve(h, &c, &offer, profile).is_err());
        offer.source = src.clone();
        let tx = c.transaction().unwrap();
        let first = reserve(h, &tx, &offer, profile).unwrap();
        drop(tx);
        assert!(check_link(h, &c, &offer.scope, &first).is_err());
        let id = reserve(h, &c, &offer, profile).unwrap();
        assert_eq!(first, id);
        assert!(ensure_free(&c, &room, "one private question").is_err());
        assert!(ensure_free(&c, &room, "different").is_ok());
        drop(c);
        let c = db(&h.root).unwrap();
        assert!(check_link(h, &c, &offer.scope, &id).is_ok());
        assert!(check_link(h, &c, "another", &id).is_err());
        let pending = || super::super::recovery::tools(&c, "personal").unwrap();
        let rows = pending();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].kind, "service");
        assert_eq!(rows[0].state, "unconfirmed");
        assert_eq!(rows[0].id, id);
        assert_eq!(rows[0].head.as_ref().unwrap().id, sid);
        assert!(rows[0].pending_call.is_none());
        assert!(
            super::super::recovery::tools(&c, "other")
                .unwrap()
                .is_empty()
        );
        c.execute(
            "UPDATE studio_sessions_v1 SET archived=1 WHERE id=?",
            [&sid],
        )
        .unwrap();
        assert!(pending().is_empty());
        c.execute(
            "UPDATE studio_sessions_v1 SET archived=0 WHERE id=?",
            [&sid],
        )
        .unwrap();
        let stored: String = c
            .query_row(
                "SELECT tag||scope||session||input_key||phase FROM studio_service_links_v1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        for raw in [profile, &offer.job, &offer.ticket_hash, &room.draft] {
            assert!(!stored.contains(raw));
        }
        offer.job = key();
        assert_eq!(
            reserve(h, &c, &offer, profile).unwrap_err().code,
            "STUDIO_SERVICE_PENDING"
        );
        let update = |phase: &str| {
            observe(
                &c,
                &offer.scope,
                &id,
                &serde_json::json!({"phase":phase,"codex":false,"device":true,"limit":256}),
            )
            .unwrap()
        };
        let state = || {
            c.query_row("SELECT phase FROM studio_service_links_v1", [], |r| {
                r.get::<_, String>(0)
            })
            .unwrap()
        };
        update("unknown");
        update("queued");
        assert_eq!(state(), "unknown");
        assert_eq!(pending()[0].state, "unknown");
        update("done");
        update("running");
        assert_eq!(state(), "done");
        assert!(pending().is_empty());
        c.execute(
            "UPDATE studio_sessions_v1 SET revision='later' WHERE id=?",
            [&sid],
        )
        .unwrap();
        offer.source.origin.session_revision = "later".into();
        assert!(reserve(h, &c, &offer, profile).is_err());
        c.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [&sid])
            .unwrap();
        assert!(check_link(h, &c, &offer.scope, &id).is_err());
        assert_eq!(
            c.query_row("SELECT count(*) FROM studio_service_links_v1", [], |r| r
                .get::<_, i32>(0))
                .unwrap(),
            0
        );
    }
}
