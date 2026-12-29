//! One explicit personal memory excerpt per saved text goal. The association
//! is project-local. A new session must supply fresh memory/source grants.
use super::*;
mod purpose;
pub(crate) mod recall;
use crate::host::runs::now;
use api::{
    GoalMemoryCard as Card, GoalMemoryTarget as Target, MemoryExcerpt as Excerpt, MemorySelection,
};
use rusqlite::{Connection, OptionalExtension, params};
use sha2::{Digest, Sha256};
use tokio::runtime::Runtime;
type Result<T> = std::result::Result<T, BridgeError>;
const MAX_BYTES: usize = 1200;
fn stale() -> BridgeError {
    failure("GOAL_MEMORY_CHANGED")
}
fn storage<T>(_: T) -> BridgeError {
    failure("GOAL_MEMORY_STORAGE")
}
fn denied() -> BridgeError {
    failure("GOAL_MEMORY_UNAVAILABLE")
}
fn hash(data: impl AsRef<[u8]>) -> String {
    hex::encode(Sha256::digest(data))
}
fn database(host: &Host) -> Result<Connection> {
    drop(goals::db(&host.root)?);
    let db = studio::db(&host.root)?;
    db.execute_batch("CREATE TABLE IF NOT EXISTS studio_goal_memory_v1(
        goal TEXT PRIMARY KEY REFERENCES local_text_goals_v1(id) ON DELETE CASCADE,
        project TEXT NOT NULL REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
        binding TEXT UNIQUE NOT NULL, intent TEXT NOT NULL, scope TEXT NOT NULL,
        scope_revision TEXT NOT NULL, entry TEXT NOT NULL, version TEXT NOT NULL,
        start INTEGER NOT NULL CHECK(start>=0), size INTEGER NOT NULL CHECK(size BETWEEN 1 AND 1200),
        digest TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS studio_goal_preferences_v1(
        goal TEXT PRIMARY KEY REFERENCES studio_goal_memory_v1(goal) ON DELETE CASCADE,
        pinned INTEGER NOT NULL CHECK(pinned IN (0,1)),
        confirmed INTEGER NOT NULL, expires INTEGER CHECK(expires>confirmed)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS studio_memory_purpose_v1(
          goal TEXT PRIMARY KEY REFERENCES studio_goal_memory_v1(goal) ON DELETE CASCADE,
          purpose TEXT NOT NULL) WITHOUT ROWID;
        CREATE TRIGGER IF NOT EXISTS archive_session_facts_v1
          AFTER UPDATE OF archived ON studio_sessions_v1
          WHEN OLD.archived=0 AND NEW.archived=1 BEGIN
          DELETE FROM studio_goal_memory_v1 WHERE goal IN (
            SELECT g.id FROM local_text_goals_v1 g JOIN studio_memory_purpose_v1 k ON k.goal=g.id
            WHERE json_extract(g.body,'$.origin.session_id')=NEW.id
            AND k.purpose IN ('constraint','decision','todo'));
        END;").map_err(storage)?;
    Ok(db)
}

fn project(
    host: &Host,
    c: &Connection,
    id: &str,
    rev: &str,
) -> Result<Option<workspace::WorkspaceGrant>> {
    let guard = studio::access(host, c, id)?;
    let current: bool = c
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM studio_projects_v1 WHERE id=? AND revision=?)",
            params![id, rev],
            |r| r.get(0),
        )
        .map_err(storage)?;
    if !current {
        return Err(stale());
    }
    Ok(guard)
}
fn live(grant: &Option<workspace::WorkspaceGrant>) -> Result<()> {
    if grant.as_ref().is_some_and(|g| g.is_revoked()) {
        Err(denied())
    } else {
        Ok(())
    }
}

fn intent(goal: &crate::api::goals::GoalCheckpoint) -> Result<String> {
    // Ordinary progress advances the row revision without changing the
    // agreed objective. Edited requirements require a fresh binding.
    if let Some(delivery) = &goal.delivery {
        return Ok(hash(
            serde_json::to_vec(&(
                &goal.id,
                &goal.objective,
                &goal.criterion,
                &goal.steps,
                &delivery.rules,
            ))
            .map_err(storage)?,
        ));
    }
    Ok(hash(
        serde_json::to_vec(&(&goal.id, &goal.objective, &goal.criterion, &goal.steps))
            .map_err(storage)?,
    ))
}

struct Link {
    purpose: Option<String>,
    id: String,
    intent: String,
    scope: String,
    scope_revision: String,
    entry: String,
    version: String,
    start: u32,
    size: u32,
    digest: String,
    pinned: bool,
    expires: Option<i64>,
}

fn ensure_live(expires: Option<i64>) -> Result<()> {
    if let Some(deadline) = expires {
        if now()? >= deadline {
            return Err(denied());
        }
    }
    Ok(())
}

fn lookup(c: &Connection, t: &Target) -> Result<Option<Link>> {
    c.query_row(
        "SELECT binding,intent,scope,scope_revision,entry,version,start,size,digest,
            coalesce(p.pinned,0),p.expires,k.purpose FROM studio_goal_memory_v1 m
            LEFT JOIN studio_goal_preferences_v1 p USING(goal)
            LEFT JOIN studio_memory_purpose_v1 k USING(goal) WHERE m.project=? AND m.goal=?",
        params![t.project_id, t.goal_id],
        |r| {
            Ok(Link {
                id: r.get(0)?,
                intent: r.get(1)?,
                scope: r.get(2)?,
                scope_revision: r.get(3)?,
                entry: r.get(4)?,
                version: r.get(5)?,
                start: r.get(6)?,
                size: r.get(7)?,
                digest: r.get(8)?,
                pinned: r.get(9)?,
                expires: r.get(10)?,
                purpose: r.get(11)?,
            })
        },
    )
    .optional()
    .map_err(storage)
    .and_then(|link| {
        if link
            .as_ref()
            .is_some_and(|l| !purpose::valid(l.purpose.as_deref()))
        {
            return Err(stale());
        }
        Ok(link)
    })
}
fn target(
    host: &Host,
    c: &Connection,
    t: &Target,
) -> Result<(Option<workspace::WorkspaceGrant>, String, Option<Link>)> {
    let grant = project(host, c, &t.project_id, &t.project_revision)?;
    let goal = goals::read(c, &t.goal_id)?;
    if goal.revision != t.goal_revision
        || goal
            .origin
            .as_ref()
            .is_some_and(|s| s.project_id != t.project_id)
    {
        return Err(stale());
    }
    goals::origin::authorize(host, c, &goal)?;
    Ok((grant, intent(&goal)?, lookup(c, t)?))
}
fn excerpt(host: &Host, rt: &Runtime, selection: &MemorySelection, l: &Link) -> Result<Excerpt> {
    ensure_live(l.expires)?;
    if l.scope != selection.scope_id || !(1..=MAX_BYTES as u32).contains(&l.size) {
        return Err(denied());
    }
    let scope = host
        .journal
        .memory_scope(LOCAL_OWNER, &l.scope)
        .map_err(|_| denied())?;
    if scope.shared
        || scope.owner != LOCAL_OWNER
        || !scope.enabled
        || scope.revision != l.scope_revision
    {
        return Err(denied());
    }
    let source = selected(host, selection)?;
    let receipt = rt
        .block_on(host.journal.read_memory_verified(
            source.authority(),
            MemoryReadSelection {
                entry_id: l.entry.clone(),
                expected_version: Some(l.version.clone()),
                start_byte: l.start,
                max_bytes: l.size,
                include_disabled: false,
            },
        ))
        .map_err(|_| denied())?;
    let value = receipt.view(&host.journal).map_err(|_| denied())?;
    if !value.enabled
        || value.scope_id != l.scope
        || value.entry_id != l.entry
        || value.version != l.version
        || value.content.len() != l.size as usize
        || hash(&value.content) != l.digest
    {
        return Err(denied());
    }
    Ok(Excerpt {
        entry_id: l.entry.clone(),
        version: l.version.clone(),
        start_byte: l.start,
        text: value.content.clone(),
    })
}

pub(crate) async fn cards(
    handle: String,
    id: String,
    rev: String,
    unbound: bool,
) -> Result<Vec<Card>> {
    crate::actor::call(handle.clone(),move|registry,_|{
        let host=registry.current(&handle)?;
        let mut conn=database(host)?;
        let c=conn.transaction().map_err(storage)?;
        let grant=project(host,&c,&id,&rev)?;
        let mut out=Vec::new();
        let at=now()?;
        let mut stmt=c.prepare("SELECT g.id FROM local_text_goals_v1 g LEFT JOIN studio_goal_memory_v1 m ON m.goal=g.id
            LEFT JOIN studio_goal_preferences_v1 p ON p.goal=g.id
            WHERE m.project=? OR (m.goal IS NULL AND ?=1)
            ORDER BY coalesce(p.expires<=?,0),coalesce(p.pinned,0) DESC,coalesce(p.confirmed,g.updated) DESC,g.updated DESC,g.id LIMIT 32").map_err(storage)?;
        let ids=stmt.query_map(params![id,unbound,at],|r|r.get::<_,String>(0)).map_err(storage)?;
        for row in ids{
            let goal=goals::read(&c,&row.map_err(storage)?)?;
            if goal.origin.as_ref().is_some_and(|s|s.project_id!=id) || goals::origin::authorize(host,&c,&goal).is_err(){continue;}
            let mut t=Target{project_id:id.clone(),project_revision:rev.clone(),goal_id:goal.id.clone(),goal_revision:goal.revision.clone(),binding:None};
            let link=lookup(&c,&t)?;
            let current=intent(&goal)?;
            t.binding=link.as_ref().map(|v|v.id.clone());
            out.push(Card{target:t,purpose:link.as_ref().and_then(|l|l.purpose.clone()),title:goal.objective.chars().take(48).collect(),finished:goal.outputs.len() as u32,total:goal.steps.len() as u32,
                uncertain:goal.pending.is_some(),changed:link.as_ref().is_some_and(|l|l.intent!=current),
                pinned:link.as_ref().is_some_and(|l|l.pinned),
                expires_unix:link.as_ref().and_then(|l|l.expires).map(|v|v.to_string()),
                expired:link.as_ref().and_then(|l|l.expires).is_some_and(|v|at>=v),
                memory_version:link.map(|l|l.version)});
        }
        live(&grant)?;
        Ok(out)
    }).await
}

pub(crate) async fn bind(
    handle: String,
    t: Target,
    s: MemorySelection,
    e: Excerpt,
    confirmed: bool,
    pinned: bool,
    expires_unix: Option<String>,
    purpose: Option<String>,
) -> Result<String> {
    let expires = expires_unix
        .map(|s| s.parse::<i64>().map_err(|_| stale()))
        .transpose()?;
    if !confirmed
        || !purpose::valid(purpose.as_deref())
        || e.text.trim().is_empty()
        || e.text.len() > MAX_BYTES
    {
        return Err(failure("INVALID_MEMORY_REQUEST"));
    }
    purpose::group_key(purpose.as_deref(), &e.text)?;
    let delivery = crate::actor::memory::capture(&handle, &s)?;
    crate::actor::call(handle.clone(),move|registry,rt|{
        let host=registry.current(&handle)?;
        let mut conn=database(host)?;
        let c=conn.transaction().map_err(storage)?;
        let (grant,intent,prior)=target(host,&c,&t)?;
        let at=now()?;
        if expires.is_some_and(|v|v <= at || v > at + 366*86400){ return Err(stale()); }
        let l=Link{purpose,pinned,expires,id:Uuid::new_v4().to_string(),intent,scope:s.scope_id.clone(),
            scope_revision:host.journal.memory_scope(LOCAL_OWNER,&s.scope_id).map_err(|_|denied())?.revision,
            entry:e.entry_id,version:e.version,start:e.start_byte,size:e.text.len() as u32,digest:hash(&e.text)};
        excerpt(host,rt,&s,&l)?;
        delivery.check()?;
        live(&grant)?;
        if let Some(old)=&prior{
            if old.purpose==l.purpose && old.intent==l.intent && old.scope==l.scope && old.scope_revision==l.scope_revision && old.entry==l.entry
                && old.version==l.version && old.start==l.start && old.size==l.size && old.digest==l.digest && old.pinned==pinned && old.expires==expires{
                return Ok(old.id.clone());
            }
        }
        if prior.as_ref().map(|l|&l.id)!=t.binding.as_ref(){return Err(stale());}
        let count=c.execute("INSERT INTO studio_goal_memory_v1(goal,project,binding,intent,scope,scope_revision,entry,version,start,size,digest)
            VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(goal) DO UPDATE SET binding=excluded.binding,intent=excluded.intent,
            scope=excluded.scope,scope_revision=excluded.scope_revision,entry=excluded.entry,version=excluded.version,
            start=excluded.start,size=excluded.size,digest=excluded.digest
            WHERE project=excluded.project AND binding=?",
            params![t.goal_id,t.project_id,l.id,l.intent,l.scope,l.scope_revision,l.entry,l.version,l.start,l.size,l.digest,t.binding]).map_err(storage)?;
        if count!=1{return Err(stale());}
        c.execute("INSERT INTO studio_goal_preferences_v1(goal,pinned,confirmed,expires)
          VALUES(?,?,?,?) ON CONFLICT(goal) DO UPDATE SET pinned=excluded.pinned,
          confirmed=excluded.confirmed,expires=excluded.expires",
          params![t.goal_id,pinned,at,expires]).map_err(storage)?;
        if let Some(kind)=&l.purpose{
            c.execute("INSERT INTO studio_memory_purpose_v1(goal,purpose) VALUES(?,?)
                ON CONFLICT(goal) DO UPDATE SET purpose=excluded.purpose",params![t.goal_id,kind]).map_err(storage)?;
        }else{
            c.execute("DELETE FROM studio_memory_purpose_v1 WHERE goal=?",[&t.goal_id]).map_err(storage)?;
        }
        ensure_live(expires)?;
        delivery.check()?;
        live(&grant)?;
        c.commit().map_err(storage)?;
        Ok(l.id)
    }).await
}

pub(crate) async fn resolve(handle: String, t: Target, s: MemorySelection) -> Result<Excerpt> {
    let delivery = crate::actor::memory::capture(&handle, &s)?;
    let (result, grant, expires) = crate::actor::call(handle.clone(), move |registry, rt| {
        let host = registry.current(&handle)?;
        let mut conn = database(host)?;
        let c = conn.transaction().map_err(storage)?;
        let (grant, intent, link) = target(host, &c, &t)?;
        let l = link
            .filter(|l| Some(&l.id) == t.binding.as_ref() && l.intent == intent)
            .ok_or_else(stale)?;
        let result = excerpt(host, rt, &s, &l)?;
        Ok((result, grant, l.expires))
    })
    .await?;
    delivery.check()?;
    live(&grant)?;
    ensure_live(expires)?;
    Ok(result)
}

pub(crate) async fn unlink(handle: String, t: Target, confirmed: bool) -> Result<()> {
    if !confirmed || t.binding.is_none() {
        return Err(stale());
    }
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let mut conn = database(host)?;
        let c = conn.transaction().map_err(storage)?;
        let (grant, _, _) = target(host, &c, &t)?;
        let count = c
            .execute(
                "DELETE FROM studio_goal_memory_v1 WHERE project=? AND goal=? AND binding=?",
                params![t.project_id, t.goal_id, t.binding],
            )
            .map_err(storage)?;
        if count != 1 {
            return Err(stale());
        }
        live(&grant)?;
        c.commit().map_err(storage)
    })
    .await
}
