//! Private SQLite state. Callers open the authenticated profile and keep the
//! transaction on its single owner thread; the queue never holds it across I/O.
use rusqlite::{Connection, OptionalExtension, params};
use sha2::{Digest, Sha256};

pub const LIFETIME: i64 = 900;
pub const CAPACITY: u32 = 32;
pub const PARALLEL: usize = 2;

pub fn install(c: &Connection) -> rusqlite::Result<()> {
    c.execute_batch("PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL;
    CREATE TABLE IF NOT EXISTS studio_projects_v1(
      id TEXT PRIMARY KEY,revision TEXT NOT NULL,title TEXT NOT NULL,pinned INTEGER NOT NULL DEFAULT 0,
      workspace TEXT,version TEXT,CHECK((workspace IS NULL)=(version IS NULL)));
    INSERT OR IGNORE INTO studio_projects_v1(id,revision,title) VALUES('personal','initial','个人会话');
    CREATE TABLE IF NOT EXISTS studio_preferred_device_v1(
      project TEXT PRIMARY KEY REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
      peer TEXT NOT NULL,device TEXT NOT NULL,model_sha TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS studio_sessions_v1(
      id TEXT PRIMARY KEY,project TEXT NOT NULL REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
      revision TEXT NOT NULL,title TEXT NOT NULL,pinned INTEGER NOT NULL DEFAULT 0,
      archived INTEGER NOT NULL DEFAULT 0,updated INTEGER NOT NULL,draft TEXT NOT NULL DEFAULT '',
      pending TEXT,model TEXT);
    CREATE INDEX IF NOT EXISTS studio_directory_v1 ON studio_sessions_v1(project,archived,pinned,updated);
    CREATE TABLE IF NOT EXISTS studio_editor_v1(
      session TEXT PRIMARY KEY REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      peer TEXT,device TEXT,model_sha TEXT,local_profile TEXT NOT NULL,protocol TEXT NOT NULL,
      output_limit INTEGER NOT NULL, recent_device INTEGER NOT NULL CHECK(recent_device IN (0,1)),
      CHECK((peer IS NULL)=(model_sha IS NULL) AND (peer IS NULL)=(device IS NULL)));
    CREATE TABLE IF NOT EXISTS studio_turns_v1(
      session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      ordinal INTEGER NOT NULL,question TEXT NOT NULL,answer TEXT NOT NULL,
      PRIMARY KEY(session,ordinal));
    CREATE TABLE IF NOT EXISTS studio_lookups_v1(
      session TEXT PRIMARY KEY REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      task TEXT NOT NULL UNIQUE, approval TEXT NOT NULL, binding TEXT NOT NULL,
      ordinal INTEGER NOT NULL, expires INTEGER NOT NULL, claimed INTEGER NOT NULL CHECK(claimed IN (0,1)));
    CREATE TABLE IF NOT EXISTS studio_device_pending_v1(
      session TEXT PRIMARY KEY REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      task TEXT UNIQUE NOT NULL,peer TEXT NOT NULL,proof TEXT NOT NULL,selection TEXT NOT NULL,started INTEGER NOT NULL);
    CREATE TRIGGER IF NOT EXISTS studio_end_device AFTER UPDATE OF pending ON studio_sessions_v1
      WHEN NEW.pending IS NULL BEGIN DELETE FROM studio_device_pending_v1 WHERE session=NEW.id; END;
    CREATE TABLE IF NOT EXISTS studio_usage_v1(
      session TEXT NOT NULL,ordinal INTEGER NOT NULL,usage TEXT NOT NULL,
      PRIMARY KEY(session,ordinal),
      FOREIGN KEY(session,ordinal) REFERENCES studio_turns_v1(session,ordinal) ON DELETE CASCADE);")?;

    c.execute_batch("CREATE TABLE IF NOT EXISTS studio_jobs_v1(
      id TEXT PRIMARY KEY,session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      revision TEXT NOT NULL,lane TEXT NOT NULL,model TEXT NOT NULL,route TEXT NOT NULL,
      selection TEXT NOT NULL,ordinal INTEGER NOT NULL,priority INTEGER NOT NULL,
      dependency TEXT,owner TEXT NOT NULL,expires INTEGER NOT NULL,request TEXT UNIQUE,
      phase TEXT NOT NULL CHECK(phase IN ('queued','paused','running','stopping','done','failed','cancelled','unknown')),
      issue TEXT,engine TEXT NOT NULL);
      CREATE UNIQUE INDEX IF NOT EXISTS studio_job_session ON studio_jobs_v1(session)
      WHERE phase IN ('queued','paused','running','stopping','unknown');
      CREATE UNIQUE INDEX IF NOT EXISTS studio_job_lane ON studio_jobs_v1(lane)
      WHERE phase IN ('running','stopping');")?;
    if !c.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('studio_jobs_v1') WHERE name='engine')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        c.execute_batch(
            "ALTER TABLE studio_jobs_v1 ADD COLUMN engine TEXT NOT NULL DEFAULT 'orange.text.v1'",
        )?;
    }
    Ok(())
}

pub fn fingerprint(parts: &[&str]) -> String {
    let mut sha = Sha256::new();
    for part in parts {
        sha.update((part.len() as u64).to_be_bytes());
        sha.update(part.as_bytes());
    }
    hex::encode(sha.finalize())
}

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("the session already has a pending job")]
    Busy,
    #[error("the dependency or session changed")]
    Changed,
    #[error("queue full")]
    Full,
    #[error("queue unavailable")]
    Storage(#[from] rusqlite::Error),
}

/// The input itself remains in the revision-checked session. A digest of the
/// authenticated host instance is an execution fence, never a user credential.
pub struct Submission<'a> {
    pub id: &'a str,
    pub project: &'a str,
    pub session: &'a str,
    pub revision: &'a str,
    pub lane: &'a str,
    pub model: &'a str,
    pub route: &'a str,
    pub selection: &'a str,
    pub ordinal: u32,
    pub priority: bool,
    pub after: Option<&'a str>,
    pub owner: &'a str,
    pub engine: &'a str,
}

pub fn submit(c: &Connection, j: Submission<'_>, now: i64) -> Result<(), Error> {
    if active(c, j.session)?.is_some() {
        return Err(Error::Busy);
    }
    if let Some(parent) = j.after {
        let eligible:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM studio_jobs_v1 j JOIN studio_sessions_v1 s ON j.session=s.id
          WHERE j.id=? AND s.project=? AND j.session<>? AND j.phase IN ('queued','running','paused','done'))",
          params![parent,j.project,j.session],|r|r.get(0))?;
        if !eligible {
            return Err(Error::Changed);
        }
    }
    let deadline = now.checked_add(LIFETIME).ok_or(Error::Changed)?;
    let valid:bool=c.query_row("SELECT EXISTS(SELECT 1 FROM studio_sessions_v1 WHERE id=? AND project=? AND revision=? AND pending IS NULL AND archived=0)",
       params![j.session,j.project,j.revision],|r|r.get(0))?;
    if !valid || j.lane.is_empty() || j.owner.is_empty() {
        return Err(Error::Changed);
    }
    let n=c.execute("INSERT INTO studio_jobs_v1(id,session,revision,lane,model,route,selection,ordinal,priority,dependency,owner,expires,engine,phase)
        SELECT ?,?,?,?,?,?,?,?,?,?,?,?,?, 'queued' WHERE (SELECT count(*) FROM studio_jobs_v1 WHERE phase IN ('queued','paused','running','stopping'))<?",
        params![j.id,j.session,j.revision,j.lane,j.model,j.route,j.selection,j.ordinal,j.priority,j.after,j.owner,deadline,j.engine,CAPACITY])?;
    if n == 0 {
        return Err(Error::Full);
    }
    Ok(())
}
pub fn active(c: &Connection, session: &str) -> rusqlite::Result<Option<(String, Option<String>)>> {
    c.query_row("SELECT phase,request FROM studio_jobs_v1 WHERE session=? AND phase IN ('queued','paused','running','stopping','unknown')",
        [session],|r|Ok((r.get(0)?,r.get(1)?))).optional()
}

pub fn recover(c: &Connection, current: &str, now: i64) -> rusqlite::Result<()> {
    c.execute(
        "UPDATE studio_jobs_v1 SET phase='paused',issue='APPROVAL_EXPIRED'
      WHERE phase='queued' AND (owner<>? OR expires<=?)",
        params![current, now],
    )?;
    c.execute("UPDATE studio_jobs_v1 SET phase=CASE WHEN request IS NULL THEN 'failed' ELSE 'unknown' END,
       issue='INTERRUPTED' WHERE phase IN ('running','stopping') AND owner<>?",[current])?;
    c.execute("UPDATE studio_jobs_v1 SET phase='failed',issue='DEPENDENCY_FAILED'
       WHERE phase IN ('queued','paused') AND dependency IS NOT NULL AND NOT EXISTS
       (SELECT 1 FROM studio_jobs_v1 p WHERE p.id=studio_jobs_v1.dependency AND p.phase NOT IN ('failed','cancelled'))",[])?;
    Ok(())
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Claim {
    pub id: String,
    pub local: bool,
}

/// Reserve by a single compare-and-swap. An unresolved prior effect blocks
/// its physical device, even if the client has gone away.
pub fn claim(
    c: &Connection,
    owner: &str,
    now: i64,
    allow_local: bool,
) -> rusqlite::Result<Option<Claim>> {
    recover(c, owner, now)?;
    c.query_row("UPDATE studio_jobs_v1 SET phase='running' WHERE phase='queued' AND id=(
        SELECT j.id FROM studio_jobs_v1 j LEFT JOIN studio_jobs_v1 p ON p.id=j.dependency
        WHERE j.phase='queued' AND j.owner=? AND j.expires>? AND (j.dependency IS NULL OR p.phase='done')
        AND (? OR j.lane<>'local')
        AND (SELECT count(*) FROM studio_jobs_v1 WHERE phase IN ('running','stopping'))<?
        AND NOT EXISTS(SELECT 1 FROM studio_jobs_v1 k WHERE k.phase IN ('running','stopping','unknown') AND k.lane=j.lane)
        ORDER BY j.priority DESC,j.rowid LIMIT 1)
        RETURNING id,lane='local'",params![owner,now,allow_local,PARALLEL as i64],
        |row|Ok(Claim{id:row.get(0)?,local:row.get(1)?})).optional()
}

pub fn next_expiry(c: &Connection) -> rusqlite::Result<Option<i64>> {
    c.query_row(
        "SELECT min(expires) FROM studio_jobs_v1 WHERE phase='queued'",
        [],
        |r| r.get(0),
    )
}

/// Never overwrite a different request's receipt, or silently convert a
/// cleanup failure into a successful run.
pub fn finish(c: &Connection, session: &str, request: &str, state: &str) -> rusqlite::Result<()> {
    if !matches!(state, "done" | "failed" | "cancelled") {
        return Err(rusqlite::Error::InvalidQuery);
    }
    c.execute("UPDATE studio_jobs_v1 SET phase=?,issue=NULL WHERE session=? AND request=? AND phase IN ('running','stopping','unknown')",
        params![state,session,request])?;
    Ok(())
}
