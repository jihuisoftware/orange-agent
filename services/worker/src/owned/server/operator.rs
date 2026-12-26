//! Owner controls are local only and verified against the Unix peer UID.
use super::*;
use serde_json::{Value, json};
use std::os::unix::fs::FileTypeExt;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{UnixListener, UnixStream},
    task::JoinHandle,
};

fn validate(root: &Path) -> Result<()> {
    if root.canonicalize()? != root
        || !root.is_dir()
        || root.metadata()?.uid() != rustix::process::geteuid().as_raw()
        || root.metadata()?.mode() & 0o077 != 0
    {
        return Err(Error::Denied);
    }
    Ok(())
}
fn own(stream: &UnixStream) -> Result<()> {
    if stream.peer_cred()?.uid() != rustix::process::geteuid().as_raw() {
        return Err(Error::Denied);
    }
    Ok(())
}

impl Node {
    pub(super) fn issue_offer(&self) -> Result<i64> {
        if self.closing || self.store.paused()? {
            return Err(Error::Busy);
        }
        let code = format!(
            "{}{}",
            uuid::Uuid::new_v4().simple(),
            uuid::Uuid::new_v4().simple()
        );
        let expires = now()? + 600;
        self.store.offer(&digest(&code), expires)?;
        if self.offer.try_exists()? {
            private(&self.offer)?;
            fs::remove_file(&self.offer)?
        }
        save(
            &self.offer,
            &Offer {
                protocol: PROTOCOL.into(),
                device: self.store.device.clone(),
                endpoint: self.endpoint.clone(),
                cert_hex: self.certificate.clone(),
                backend: self.config.backend().into(),
                model_sha256: self.config.model_id.digest().into(),
                code,
                expires,
            },
        )?;
        Ok(expires)
    }
    fn manage(&mut self, command: &str) -> Result<Value> {
        if self.closing {
            return Err(Error::Busy);
        }
        match command {
            "status" => Ok(
                json!({"device":self.store.device,"endpoint":self.endpoint,"backend":self.config.backend(),"studio_extra":self.studio.as_ref().map(|x|x.config.model_id.digest()),"model_sha256":self.config.model_id.digest(),
                "peers":self.store.peers()?,"paused":self.store.paused()?,"quarantined":self.quarantined,
                "pool":self.pool_enabled,"pool_nine":self.pool_nine,"workspaces":self.workspace_enabled,"cargo_vm":self.cargo_vm.as_ref().map(|vm|vm.pin()),"rust_vm":self.rust_vm.as_ref().map(|vm|vm.pin()),"workspace_active":self.workspace.is_some(),"active":self.active.as_ref().map(|job|(&job.peer,&job.id))}),
            ),
            "network-open" if !self.store.paused()? => {
                self.network_window = now()? + 300;
                Ok(json!({"expires":self.network_window}))
            }
            "network-status" => {
                let bindings = self.store.links(now()?)?;
                Ok(
                    json!({"window":self.network_window,"bindings":bindings,"path_totals":self.network_totals,"redials":self.store.redials()?}),
                )
            }
            s if s.starts_with("network-export ") => {
                let id = &s["network-export ".len()..];
                let at = now()?;
                if !uuid4(id) || self.store.paused()? || at >= self.network_window {
                    return Err(Error::Denied);
                }
                let request = self
                    .store
                    .links(at)?
                    .into_iter()
                    .find(|r| {
                        r.registration.request_id == id
                            && r.state == "pending"
                            && r.route.is_none()
                            && r.expires > at
                    })
                    .ok_or(Error::Denied)?;
                Ok(json!(request))
            }
            s if s.starts_with("network-retry ") => {
                let id = &s["network-retry ".len()..];
                if !uuid4(id) {
                    return Err(Error::Config);
                }
                self.store.restart_dial(id, now()?)?;
                self.monitor_links = true;
                Ok(json!({"scheduled":id}))
            }
            s if s.starts_with("network-approve ") => {
                let id = &s["network-approve ".len()..];
                link::approve(self, id, false)?;
                Ok(json!({"approved":id}))
            }
            s if s.starts_with("network-approve-adaptive ") => {
                let id = &s["network-approve-adaptive ".len()..];
                link::approve(self, id, true)?;
                Ok(json!({"approved":id}))
            }
            s if s.starts_with("network-confirm ") => {
                let id = &s["network-confirm ".len()..];
                link::confirm_withdrawal(self, id)?;
                Ok(json!({"withdrawn":id}))
            }
            s if s.starts_with("network-revoke ") => {
                let id = &s["network-revoke ".len()..];
                if !uuid4(id) {
                    return Err(Error::Config);
                }
                self.store.end_link(id, false)?;
                Ok(json!({"blocked":id}))
            }
            "pair" => Ok(json!({"expires":self.issue_offer()?,"file":"pair.json"})),
            "pause" | "resume" => {
                let value = command == "pause";
                self.store.pause(value)?;
                self.tickets.invalidate();
                Ok(json!({"paused":value}))
            }
            "stop" => {
                self.closing = true;
                Ok(json!({"stopping":true}))
            }
            _ => {
                let peer = command
                    .strip_prefix("revoke ")
                    .filter(|v| uuid4(v))
                    .ok_or(Error::Config)?;
                self.store.revoke(peer)?;
                self.tickets.invalidate();
                if let Some(w) = &self.workspace
                    && w.peer == peer
                {
                    w.cancel.send_replace(true);
                }
                if let Some(active) = &self.active
                    && active.peer == peer
                {
                    active.cancel.send_replace(true);
                }
                Ok(json!({"revoked":peer}))
            }
        }
    }
}

async fn respond(
    mut socket: UnixStream,
    state: &Shared,
    shutdown: &watch::Sender<bool>,
) -> Result<()> {
    own(&socket)?;
    let mut input = vec![];
    (&mut socket).take(128).read_to_end(&mut input).await?;
    if input.is_empty() || input.len() >= 128 {
        return Err(Error::Config);
    }
    let command = std::str::from_utf8(&input).map_err(|_| Error::Config)?;
    let reply = state.lock()?.manage(command)?;
    if command == "stop" {
        shutdown.send_replace(true);
    }
    socket
        .write_all(&serde_json::to_vec(&reply).map_err(|_| Error::Config)?)
        .await?;
    Ok(())
}
pub(super) fn start(
    root: &Path,
    state: Shared,
    shutdown: watch::Sender<bool>,
) -> Result<JoinHandle<()>> {
    validate(root)?;
    let path = root.join("owner.sock");
    match path.symlink_metadata() {
        Ok(meta)
            if meta.file_type().is_socket()
                && meta.uid() == rustix::process::geteuid().as_raw() =>
        {
            // This process holds the exclusive node.lock. Only a stale socket is removable.
            fs::remove_file(&path)?;
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => (),
        _ => return Err(Error::Config),
    }
    let listener = UnixListener::bind(&path)?;
    Ok(tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(20));
        loop {
            tokio::select! {
                conn=listener.accept()=>{
                    let Ok((socket,_))=conn else{break};
                    let _=timeout(Duration::from_secs(3),respond(socket,&state,&shutdown)).await;
                }
                _=interval.tick()=>{
                    let Ok(node)=state.lock() else{break};
                    let Ok(has_offer)=now().and_then(|at|node.store.sweep(at))else{break};
                    if !has_offer && node.offer.exists(){let _=fs::remove_file(&node.offer);}
                }
            }
        }
    }))
}

pub async fn control(root: &Path, command: &str) -> Result<Value> {
    validate(root)?;
    if command.is_empty() || command.len() >= 128 || command.chars().any(char::is_control) {
        return Err(Error::Config);
    }
    timeout(Duration::from_secs(6), async {
        let mut socket = UnixStream::connect(root.join("owner.sock")).await?;
        own(&socket)?;
        socket.write_all(command.as_bytes()).await?;
        socket.shutdown().await?;
        let mut data = vec![];
        socket.take(262144).read_to_end(&mut data).await?;
        serde_json::from_slice(&data).map_err(|_| Error::Denied)
    })
    .await
    .map_err(|_| Error::Busy)?
}
