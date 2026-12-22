//! Offline device plan index. The host actor pins the profile; the transaction
//! pins membership, totals and page rows to the same SQLite snapshot.
use super::{
    Connection, Result, changed, db, hex64, invalid, local, pool, schedule, storage, uuid4,
};
use crate::api::owned_node::{OwnedPlanPage, OwnedRun};
use rusqlite::params;

const LIMIT: u32 = 12;
const INDEX: &str = "WITH plans AS (
    SELECT r.id,r.peer,r.fingerprint,r.state,r.completed,r.total,r.deadline,r.next_at,
           r.expires,r.waiting,r.local_name,r.run_model,r.rowid AS position,
           CASE
             WHEN r.state IN ('queued','running','cancelling') THEN 'active'
             WHEN r.state IN ('completed','cancelled','expired') THEN 'finished'
             ELSE 'attention'
           END AS category
    FROM owned_runs r JOIN owned_peers p ON p.peer=r.peer AND p.state='ready'
    WHERE r.state!='deleted' AND (?1 IS NULL OR p.peer=?1)
        AND (?2='' OR instr(lower(r.id),?2)>0 OR instr(lower(coalesce(r.local_name,'')),?2)>0)
)";

fn valid_label(label: &str) -> bool {
    label.chars().count()<=48 && !label.chars().any(|c|
        c.is_control() || matches!(c,'\u{061c}'|'\u{200e}'|'\u{200f}'|'\u{2028}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
}

pub(crate) async fn name(
    handle: String,
    peer: String,
    id: String,
    fingerprint: String,
    previous: Option<String>,
    name: String,
) -> Result<()> {
    if !uuid4(&peer) || !uuid4(&id) || !hex64(&fingerprint) || !valid_label(&name) {
        return Err(invalid());
    }
    local(&handle, move |host| {
        let db = db(host)?;
        let updated = db
            .execute(
                "UPDATE owned_runs SET local_name=nullif(?1,'')
            WHERE peer=?2 AND id=?3 AND fingerprint=?4 AND local_name IS ?5
              AND state NOT IN ('deleted','delete_pending')
              AND EXISTS(SELECT 1 FROM owned_peers WHERE peer=?2 AND state='ready')",
                params![name.trim(), peer, id, fingerprint, previous],
            )
            .map_err(storage)?;
        if updated != 1 {
            return Err(changed());
        }
        Ok(())
    })
    .await
}

pub(crate) async fn plans(
    handle: String,
    peer: Option<String>,
    category: String,
    search: String,
    page: u32,
) -> Result<OwnedPlanPage> {
    let needle = search.trim().to_ascii_lowercase();
    if !matches!(
        category.as_str(),
        "all" | "active" | "attention" | "finished"
    ) || !valid_label(&needle)
        || peer.as_ref().is_some_and(|p| !uuid4(p))
    {
        return Err(invalid());
    }
    local(&handle, move |host| {
        read_page(&db(host)?, peer.as_deref(), &category, &needle, page)
    })
    .await
}

fn read_page(
    db: &Connection,
    peer: Option<&str>,
    category: &str,
    needle: &str,
    page: u32,
) -> Result<OwnedPlanPage> {
    let txn = db.unchecked_transaction().map_err(storage)?;
    let devices = pool::inventory(&txn)?;
    if peer.is_some_and(|p| !devices.iter().any(|m| m.device.peer == p)) {
        return Err(changed());
    }
    let (active,attention,finished):(u32,u32,u32)=txn.query_row(
        &format!("{INDEX} SELECT count(*) FILTER(WHERE category='active'),
               count(*) FILTER(WHERE category='attention'), count(*) FILTER(WHERE category='finished') FROM plans"),
        params![peer,needle],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(storage)?;
    let total = match category {
        "active" => active,
        "attention" => attention,
        "finished" => finished,
        _ => active.saturating_add(attention).saturating_add(finished),
    };
    let page = page.min(total.saturating_sub(1) / LIMIT);
    let mut stmt=txn.prepare(&format!("{INDEX} SELECT id,fingerprint,state,completed,total,deadline,next_at,expires,waiting,peer,local_name,run_model
         FROM plans WHERE ?3='all' OR category=?3
         ORDER BY CASE category WHEN 'attention' THEN 0 WHEN 'active' THEN 1 ELSE 2 END,
                  CASE WHEN category='active' THEN deadline END ASC,position DESC LIMIT ?4 OFFSET ?5")).map_err(storage)?;
    let runs = stmt
        .query_map(params![peer, needle, category, LIMIT, page * LIMIT], |r| {
            let key: String = r.get(9)?;
            let member = devices
                .iter()
                .find(|m| m.device.peer == key)
                .ok_or(rusqlite::Error::QueryReturnedNoRows)?;
            schedule::metadata(r, &key, &member.device.backend, &member.device.model_sha256)
        })
        .map_err(storage)?
        .collect::<rusqlite::Result<_>>()
        .map_err(storage)?;
    drop(stmt);
    txn.commit().map_err(storage)?;
    Ok(OwnedPlanPage {
        devices,
        runs,
        active,
        attention,
        finished,
        page,
        page_size: LIMIT,
    })
}

// A jump from an old page must never silently open a different task. Use the
// exact stored tuple even when the requested row is outside recent history.
pub(crate) async fn selected(
    handle: String,
    peer: String,
    device: String,
    id: String,
    fingerprint: String,
) -> Result<OwnedRun> {
    if !uuid4(&id) || !uuid4(&peer) || !hex64(&fingerprint) || !hex64(&device) {
        return Err(invalid());
    }
    local(&handle,move|host|{
        let db=db(host)?;
        db.query_row("SELECT r.id,r.fingerprint,r.state,r.completed,r.total,r.deadline,r.next_at,r.expires,r.waiting,p.backend,p.model_sha256,r.local_name,r.run_model
            FROM owned_runs r JOIN owned_peers p ON p.peer=r.peer
            WHERE p.state='ready' AND p.device=? AND r.peer=? AND r.id=? AND r.fingerprint=? AND r.state!='deleted'",
            params![device,peer,id,fingerprint],|r|schedule::metadata(r,&peer,&r.get::<_,String>(9)?,&r.get::<_,String>(10)?))
            .map_err(|_|changed())
    }).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_pages_keep_device_boundaries_and_exclude_unavailable_pairings() {
        let db = Connection::open_in_memory().expect("local");
        db.execute_batch("CREATE TABLE owned_peers(peer TEXT PRIMARY KEY,device TEXT,endpoint TEXT,state TEXT,backend TEXT,model_sha256 TEXT);
            CREATE TABLE owned_pool_members(peer TEXT PRIMARY KEY,revision TEXT,enabled INTEGER,label TEXT);
            CREATE TABLE owned_runs(id TEXT PRIMARY KEY,peer TEXT,fingerprint TEXT,state TEXT,completed INTEGER,total INTEGER,deadline INTEGER,next_at INTEGER,expires INTEGER,waiting TEXT,local_name TEXT,run_model TEXT);
            INSERT INTO owned_peers VALUES ('one','mac','local','ready','cpu-llama.cpp','m'),
               ('two','laptop','remote','ready','nvidia-llama.cpp','n'),
               ('old','stale','old','revoked','cpu-llama.cpp','x');
            INSERT INTO owned_runs VALUES ('ffaa','two','b','unknown',0,1,7,NULL,NULL,NULL,NULL,NULL),
               ('ffab','two','b','queued',0,1,23,20,NULL,NULL,'周报','explicit'),
               ('ffac','one','a','queued',0,2,17,14,NULL,NULL,NULL,NULL),
               ('ffad','old','c','completed',1,1,20,NULL,21,NULL,NULL,NULL),
               ('ffae','one','d','deleted',1,1,22,NULL,24,NULL,NULL,NULL);").expect("schema");
        for i in 0..105 {
            db.execute(
                "INSERT INTO owned_runs VALUES(?1,'one','a','completed',1,1,18,NULL,28,NULL,NULL,NULL)",
                [format!("{i:08x}")],
            )
            .expect("prior");
        }
        let first = read_page(&db, None, "all", "", 0).expect("overview");
        assert_eq!((first.attention, first.active, first.finished), (1, 2, 105));
        assert_eq!(first.devices.len(), 2);
        assert_eq!(first.runs.len(), LIMIT as usize);
        assert!(first.runs.iter().all(|r| r.result.is_none()));
        assert_eq!(first.runs[0].id, "ffaa");
        assert_eq!(first.runs[1].id, "ffac");
        let filtered = read_page(&db, Some("two"), "active", "ffa", 7).expect("filter");
        assert_eq!(filtered.page, 0);
        assert_eq!(filtered.runs.len(), 1);
        assert_eq!(filtered.runs[0].id, "ffab");
        assert_eq!(filtered.runs[0].model_sha256, "explicit");
        assert_eq!(first.runs[1].model_sha256, "m");
        let names = read_page(&db, None, "all", "周报", 0).expect("local label");
        assert_eq!(names.runs.len(), 1);
        assert_eq!(names.runs[0].local_name.as_deref(), Some("周报"));
        let last = read_page(&db, None, "finished", "", u32::MAX).expect("last");
        assert_eq!(last.page, 8);
        assert_eq!(last.runs.last().expect("oldest").id, "00000000");
        db.execute(
            "UPDATE owned_peers SET state='revoking' WHERE peer='two'",
            [],
        )
        .expect("revoke");
        assert!(read_page(&db, Some("two"), "all", "", 0).is_err());
        let current = read_page(&db, None, "all", "ff", 0).expect("updated");
        assert_eq!(current.runs.len(), 1);
        assert_eq!(current.runs[0].peer, "one");
    }
}
