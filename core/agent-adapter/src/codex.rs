//! Pinned CLI, one ephemeral thread per turn. The
//! product does not import the user's Codex profile, account or extensions.
use crate::{
    AdapterError as Error, Candidate, Result,
    gateway::{Gateway, MODEL},
};
use orange_protocol::model::ResponseCandidate;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{io::Read, path::PathBuf, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdout, Command},
    sync::watch,
    time::timeout,
};

// The runtime environment may locate an executable, never authorize new bytes.
// Changing the build pin also rotates Engine::text_profile for saved missions.
const BUILD_PIN: Option<&str> = option_env!("ORANGE_CODEX_BUILD_SHA256");
pub(super) const PIN: &str = match BUILD_PIN {
    Some(value) => value,
    None => "codex-unconfigured",
};
const MAX_FRAME: usize = 1024 * 1024;
const MAX_EVENTS: usize = 256;

pub(super) fn executable() -> Result<PathBuf> {
    if BUILD_PIN.is_none() || PIN.len() != 64 {
        return Err(Error::Unavailable);
    }
    let path = match std::env::var_os("ORANGE_CODEX_BIN") {
        Some(value) => PathBuf::from(value),
        None => {
            let exe = std::env::current_exe().map_err(|_| Error::Unavailable)?;
            let macos = exe.parent().ok_or(Error::Unavailable)?;
            if macos.file_name() != Some(std::ffi::OsStr::new("MacOS")) {
                return Err(Error::Unavailable);
            }
            macos.with_file_name("Helpers").join("codex")
        }
    };
    if !cfg!(all(target_os = "macos", target_arch = "aarch64"))
        || !path.is_absolute()
        || !path.is_file()
    {
        return Err(Error::Unavailable);
    }
    let path = path.canonicalize().map_err(|_| Error::Unavailable)?;
    let mut file = std::fs::File::open(&path).map_err(|_| Error::Unavailable)?;
    let mut hash = Sha256::new();
    let mut buf = [0_u8; 65536];
    loop {
        let n = file.read(&mut buf).map_err(|_| Error::Unavailable)?;
        if n == 0 {
            break;
        }
        hash.update(&buf[..n]);
    }
    if hex::encode(hash.finalize()) != PIN {
        return Err(Error::Unavailable);
    }
    Ok(path)
}

pub(crate) struct Session {
    process: Child,
    output: BufReader<ChildStdout>,
    events: usize,
    pub(crate) thread: Option<String>,
    turn: Option<String>,
    _private: tempfile::TempDir,
}

fn id(value: &Value) -> Result<String> {
    value
        .as_str()
        .filter(|x| {
            !x.is_empty()
                && x.len() <= 128
                && x.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        })
        .map(str::to_owned)
        .ok_or(Error::Protocol)
}

fn check_thread(v: &Value) -> Result<String> {
    if v["model"] != MODEL
        || v["modelProvider"] != "orange"
        || v["approvalPolicy"] != "never"
        || v["sandbox"]["type"] != "readOnly"
        || v["sandbox"]["networkAccess"] != false
        || v["thread"]["ephemeral"] != true
    {
        return Err(Error::Protocol);
    }
    id(&v["thread"]["id"])
}

fn answer(params: &Value, thread: &str, turn: &str) -> Result<String> {
    let t = &params["turn"];
    if params["threadId"] != thread
        || t["id"] != turn
        || t["status"] != "completed"
        || !t["error"].is_null()
    {
        return Err(Error::Protocol);
    }
    let [item] = t["items"].as_array().ok_or(Error::Protocol)?.as_slice() else {
        return Err(Error::Protocol);
    };
    if item["type"] != "agentMessage" {
        return Err(Error::Protocol);
    }
    item["text"]
        .as_str()
        .filter(|text| !text.is_empty() && text.len() <= 16384)
        .map(str::to_owned)
        .ok_or(Error::Protocol)
}

impl Session {
    fn start(bin: PathBuf, url: &str, project: Option<&crate::project::Server>) -> Result<Self> {
        let private = tempfile::Builder::new()
            .prefix("orange-codex-")
            .tempdir()
            .map_err(|_| Error::Unavailable)?;
        let root = private.path();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700))
                .map_err(|_| Error::Unavailable)?;
        }
        let home = root.join("profile");
        let cwd = root.join("empty");
        for dir in [&home, &cwd] {
            std::fs::create_dir(dir).map_err(|_| Error::Unavailable)?;
        }
        let mut profile = include_str!("profile.toml").replace("@ORANGE_LOOPBACK@", url);
        let mut cmd = Command::new(bin);
        cmd.env_clear();
        if let Some(server) = project {
            profile.push_str(&format!(
                r#"
[mcp_servers.orange_project]
url = "{}"
bearer_token_env_var = "ORANGE_PROJECT_TURN"
required = true
startup_timeout_sec = 5
tool_timeout_sec = 5
"#,
                server.url
            ));
            cmd.env("ORANGE_PROJECT_TURN", server.bearer());
        }
        std::fs::write(home.join("config.toml"), profile).map_err(|_| Error::Unavailable)?;
        let mut process = cmd
            .args(["app-server", "--listen", "stdio://"])
            .current_dir(&cwd)
            .env("HOME", &home)
            .env("CODEX_HOME", &home)
            .env("TMPDIR", root)
            .env("PATH", "/usr/bin:/bin")
            .env("NO_PROXY", "127.0.0.1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|_| Error::Unavailable)?;
        let output = BufReader::new(process.stdout.take().ok_or(Error::Disconnected)?);
        Ok(Self {
            process,
            output,
            events: 0,
            thread: None,
            turn: None,
            _private: private,
        })
    }

    async fn send(&mut self, value: Value) -> Result<()> {
        let mut bytes = serde_json::to_vec(&value).map_err(|_| Error::Protocol)?;
        bytes.push(b'\n');
        self.process
            .stdin
            .as_mut()
            .ok_or(Error::Disconnected)?
            .write_all(&bytes)
            .await
            .map_err(|_| Error::Disconnected)
    }
    async fn next(&mut self) -> Result<Value> {
        self.events += 1;
        if self.events > MAX_EVENTS {
            return Err(Error::Protocol);
        }
        let mut bytes = Vec::new();
        loop {
            let chunk = self
                .output
                .fill_buf()
                .await
                .map_err(|_| Error::Disconnected)?;
            if chunk.is_empty() {
                return Err(Error::Disconnected);
            }
            let end = chunk.iter().position(|b| *b == b'\n');
            let n = end.unwrap_or(chunk.len());
            if bytes.len() + n > MAX_FRAME {
                return Err(Error::Protocol);
            }
            bytes.extend_from_slice(&chunk[..n]);
            self.output.consume(n + usize::from(end.is_some()));
            if end.is_some() {
                break;
            }
        }
        let frame: Value = serde_json::from_slice(&bytes).map_err(|_| Error::Protocol)?;
        // This restricted profile cannot approve a tool or service a
        // server-initiated request, even if a newer binary asks for it.
        if !frame.is_object()
            || frame.get("error").is_some()
            || (frame.get("id").is_some() && frame.get("method").is_some())
            || frame["method"] == "error"
        {
            return Err(Error::Protocol);
        }
        if matches!(
            frame["method"].as_str(),
            Some("item/started" | "item/completed")
        ) && !matches!(
            frame["params"]["item"]["type"].as_str(),
            Some("userMessage" | "agentMessage")
        ) {
            return Err(Error::Protocol);
        }
        Ok(frame)
    }
    pub(crate) async fn call(&mut self, number: u32, method: &str, params: Value) -> Result<Value> {
        self.send(json!({"id":number,"method":method,"params":params}))
            .await?;
        loop {
            let mut frame = self.next().await?;
            if let Some(n) = frame.get("id") {
                if *n != number || !frame["result"].is_object() {
                    return Err(Error::Protocol);
                }
                return Ok(frame["result"].take());
            }
            if frame["method"] == "turn/completed" {
                return Err(Error::Protocol);
            }
        }
    }
    pub(crate) async fn start_thread(&mut self) -> Result<()> {
        let init = self
            .call(
                1,
                "initialize",
                json!({"clientInfo":{"name":"orange_agent","version":env!("CARGO_PKG_VERSION")}}),
            )
            .await?;
        if !init["userAgent"].is_string() {
            return Err(Error::Protocol);
        }
        self.send(json!({"method":"initialized"})).await?;
        let thread = self
            .call(
                2,
                "thread/start",
                json!({"model":MODEL,"modelProvider":"orange",
            "approvalPolicy":"never","sandbox":"read-only","ephemeral":true,
            "cwd":self._private.path().join("empty"),
            "baseInstructions":"Answer only with plain text. Do not invoke tools."}),
            )
            .await?;
        self.thread = Some(check_thread(&thread)?);
        Ok(())
    }
    async fn start_turn(&mut self, question: &str) -> Result<()> {
        let started = self
            .call(
                3,
                "turn/start",
                json!({"threadId":self.thread,"input":[{"type":"text","text":question}]}),
            )
            .await?;
        self.turn = Some(id(&started["turn"]["id"])?);
        Ok(())
    }
    async fn completion(&mut self) -> Result<String> {
        loop {
            let v = self.next().await?;
            if v.get("id").is_some() {
                return Err(Error::Protocol);
            }
            if v["method"] == "turn/completed" {
                return answer(
                    &v["params"],
                    self.thread.as_deref().ok_or(Error::Protocol)?,
                    self.turn.as_deref().ok_or(Error::Protocol)?,
                );
            }
        }
    }
    async fn shutdown(&mut self, interrupt: bool) {
        if interrupt && self.turn.is_some() {
            let request = json!({"id":4,"method":"turn/interrupt","params":{"threadId":self.thread,"turnId":self.turn}});
            let _ = timeout(Duration::from_millis(250), self.send(request)).await;
        }
        drop(self.process.stdin.take());
        if !matches!(
            timeout(Duration::from_secs(1), self.process.wait()).await,
            Ok(Ok(_))
        ) {
            let _ = self.process.kill().await;
        }
    }
}

// The gateway must see the exact reviewed sequence. Independent substring
// checks would accept reordered rows or unrelated text spliced between them.
fn verify_evidence(question: &str, rows: &[String]) -> Result<()> {
    if rows.is_empty()
        || rows.len() > 6
        || rows.iter().any(|s| s.trim().is_empty())
        || !question.contains(&rows.concat())
    {
        return Err(Error::Protocol);
    }
    Ok(())
}

pub(super) async fn handoff(question: &str, scope: Option<crate::ProjectRead>) -> Result<String> {
    let bin = tokio::task::spawn_blocking(executable)
        .await
        .map_err(|_| Error::Unavailable)??;
    let gateway = Gateway::bind(question).await?;
    let project = match scope {
        Some(value) => Some(crate::project::Server::bind(value).await?),
        None => None,
    };
    let mut session = Session::start(bin, &gateway.url, project.as_ref())?;
    let result = timeout(Duration::from_secs(25), async {
        if let Some(server) = project {
            let rows = server.read(&mut session).await?;
            verify_evidence(question, &rows)?;
        } else {
            session.start_thread().await?;
        }
        session.start_turn(question).await?;
        gateway.handoff(session.completion()).await
    })
    .await
    .unwrap_or(Err(Error::Timeout));
    session.shutdown(true).await;
    result
}

pub(super) async fn run<Fut: Future<Output = Candidate>>(
    question: &str,
    mut cancel: watch::Receiver<bool>,
    scope: Option<crate::ProjectRead>,
    model: impl FnOnce(Vec<String>) -> Fut,
) -> Result<ResponseCandidate> {
    let bin = tokio::task::spawn_blocking(executable)
        .await
        .map_err(|_| Error::Unavailable)??;
    if *cancel.borrow() {
        return Err(Error::Cancelled);
    }
    let gateway = Gateway::bind(question).await?;
    let project = match scope {
        Some(s) => Some(crate::project::Server::bind(s).await?),
        None => None,
    };
    let mut session = Session::start(bin, &gateway.url, project.as_ref())?;
    let result = tokio::select! {
        biased;
        _=cancel.wait_for(|v|*v)=>Err(Error::Cancelled),
        outcome=timeout(Duration::from_secs(110),async {
            let excerpts=timeout(Duration::from_secs(25),async {
                let excerpts=match project{
                    Some(server)=>server.read(&mut session).await?,
                    None=>{session.start_thread().await?;Vec::new()}
                };
                session.start_turn(question).await?;
                Ok::<_,Error>(excerpts)
            }).await.map_err(|_|Error::Timeout)??;
            gateway.exchange(async {model(excerpts).await},session.completion()).await
        })=>outcome.unwrap_or(Err(Error::Timeout)),
    };
    session.shutdown(result.is_err()).await;
    if *cancel.borrow() {
        return Err(Error::Cancelled);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn approved_blocks_remain_contiguous_and_ordered() {
        let rows = vec![
            "1 expr a\nChecks:\n".to_string(),
            "2 expr b\nChecks:\n".to_string(),
        ];
        assert!(verify_evidence(&format!("goal\n{}reply", rows.concat()), &rows).is_ok());
        assert!(verify_evidence(&rows.join("extra"), &rows).is_err());
        assert!(verify_evidence(&format!("{}{}", rows[1], rows[0]), &rows).is_err());
        assert!(verify_evidence(&rows[0], &rows).is_err());
        assert!(verify_evidence("anything", &[]).is_err());
    }

    #[test]
    fn a_runtime_path_cannot_enable_an_unconfigured_build() {
        if BUILD_PIN.is_none() {
            assert!(matches!(executable(), Err(Error::Unavailable)));
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn unexpected_exit_returns_disconnected() {
        let mut session = Session::start(
            PathBuf::from("/usr/bin/false"),
            "http://127.0.0.1:1/v1",
            None,
        )
        .expect("spawn");
        let outcome = timeout(Duration::from_secs(3), session.start_thread())
            .await
            .expect("bounded");
        session.shutdown(true).await;
        assert!(matches!(outcome, Err(Error::Disconnected)));
    }
    #[test]
    fn reject_weaker_thread_policy() {
        let mut t = json!({"model":MODEL,"modelProvider":"orange","thread":{"id":"session","ephemeral":true},
            "sandbox":{"type":"readOnly","networkAccess":false},"approvalPolicy":"never"});
        assert_eq!(check_thread(&t).expect("bound thread"), "session");
        t["sandbox"]["networkAccess"] = json!(true);
        assert!(check_thread(&t).is_err());
        t["sandbox"]["networkAccess"] = json!(false);
        t["thread"]["ephemeral"] = json!(false);
        assert!(check_thread(&t).is_err());
    }
    #[test]
    fn wrong_turn_partial_or_tool_completion_rejected() {
        let mut event = json!({"threadId":"t","turn":{"id":"u","status":"completed","items":[{"type":"agentMessage","text":"plain"}]}});
        assert_eq!(answer(&event, "t", "u").expect("bound"), "plain");
        assert!(answer(&event, "t", "other").is_err());
        assert!(answer(&event, "other", "u").is_err());
        event["turn"]["items"][0]["type"] = json!("commandExecution");
        assert!(answer(&event, "t", "u").is_err());
        event["turn"]["items"][0]["type"] = json!("agentMessage");
        event["turn"]["status"] = json!("interrupted");
        assert!(answer(&event, "t", "u").is_err());
    }
}
