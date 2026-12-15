//! The saved session journal is separate from temporary chat, workspace grants
//! and the remote task ledger. Opening it never starts or retries inference.
use super::{BridgeError, Host, chat, failure, personal_jobs, runs, selected_workspace_grant};
use crate::api::{host::HostWorkspaceRef, studio::*};
use rusqlite::{Connection, OptionalExtension, Row, params};
use std::path::Path;
use uuid::Uuid;

type Result<T> = std::result::Result<T, BridgeError>;
fn storage<T>(_: T) -> BridgeError {
    failure("STUDIO_STORAGE")
}
fn changed() -> BridgeError {
    failure("STUDIO_CHANGED")
}
fn invalid() -> BridgeError {
    failure("STUDIO_INVALID")
}
fn key() -> String {
    Uuid::new_v4().to_string()
}
fn name(value: &str) -> Result<&str> {
    let s = value.trim();
    if s.is_empty() || s.chars().count() > 80 || s.chars().any(char::is_control) {
        return Err(invalid());
    }
    Ok(s)
}
fn db(root: &Path) -> Result<Connection> {
    let conn = personal_jobs::open(root).map_err(storage)?;
    conn.execute_batch("PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL;
    CREATE TABLE IF NOT EXISTS studio_projects_v1(
      id TEXT PRIMARY KEY,revision TEXT NOT NULL,title TEXT NOT NULL,pinned INTEGER NOT NULL DEFAULT 0,
      workspace TEXT,version TEXT,CHECK((workspace IS NULL)=(version IS NULL)));
    INSERT OR IGNORE INTO studio_projects_v1(id,revision,title) VALUES('personal','initial','个人会话');
    CREATE TABLE IF NOT EXISTS studio_sessions_v1(
      id TEXT PRIMARY KEY,project TEXT NOT NULL REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
      revision TEXT NOT NULL,title TEXT NOT NULL,pinned INTEGER NOT NULL DEFAULT 0,
      archived INTEGER NOT NULL DEFAULT 0,updated INTEGER NOT NULL,draft TEXT NOT NULL DEFAULT '',
      pending TEXT,model TEXT);
    CREATE INDEX IF NOT EXISTS studio_directory_v1 ON studio_sessions_v1(project,archived,pinned,updated);
    CREATE TABLE IF NOT EXISTS studio_turns_v1(
      session TEXT NOT NULL REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      ordinal INTEGER NOT NULL,question TEXT NOT NULL,answer TEXT NOT NULL,
      PRIMARY KEY(session,ordinal));").map_err(storage)?;
    Ok(conn)
}
async fn local<T: Send + 'static>(
    handle: String,
    work: impl FnOnce(&Host, &Connection) -> Result<T> + Send + 'static,
) -> Result<T> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        let mut c = db(&h.root)?;
        let tx = c.transaction().map_err(storage)?;
        let result = work(h, &tx)?;
        tx.commit().map_err(storage)?;
        Ok(result)
    })
    .await
}
fn access(h: &Host, c: &Connection, project: &str) -> Result<()> {
    let (workspace, version): (Option<String>, Option<String>) = c
        .query_row(
            "SELECT workspace,version FROM studio_projects_v1 WHERE id=?",
            [project],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(storage)?
        .ok_or_else(changed)?;
    match (workspace, version) {
        (None, None) => Ok(()),
        (Some(id), Some(v)) => {
            let token = h
                .access_tokens
                .get(&id)
                .ok_or_else(|| failure("STUDIO_LOCKED"))?;
            selected_workspace_grant(h, &id, &v, token)
                .map(|_| ())
                .map_err(|_| failure("STUDIO_LOCKED"))
        }
        _ => Err(changed()),
    }
}
pub(crate) async fn projects(handle: String) -> Result<Vec<StudioProject>> {
    local(handle, |h, c| {
        let mut q = c
            .prepare(
                "SELECT id, revision, title, pinned, workspace,
        (SELECT count(*) FROM studio_sessions_v1 WHERE project=p.id)
        FROM studio_projects_v1 p ORDER BY id='personal' DESC,pinned DESC,rowid DESC",
            )
            .map_err(storage)?;
        let mut rows = q.query([]).map_err(storage)?;
        let mut out = vec![];
        while let Some(row) = rows.next().map_err(storage)? {
            let id: String = row.get(0).map_err(storage)?;
            let locked = access(h, c, &id).is_err();
            out.push(StudioProject {
                id,
                locked,
                revision: row.get(1).map_err(storage)?,
                title: if locked {
                    "待授权项目".into()
                } else {
                    row.get(2).map_err(storage)?
                },
                pinned: row.get(3).map_err(storage)?,
                workspace_id: row.get(4).map_err(storage)?,
                sessions: if locked {
                    0
                } else {
                    row.get(5).map_err(storage)?
                },
            });
        }
        Ok(out)
    })
    .await
}
pub(crate) async fn create_project(
    handle: String,
    title: String,
    scope: Option<HostWorkspaceRef>,
) -> Result<String> {
    local(handle, move |h, c| {
        if let Some(s) = &scope {
            selected_workspace_grant(h, &s.workspace_id, &s.permission_version, &s.session_token)?;
        }
        let id = key();
        let count = c
            .execute(
                "INSERT INTO studio_projects_v1(id,revision,title,workspace,version)
          SELECT ?1,?2,?3,?4,?5 WHERE (SELECT count(*) FROM studio_projects_v1)<65",
                params![
                    id,
                    key(),
                    name(&title)?,
                    scope.as_ref().map(|s| &s.workspace_id),
                    scope.as_ref().map(|s| &s.permission_version)
                ],
            )
            .map_err(storage)?;
        if count == 0 {
            return Err(failure("STUDIO_LIMIT"));
        }
        Ok(id)
    })
    .await
}
fn ensure(n: usize) -> Result<()> {
    if n == 1 { Ok(()) } else { Err(changed()) }
}
pub(crate) async fn change_project(
    handle: String,
    id: String,
    revision: String,
    action: String,
    value: String,
) -> Result<()> {
    local(handle, move |h, c| {
        if id == "personal" {
            return Err(invalid());
        }
        if action == "delete" {
            return ensure(
                c.execute(
                    "DELETE FROM studio_projects_v1 WHERE id=? AND revision=?",
                    params![id, revision],
                )
                .map_err(storage)?,
            );
        }
        access(h, c, &id)?;
        let n = match action.as_str() {
            "rename" => c.execute(
                "UPDATE studio_projects_v1 SET title=?,revision=? WHERE id=? AND revision=?",
                params![name(&value)?, key(), id, revision],
            ),
            "pin" | "unpin" => c.execute(
                "UPDATE studio_projects_v1 SET pinned=?,revision=? WHERE id=? AND revision=?",
                params![action == "pin", key(), id, revision],
            ),
            _ => return Err(invalid()),
        };
        ensure(n.map_err(storage)?)
    })
    .await
}

const HEAD: &str =
    "SELECT id,project,revision,title,pinned,archived,updated,draft!='',pending IS NOT NULL,
    (SELECT count(*) FROM studio_turns_v1 t WHERE t.session=s.id) FROM studio_sessions_v1 s";
fn head(row: &Row<'_>) -> rusqlite::Result<SessionHead> {
    Ok(SessionHead {
        id: row.get(0)?,
        project_id: row.get(1)?,
        revision: row.get(2)?,
        title: row.get(3)?,
        pinned: row.get(4)?,
        archived: row.get(5)?,
        updated_unix: row.get::<_, i64>(6)?.to_string(),
        has_draft: row.get(7)?,
        unconfirmed: row.get(8)?,
        turn_count: row.get(9)?,
    })
}
fn read(c: &Connection, id: &str) -> Result<StudioSession> {
    let meta = c
        .query_row(&format!("{HEAD} WHERE id=?"), [id], head)
        .optional()
        .map_err(storage)?
        .ok_or_else(changed)?;
    let (draft, model_id) = c
        .query_row(
            "SELECT draft,model FROM studio_sessions_v1 WHERE id=?",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .map_err(storage)?;
    let mut q = c
        .prepare("SELECT question,answer FROM studio_turns_v1 WHERE session=? ORDER BY ordinal")
        .map_err(storage)?;
    let turns = q
        .query_map([id], |r| {
            Ok(StudioTurn {
                question: r.get(0)?,
                answer: r.get(1)?,
            })
        })
        .map_err(storage)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(storage)?;
    Ok(StudioSession {
        head: meta,
        draft,
        model_id,
        turns,
    })
}
fn load(h: &Host, c: &Connection, id: &str) -> Result<StudioSession> {
    let current = read(c, id)?;
    access(h, c, &current.head.project_id)?;
    Ok(current)
}
fn touch(c: &Connection, project: &str) -> Result<()> {
    ensure(
        c.execute(
            "UPDATE studio_projects_v1 SET revision=? WHERE id=?",
            params![key(), project],
        )
        .map_err(storage)?,
    )
}
fn insert(c: &Connection, project: &str, title: &str) -> Result<String> {
    let id = key();
    if c.execute(
        "INSERT INTO studio_sessions_v1(id,project,revision,title,updated) SELECT ?1,?2,?3,?4,?5
         WHERE (SELECT count(*) FROM studio_sessions_v1 WHERE project=?2)<128",
        params![id, project, key(), title, runs::now()?],
    )
    .map_err(storage)?
        != 1
    {
        return Err(failure("STUDIO_LIMIT"));
    }
    touch(c, project)?;
    Ok(id)
}
pub(crate) async fn sessions(
    handle: String,
    project: String,
    query: String,
    archived: bool,
) -> Result<Vec<SessionHead>> {
    local(handle,move|h,c|{
        access(h,c,&project)?;
        if query.len()>256{return Err(invalid());}
        let sql=format!("{HEAD} WHERE project=?1 AND archived=?2 AND (?3='' OR instr(lower(title),lower(?3))>0
             OR instr(lower(draft),lower(?3))>0 OR EXISTS(SELECT 1 FROM studio_turns_v1 t WHERE t.session=s.id AND
               (instr(lower(t.question),lower(?3))>0 OR instr(lower(t.answer),lower(?3))>0)))
             ORDER BY pinned DESC,updated DESC,rowid DESC");
        let mut q=c.prepare(&sql).map_err(storage)?;
        q.query_map(params![project,archived,query.trim()],head).map_err(storage)?.collect::<rusqlite::Result<Vec<_>>>().map_err(storage)
    }).await
}
pub(crate) async fn create_session(handle: String, project: String) -> Result<StudioSession> {
    local(handle, move |h, c| {
        access(h, c, &project)?;
        read(c, &insert(c, &project, "新会话")?)
    })
    .await
}
pub(crate) async fn open(handle: String, id: String) -> Result<StudioSession> {
    local(handle, move |h, c| load(h, c, &id)).await
}
pub(crate) async fn change_session(
    handle: String,
    id: String,
    revision: String,
    action: String,
    value: String,
) -> Result<()> {
    local(handle,move|h,c|{
        let room=load(h,c,&id)?;
        if room.head.revision!=revision{return Err(changed());}
        match action.as_str(){
            "delete"=>{ensure(c.execute("DELETE FROM studio_sessions_v1 WHERE id=? AND revision=?",params![id,revision]).map_err(storage)?)?;}
            "pin"|"unpin"|"archive"|"restore"|"rename"|"draft"|"clear_pending"=>{
                let mut meta=room.head.clone();
                let mut draft=room.draft;
                match action.as_str(){
                   "pin"|"unpin"=>meta.pinned=action=="pin",
                   "archive"|"restore"=>meta.archived=action=="archive",
                   "rename"=>meta.title=name(&value)?.into(),
                   "draft" if !meta.archived && !meta.unconfirmed && value.len()<=3000 && !value.contains('\0')=>draft=value,
                   "clear_pending" if meta.unconfirmed=>meta.unconfirmed=false,
                   _=>return Err(invalid())
                }
                ensure(c.execute("UPDATE studio_sessions_v1 SET title=?,pinned=?,archived=?,draft=?,pending=CASE WHEN ? THEN pending ELSE NULL END,updated=?,revision=? WHERE id=? AND revision=?",
                    params![meta.title,meta.pinned,meta.archived,draft,meta.unconfirmed,runs::now()?,key(),id,revision]).map_err(storage)?)?;
            }
            _=>return Err(invalid())
        }
        touch(c,&room.head.project_id)
    }).await
}
pub(crate) async fn fork(
    handle: String,
    id: String,
    revision: String,
    n: u32,
) -> Result<StudioSession> {
    local(handle,move|h,c|{
        let room=load(h,c,&id)?;
        if room.head.revision!=revision || n>room.head.turn_count || n==0{return Err(changed());}
        let title=format!("分支 · {}",room.head.title.chars().take(70).collect::<String>());
        let new=insert(c,&room.head.project_id,&title)?;
        c.execute("INSERT INTO studio_turns_v1 SELECT ?1,ordinal,question,answer FROM studio_turns_v1 WHERE session=?2 AND ordinal<=?3",params![new,id,n]).map_err(storage)?;
        c.execute("UPDATE studio_sessions_v1 SET model=? WHERE id=?",params![room.model_id,new]).map_err(storage)?;
        read(c,&new)
    }).await
}
fn reserve(
    c: &Connection,
    id: &str,
    revision: &str,
    request: &str,
    model: &str,
    question: &str,
) -> Result<(String, Vec<String>)> {
    let room = read(c, id)?;
    if room.head.revision != revision || room.head.archived || room.head.unconfirmed {
        return Err(changed());
    }
    if room.turns.len() >= 64 {
        return Err(failure("STUDIO_LIMIT"));
    }
    if room.model_id.as_deref().is_some_and(|old| old != model) {
        return Err(failure("CHAT_MODEL_CHANGED"));
    }
    if question.trim().is_empty()
        || question.len() > 3000
        || question.contains('\0')
        || Uuid::parse_str(request).is_err()
    {
        return Err(invalid());
    }
    let mut available = 3000 - question.len();
    let mut start = room.turns.len();
    for t in room.turns.iter().rev().take(8) {
        let cost = t.question.len() + t.answer.len() + 64;
        if cost > available {
            break;
        }
        available -= cost;
        start -= 1;
    }
    let history = room.turns[start..]
        .iter()
        .flat_map(|t| [t.question.clone(), t.answer.clone()])
        .collect();
    let next = key();
    let title = if room.turns.is_empty() && room.head.title == "新会话" {
        question
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .chars()
            .take(40)
            .collect::<String>()
    } else {
        room.head.title
    };
    ensure(
        c.execute(
            "UPDATE studio_sessions_v1 SET revision=?,title=?,draft=?,pending=?,updated=?
       WHERE id=? AND revision=? AND archived=0 AND pending IS NULL",
            params![next, title, question, request, runs::now()?, id, revision],
        )
        .map_err(storage)?,
    )?;
    touch(c, &room.head.project_id)?;
    Ok((next, history))
}
fn finish(
    c: &Connection,
    id: &str,
    revision: &str,
    request: &str,
    model: &str,
    answer: &str,
) -> Result<StudioSession> {
    if answer.trim().is_empty() || answer.len() > 16384 {
        return Err(invalid());
    }
    let room = read(c, id)?;
    ensure(
        c.execute(
            "UPDATE studio_sessions_v1 SET revision=?,pending=NULL,draft='',model=?,updated=?
       WHERE id=? AND revision=? AND pending=? AND archived=0",
            params![key(), model, runs::now()?, id, revision, request],
        )
        .map_err(storage)?,
    )?;
    c.execute(
        "INSERT INTO studio_turns_v1 VALUES(?,?,?,?)",
        params![id, room.head.turn_count + 1, room.draft, answer],
    )
    .map_err(storage)?;
    touch(c, &room.head.project_id)?;
    read(c, id)
}
pub(crate) async fn send(
    handle: String,
    id: String,
    revision: String,
    request: String,
    model: String,
    question: String,
) -> Result<StudioSession> {
    let (sid, req, mid, text) = (id.clone(), request.clone(), model.clone(), question.clone());
    let (rev, history) = local(handle.clone(), move |h, c| {
        load(h, c, &sid)?;
        let connected = super::local_txt::model(h)?;
        if connected.view.model_id != mid {
            return Err(failure("CHAT_MODEL_CHANGED"));
        }
        if connected.view.display_name == "orange-local-qwen-coder-v1" {
            return Err(failure("MODEL_CAPABILITY_UNAVAILABLE"));
        }
        reserve(c, &sid, &revision, &req, &mid, &text)
    })
    .await?;
    let answer = chat::answer(
        handle.clone(),
        request.clone(),
        model.clone(),
        history,
        question,
    )
    .await?;
    local(handle, move |h, c| {
        load(h, c, &id)?;
        finish(c, &id, &rev, &request, &model, &answer)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn restart_never_replays_a_pending_turn_and_deletion_fences_late_results() {
        let root =
            tempfile::tempdir_in(std::env::temp_dir().canonicalize().expect("temp")).expect("dir");
        let c = db(root.path()).expect("open");
        let id = insert(&c, "personal", "新会话").expect("new");
        let initial = read(&c, &id).expect("head").head;
        let req = key();
        let (pending, _) =
            reserve(&c, &id, &initial.revision, &req, "m", "first").expect("save intent");
        drop(c);
        let c = db(root.path()).expect("reopen");
        let saved = read(&c, &id).expect("saved");
        assert!(saved.head.unconfirmed);
        assert_eq!(saved.draft, "first");
        assert!(reserve(&c, &id, &pending, &key(), "m", "retry").is_err());
        assert!(finish(&c, &id, &pending, &key(), "m", "wrong").is_err());
        let done = finish(&c, &id, &pending, &req, "m", "ok").expect("matching response");
        assert!(finish(&c, &id, &pending, &req, "m", "duplicate").is_err());
        assert!(reserve(&c, &id, &done.head.revision, &key(), "other", "next").is_err());
        let next = key();
        let (rev, history) =
            reserve(&c, &id, &done.head.revision, &next, "m", "follow up").expect("new turn");
        assert_eq!(history, ["first", "ok"]);
        c.execute("DELETE FROM studio_sessions_v1 WHERE id=?", [&id])
            .expect("delete");
        assert!(finish(&c, &id, &rev, &next, "m", "after delete").is_err());
        let n: i64 = c
            .query_row("SELECT count(*) FROM studio_turns_v1", [], |row| row.get(0))
            .expect("no orphan");
        assert_eq!(n, 0);
    }
    #[test]
    fn project_deletion_cascades_and_separate_roots_do_not_share_history() {
        let a = tempfile::tempdir().expect("a");
        let b = tempfile::tempdir().expect("b");
        let c = db(&a.path().canonicalize().expect("a")).expect("db");
        c.execute(
            "INSERT INTO studio_projects_v1(id,revision,title) VALUES('p','r','P')",
            [],
        )
        .expect("project");
        let id = insert(&c, "p", "private").expect("new");
        assert!(read(&db(&b.path().canonicalize().expect("b")).expect("db"), &id).is_err());
        c.execute("DELETE FROM studio_projects_v1 WHERE id='p'", [])
            .expect("delete");
        assert!(read(&c, &id).is_err());
        assert!(name("   ").is_err());
        assert!(name("a\nb").is_err());
    }
}
