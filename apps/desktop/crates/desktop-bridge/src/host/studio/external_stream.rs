//! A prefix is neither a completed turn nor a replay ticket.
use super::*;
use tokio::sync::watch;
pub(super) fn install(c: &Connection) -> Result<()> {
    c.execute_batch("CREATE TABLE IF NOT EXISTS studio_partial_v1(
      session TEXT PRIMARY KEY REFERENCES studio_sessions_v1(id) ON DELETE CASCADE,
      revision TEXT NOT NULL,request TEXT NOT NULL,model TEXT NOT NULL,
      selection TEXT NOT NULL,body TEXT NOT NULL);
      CREATE TRIGGER IF NOT EXISTS discard_studio_partial AFTER UPDATE OF pending,revision ON studio_sessions_v1
        WHEN NEW.pending IS NULL OR OLD.pending IS NOT NEW.pending OR OLD.revision<>NEW.revision
        BEGIN DELETE FROM studio_partial_v1 WHERE session=NEW.id;END;").map_err(storage)
}

pub(super) fn read_body(c: &Connection, id: &str) -> Result<Option<String>> {
    c.query_row("SELECT f.body FROM studio_partial_v1 f JOIN studio_sessions_v1 s ON s.id=f.session
       WHERE s.id=? AND s.pending=f.request AND s.revision=f.revision AND s.model=f.model AND s.archived=0",
       [id],|r|r.get(0)).optional().map_err(storage)
}
pub(super) fn retain(c: &Connection, room: &StudioSession) -> Result<()> {
    if room.head.archived || !room.head.unconfirmed {
        return Err(changed());
    }
    let id = &room.head.id;
    let model = room
        .model_id
        .as_deref()
        .filter(|m| super::super::gateway::external_model(m))
        .ok_or_else(changed)?;
    let answer = read_body(c, id)?.ok_or_else(changed)?;
    let (request, json): (String, String) = c
        .query_row(
            "SELECT request,selection FROM studio_partial_v1
      WHERE session=? AND revision=? AND model=?",
            params![id, room.head.revision, model],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .map_err(storage)?;
    let mut selection: StudioContext = serde_json::from_str(&json).map_err(storage)?;
    selection.protocol = format!("partial:{model}");
    finish(
        c,
        id,
        &room.head.revision,
        &request,
        model,
        &answer,
        &StudioUsage {
            selection,
            input_tokens: None,
            output_tokens: None,
            elapsed_ms: 0,
        },
    )?;
    Ok(())
}

pub(in crate::host) struct Live {
    handle: String,
    session: String,
    revision: String,
    request: String,
    model: String,
    selection: String,
    sender: watch::Sender<String>,
    grant: Option<WorkspaceGrant>,
}

impl Live {
    pub(in crate::host) async fn start(
        handle: &str,
        w: &ExternalWork,
        revision: &str,
        request: &str,
    ) -> Result<Self> {
        let (sender, receiver) = watch::channel(String::new());
        let (id, rev, req, h) = (
            w.record.clone(),
            revision.to_owned(),
            request.to_owned(),
            handle.to_owned(),
        );
        let grant=crate::actor::call(h.clone(),move|registry,_|{
            let host=registry.current(&h)?;
            let c=db(&host.root)?;
            let project:String=c.query_row("SELECT project FROM studio_sessions_v1 WHERE id=? AND revision=? AND pending=? AND archived=0",params![id,rev,req],|r|r.get(0)).optional().map_err(storage)?.ok_or_else(changed)?;
            let grant=access(host,&c,&project)?;
            let mut signals=registry.signals.lock().map_err(storage)?;
            if signals.loopback.as_ref().is_none_or(|(id,stop)|id!=&req||*stop.borrow()){return Err(changed())}
            signals.live_external=Some(crate::actor::LiveChat{request:req,receiver,grant:grant.clone()});
            Ok(grant)
        }).await?;
        Ok(Self {
            handle: handle.into(),
            session: w.record.clone(),
            revision: revision.into(),
            request: request.into(),
            model: w.model.clone(),
            selection: serde_json::to_string(&w.selection).map_err(storage)?,
            sender,
            grant,
        })
    }

    pub(in crate::host) fn publish(&self, text: &str) -> Result<()> {
        if self.grant.as_ref().is_some_and(WorkspaceGrant::is_revoked) || self.sender.is_closed() {
            return Err(changed());
        }
        self.sender.send_replace(text.to_string());
        Ok(())
    }

    pub(in crate::host) async fn save(&self, text: &str) -> Result<()> {
        if text.trim().is_empty() {
            return Ok(());
        }
        let (id, rev, req, model, sel, body) = (
            self.session.clone(),
            self.revision.clone(),
            self.request.clone(),
            self.model.clone(),
            self.selection.clone(),
            text.to_owned(),
        );
        local(self.handle.clone(),move |h,c|{
            let project:String=c.query_row("SELECT project FROM studio_sessions_v1 WHERE id=? AND revision=? AND pending=? AND model=? AND archived=0",
                params![id,rev,req,model],|r|r.get(0)).optional().map_err(storage)?.ok_or_else(changed)?;
            access(h,c,&project)?;
            ensure(c.execute("INSERT OR REPLACE INTO studio_partial_v1 VALUES(?,?,?,?,?,?)",params![id,rev,req,model,sel,body]).map_err(storage)?)
        }).await
    }
    pub(in crate::host) async fn invalidate(&self) -> Result<()> {
        self.sender.send_replace(String::new());
        let (id, req) = (self.session.clone(), self.request.clone());
        local(self.handle.clone(), move |_, c| {
            c.execute(
                "DELETE FROM studio_partial_v1 WHERE session=? AND request=?",
                params![id, req],
            )
            .map_err(storage)?;
            Ok(())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn prefix_is_explicitly_recovered_once_and_never_a_complete_answer() {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().unwrap()).unwrap();
        let c = db(dir.path()).unwrap();
        let id = insert(&c, "personal", "draft").unwrap();
        let m = format!("https:{}:{}", Uuid::new_v4(), "f".repeat(64));
        let first = read(&c, &id).unwrap();
        let req = key();
        let context = StudioContext {
            protocol: "chat_completions".into(),
            ordinals: vec![],
            output_limit: 2048,
        };
        let (rev, _) = reserve(
            &c,
            &id,
            &first.head.revision,
            &req,
            &m,
            "long question",
            &context,
        )
        .unwrap();
        c.execute(
            "INSERT INTO studio_partial_v1 VALUES(?,?,?,?,?,?)",
            params![
                id,
                rev,
                req,
                m,
                serde_json::to_string(&context).unwrap(),
                "只收到一部分"
            ],
        )
        .unwrap();
        drop(c);
        let c = db(dir.path()).unwrap();
        let room = read(&c, &id).unwrap();
        assert!(room.head.unconfirmed && room.turns.is_empty());
        assert_eq!(room.interrupted_text.as_deref(), Some("只收到一部分"));
        retain(&c, &room).unwrap();
        assert!(retain(&c, &room).is_err());
        let room = read(&c, &id).unwrap();
        assert!(!room.head.unconfirmed && room.interrupted_text.is_none());
        assert_eq!(room.turns.len(), 1);
        assert_eq!(
            room.turns[0].usage.as_ref().unwrap().selection.protocol,
            format!("partial:{m}")
        );
    }
}
