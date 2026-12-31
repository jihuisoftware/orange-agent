//! Keep ownership of the model child outside the network node's failure domain.
//! The only IPC endpoint is an inherited socket pair. EOF cancels inference;
//! the guard stays alive to reap its own child and persist the stopped receipt.
//! The broker still has to reconcile that receipt and the real engine lease.
use super::*;
use std::{
    os::{
        fd::{AsFd, OwnedFd},
        unix::net::UnixStream as LocalSocket,
    },
    process::Stdio,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::UnixStream,
    process::Command,
};

const INPUT: usize = 64 * 1024;
const OUTPUT: usize = 200 * 1024;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Invocation {
    engine: PathBuf,
    config: Config,
    question: Question,
    baseline: Option<u32>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Outcome {
    id: String,
    answer: Option<String>,
    stopped: bool,
    fault: Option<Fault>,
}

impl Outcome {
    #[cfg(test)]
    fn accepted(self, id: &str, cancelled: bool) -> Result<Option<String>> {
        self.checked(id, cancelled, false)
    }
    fn checked(self, id: &str, cancelled: bool, interactive: bool) -> Result<Option<String>> {
        if self.id != id
            || !self.stopped
            || (self.answer.is_some()
                && self.fault.is_some()
                && !(interactive && self.fault == Some(Fault::OutputLimit)))
            || self
                .answer
                .as_ref()
                .is_some_and(|s| s.len() > 32768 || s.trim().is_empty())
        {
            return Err(Error::Busy);
        }
        Ok(if cancelled { None } else { self.answer })
    }
}

async fn send<T: Serialize>(
    mut writer: impl AsyncWrite + Unpin,
    value: &T,
    limit: usize,
) -> Result<()> {
    let bytes = serde_json::to_vec(value).map_err(|_| Error::Config)?;
    if bytes.len() > limit {
        return Err(Error::Config);
    }
    writer.write_u32(bytes.len() as u32).await?;
    writer.write_all(&bytes).await?;
    Ok(())
}

async fn receive<T: serde::de::DeserializeOwned>(
    mut reader: impl AsyncRead + Unpin,
    limit: usize,
) -> Result<T> {
    let size = reader.read_u32().await? as usize;
    if !(1..=limit).contains(&size) {
        return Err(Error::Config);
    }
    let mut data = vec![0; size];
    reader.read_exact(&mut data).await?;
    serde_json::from_slice(&data).map_err(|_| Error::Config)
}

#[derive(Serialize, Deserialize)]
#[serde(untagged)]
enum Frame {
    Final(Outcome),
    Prefix(String),
}

#[cfg(test)]
async fn reply(reader: impl AsyncRead + Unpin) -> Result<Outcome> {
    read_frames(reader, watch::channel(String::new()).0).await
}

async fn read_frames(
    mut reader: impl AsyncRead + Unpin,
    preview: watch::Sender<String>,
) -> Result<Outcome> {
    let result = loop {
        match receive(&mut reader, OUTPUT).await? {
            Frame::Final(outcome) => break outcome,
            Frame::Prefix(s) => {
                if s.len() > 32768 || !s.starts_with(preview.borrow().as_str()) {
                    return Err(Error::Config);
                }
                preview.send_replace(s);
            }
        }
    };
    if reader.read(&mut [0u8; 1]).await? != 0 {
        return Err(Error::Config);
    }
    Ok(result)
}

#[derive(Clone)]
pub(super) struct Engine {
    root: PathBuf,
    owner: Arc<File>,
}

impl Engine {
    pub(super) fn new(root: PathBuf, owner: File) -> Self {
        Self {
            root,
            owner: Arc::new(owner),
        }
    }

    pub(super) async fn run(
        &self,
        config: Config,
        question: Question,
        rx: watch::Receiver<bool>,
        baseline: Option<u32>,
        preview: watch::Sender<String>,
    ) -> Inference {
        if *rx.borrow() || rx.has_changed().is_err() {
            return (None, true, None);
        }
        let job = Invocation {
            engine: self.root.clone(),
            config,
            question,
            baseline,
        };
        self.exchange(job, rx, preview)
            .await
            .unwrap_or((None, false, None))
    }

    async fn exchange(
        &self,
        job: Invocation,
        mut rx: watch::Receiver<bool>,
        preview: watch::Sender<String>,
    ) -> Result<Inference> {
        let (parent, child) = LocalSocket::pair()?;
        parent.set_nonblocking(true)?;
        let stream = UnixStream::from_std(parent)?;
        let mut process = Command::new(std::env::current_exe()?)
            .arg("--personal-inference")
            .env_clear()
            .process_group(0)
            .stdin(Stdio::from(OwnedFd::from(child)))
            // FD 1 carries a duplicate of the node lock, never a log stream.
            // A replacement node cannot start during a parent-loss drain.
            .stdout(Stdio::from(self.owner.try_clone()?))
            .stderr(Stdio::null())
            .kill_on_drop(false)
            .spawn()?;
        let (read, mut write) = stream.into_split();
        let communication = async {
            send(&mut write, &job, INPUT).await?;
            let mut receipt = std::pin::pin!(read_frames(read, preview));
            tokio::select! {
                biased;
                _ = rx.changed() => {
                    write.shutdown().await?;
                    receipt.await
                }
                value = &mut receipt => value,
            }
        };
        // Lost or malformed acknowledgements quarantine the grant. Never
        // terminate a guard that may still be finishing a child shutdown.
        let interactive = job.question.purpose == super::INTERACTIVE;
        let seconds = if interactive && job.question.max_tokens > 2048 {
            640
        } else if interactive {
            340
        } else {
            270
        };
        let reply = timeout(Duration::from_secs(seconds), communication).await;
        drop(write);
        let exit = timeout(Duration::from_secs(15), process.wait())
            .await
            .map_err(|_| Error::Busy)??;
        let outcome = reply.map_err(|_| Error::Busy)??;
        if !exit.success() {
            return Err(Error::Busy);
        }
        let cancelled = *rx.borrow();
        let fault = if cancelled { None } else { outcome.fault };
        Ok((
            outcome.checked(&job.question.id, cancelled, interactive)?,
            true,
            fault,
        ))
    }
}

fn validate_owner(engine: &Path, owner: &File) -> Result<()> {
    let root = engine.parent().ok_or(Error::Config)?;
    if !engine.is_absolute()
        || engine.file_name() != Some("engine".as_ref())
        || engine.canonicalize()? != engine
    {
        return Err(Error::Config);
    }
    let uid = rustix::process::geteuid().as_raw();
    for path in [root, engine] {
        let meta = path.symlink_metadata()?;
        if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o077 != 0 {
            return Err(Error::Config);
        }
    }
    let expected = root.join("node.lock").symlink_metadata()?;
    let inherited = owner.metadata()?;
    if !expected.is_file()
        || expected.uid() != uid
        || expected.nlink() != 1
        || expected.mode() & 0o077 != 0
        || (expected.dev(), expected.ino()) != (inherited.dev(), inherited.ino())
    {
        return Err(Error::Denied);
    }
    // An independent open must conflict, while the inherited open file
    // description must still own the lock. Merely passing a file is insufficient.
    let probe = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(root.join("node.lock"))?;
    if !matches!(probe.try_lock(), Err(std::fs::TryLockError::WouldBlock)) {
        return Err(Error::Denied);
    }
    owner.try_lock().map_err(|_| Error::Busy)
}

pub async fn inference_guard() -> Result<()> {
    let inherited = File::from(io::stdout().as_fd().try_clone_to_owned()?);
    let socket = LocalSocket::from(io::stdin().as_fd().try_clone_to_owned()?);
    if !socket.peer_addr()?.is_unnamed() || !socket.local_addr()?.is_unnamed() {
        return Err(Error::Denied);
    }
    socket.set_nonblocking(true)?;
    let mut stream = UnixStream::from_std(socket)?;
    let job = timeout(
        Duration::from_secs(10),
        receive::<Invocation>(&mut stream, INPUT),
    )
    .await
    .map_err(|_| Error::Denied)??;
    validate_owner(&job.engine, &inherited)?;
    job.config.validate_model()?;
    if !job.question.valid_submission()
        || !job.config.accepts(&job.question)
        || job.baseline.is_some() != job.config.nvidia.is_some()
        || !job.config.executable.is_absolute()
        || !job.config.model.is_absolute()
        || !hex64(&job.config.executable_sha256)
    {
        return Err(Error::Config);
    }
    let id = job.question.id.clone();
    let (cancel, rx) = watch::channel(false);
    let (preview, mut prefixes) = watch::channel(String::new());
    let mut work = std::pin::pin!(infer(
        job.config,
        job.engine,
        job.question,
        rx,
        job.baseline,
        preview
    ));
    let mut forwarding = true;
    let (answer, stopped, fault) = loop {
        tokio::select! {
            biased;
            // EOF, read errors and extra input are all termination signals.
            _ = stream.read_u8() => {
                cancel.send_replace(true);
                let (_,stopped,_) = work.await;
                break (None, stopped,None)
            }
            outcome = &mut work => break outcome,
            update = prefixes.changed(), if forwarding => {
                if update.is_err() {forwarding=false;continue;}
                let text=prefixes.borrow_and_update().clone();
                if !text.is_empty() && text.len()<=32768 &&
                    !matches!(timeout(Duration::from_secs(2),send(&mut stream,&text,OUTPUT)).await, Ok(Ok(()))) {
                    cancel.send_replace(true);
                    let _=work.await;
                    return Err(Error::Busy)
                }
            }
        }
    };
    send(
        &mut stream,
        &Outcome {
            id,
            answer,
            stopped,
            fault,
        },
        OUTPUT,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn receipt() -> Outcome {
        Outcome {
            id: "one".into(),
            answer: Some("private".into()),
            stopped: true,
            fault: None,
        }
    }

    #[tokio::test]
    async fn reject_truncated_oversize_and_multiple_replies() {
        let mut data = vec![];
        send(&mut data, &receipt(), OUTPUT).await.expect("frame");
        assert!(reply(&data[..]).await.is_ok());
        assert!(reply(&data[..data.len() - 1]).await.is_err());
        assert!(reply(&u32::MAX.to_be_bytes()[..]).await.is_err());
        assert!(reply(&[0u8; 4][..]).await.is_err());
        send(&mut data, &receipt(), OUTPUT).await.expect("second");
        assert!(reply(&data[..]).await.is_err());
        assert!(send(&mut data, &receipt(), 1).await.is_err());
    }

    #[test]
    fn no_unconfirmed_stale_or_cancelled_answer() {
        assert!(receipt().accepted("another", false).is_err());
        assert!(
            Outcome {
                stopped: false,
                ..receipt()
            }
            .accepted("one", false)
            .is_err()
        );
        assert!(
            Outcome {
                answer: Some("x".repeat(32769)),
                ..receipt()
            }
            .accepted("one", false)
            .is_err()
        );
        assert!(
            receipt()
                .accepted("one", true)
                .expect("cancelled")
                .is_none()
        );
        assert_eq!(
            receipt()
                .accepted("one", false)
                .expect("matched")
                .as_deref(),
            Some("private")
        );
    }

    #[test]
    fn only_a_live_duplicate_of_the_node_lock_can_guard_the_private_engine() {
        let tmp = tempfile::tempdir().expect("tmp");
        let root = tmp.path().canonicalize().expect("root");
        let engine = root.join("engine");
        fs::create_dir(&engine).expect("engine");
        for path in [&root, &engine] {
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).expect("mode");
        }
        let lock = root.join("node.lock");
        let owner = private(&lock).expect("owner");
        assert!(validate_owner(&engine, &owner).is_err());
        owner.try_lock().expect("lock");
        let inherited = owner.try_clone().expect("dup");
        assert!(validate_owner(&engine, &private(&lock).expect("other open")).is_err());
        assert!(
            validate_owner(&engine, &private(&root.join("other")).expect("other file")).is_err()
        );
        drop(owner);
        validate_owner(&engine, &inherited).expect("surviving guard");
        assert!(private(&lock).expect("probe").try_lock().is_err());
        drop(inherited);
        private(&lock).expect("probe").try_lock().expect("reusable");
    }
}
