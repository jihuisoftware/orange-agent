//! Count actual HTTP requests at the private transport boundary. These are
//! failure fixtures and never count as a run of a real model.
#![cfg(unix)]
use orange_model_runtime::{
    GenerateRequest, Message, ModelError, Role,
    llama::{GenerationStage as Stage, LlamaClient},
};
use std::{
    io::{Read, Write},
    os::unix::{fs::PermissionsExt, net::UnixListener},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::sync::watch;

struct Fixture {
    client: LlamaClient,
    _temp: tempfile::TempDir,
    inputs: Arc<AtomicUsize>,
    submits: Arc<AtomicUsize>,
    stop: std::sync::mpsc::Sender<()>,
    thread: Option<std::thread::JoinHandle<()>>,
}
fn request() -> GenerateRequest {
    GenerateRequest {
        invocation_id: "test-id".into(),
        model_version: "test-model".into(),
        messages: vec![Message::plain(Role::User, "do-not-log-123".into())],
        tools: vec![],
        max_output_tokens: 64,
    }
}
fn reply(code: u16, mime: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 {code} reply\r\nContent-Type: {mime}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
}
fn count() -> String {
    reply(200, "application/json", r#"{"input_tokens":5}"#)
}
impl Fixture {
    fn new(counts: Vec<String>, reply: String) -> Self {
        let dir = tempfile::tempdir_in(std::env::temp_dir().canonicalize().expect("temp"))
            .expect("private");
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .expect("permissions");
        let path = dir.path().join("m");
        let listener = UnixListener::bind(&path).expect("fixture");
        listener.set_nonblocking(true).expect("nonblocking");
        let client = LlamaClient::private_socket(&path, "k".repeat(32), "test-model".into(), 256)
            .expect("client");
        let inputs = Arc::new(AtomicUsize::new(0));
        let submits = Arc::new(AtomicUsize::new(0));
        let (i, s) = (inputs.clone(), submits.clone());
        let (stop, rx) = std::sync::mpsc::channel();
        let thread = std::thread::spawn(move || {
            while rx.try_recv().is_err() {
                let Ok((mut stream, _)) = listener.accept() else {
                    std::thread::sleep(Duration::from_millis(2));
                    continue;
                };
                stream.set_nonblocking(false).expect("blocking");
                stream
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .expect("timeout");
                let mut raw = vec![];
                let mut buffer = [0; 2048];
                loop {
                    let n = stream.read(&mut buffer).expect("request");
                    assert_ne!(n, 0);
                    raw.extend_from_slice(&buffer[..n]);
                    assert!(raw.len() < 16384);
                    let Some(end) = raw.windows(4).position(|v| v == b"\r\n\r\n") else {
                        continue;
                    };
                    let headers = String::from_utf8_lossy(&raw[..end]).to_ascii_lowercase();
                    let len = headers
                        .lines()
                        .find_map(|v| v.strip_prefix("content-length: "))
                        .expect("body")
                        .parse::<usize>()
                        .expect("length");
                    if raw.len() >= end + 4 + len {
                        break;
                    }
                }
                let answer = if raw.starts_with(b"POST /v1/chat/completions/input_tokens ") {
                    &counts[i.fetch_add(1, Ordering::SeqCst)]
                } else {
                    assert!(raw.starts_with(b"POST /v1/chat/completions "));
                    s.fetch_add(1, Ordering::SeqCst);
                    &reply
                };
                let _ = stream.write_all(answer.as_bytes());
            }
        });
        Self {
            client,
            _temp: dir,
            inputs,
            submits,
            stop,
            thread: Some(thread),
        }
    }
    fn counts(&self, pre: usize, sub: usize) {
        assert_eq!(self.inputs.load(Ordering::SeqCst), pre);
        assert_eq!(self.submits.load(Ordering::SeqCst), sub);
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.stop.send(());
        if let Some(t) = self.thread.take() {
            t.join().expect("fixture thread");
        }
    }
}

#[tokio::test]
async fn transient_preflight_and_explicit_admission_send_one_generation() {
    let body = "data: {\"id\":\"fixture\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ready\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    let f = Fixture::new(
        vec![reply(503, "application/json", "private"), count()],
        reply(200, "text/event-stream", body),
    );
    let q = request();
    let first = f.client.prepare(&q).await.err().expect("unready");
    assert_eq!((first.stage, first.status), (Stage::Input, Some(503)));
    assert!(first.transient_input());
    assert!(!format!("{first:?}").contains("private"));
    f.counts(1, 0);
    let prepared = f.client.prepare(&q).await.expect("ready");
    assert_eq!(prepared.input_tokens(), 5);
    f.counts(2, 0);
    let (_keep, rx) = watch::channel(false);
    assert_eq!(prepared.submit(rx).await.expect("response").text, "ready");
    f.counts(2, 1);
}

#[tokio::test]
async fn bad_preflight_and_withdrawn_permission_never_dispatch() {
    for response in [
        reply(403, "application/json", "secret"),
        reply(429, "application/json", "{}"),
        reply(200, "application/json", r#"{"input_tokens":220}"#),
        reply(200, "application/json", "bad"),
    ] {
        let f = Fixture::new(vec![response], String::new());
        let q = request();
        let err = f.client.prepare(&q).await.err().expect("refused");
        assert_eq!(err.stage, Stage::Input);
        assert!(!err.transient_input());
        f.counts(1, 0);
    }
    let f = Fixture::new(vec![count()], String::new());
    let q = request();
    let prepared = f.client.prepare(&q).await.expect("prepared");
    let (_keep, rx) = watch::channel(true);
    assert!(matches!(
        prepared.submit(rx).await.expect_err("cancelled").cause,
        ModelError::Cancelled
    ));
    f.counts(1, 0);
}

#[tokio::test]
async fn no_replay_on_http_error_lost_reply_or_truncated_stream() {
    let cases=[
      (reply(503,"application/json","sensitive-body"),Stage::Submission,Some(503)),
      (String::new(),Stage::Submission,None),
      ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 410\r\n\r\ndata: ".into(),Stage::Stream,Some(200)),
      (reply(200,"text/event-stream","data: {\"id\":\"a\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"sensitive-partial\"},\"finish_reason\":null}]}\n\n"),Stage::Completion,Some(200)),
    ];
    for (response, stage, status) in cases {
        let f = Fixture::new(vec![count()], response);
        let q = request();
        let ready = f.client.prepare(&q).await.expect("admission");
        let (_keep, rx) = watch::channel(false);
        let error = ready.submit(rx).await.expect_err("no final reply");
        assert_eq!((error.stage, error.status), (stage, status));
        assert!(!error.transient_input());
        assert!(!format!("{error:?}").contains("sensitive"));
        assert!(!format!("{error}").contains("do-not-log"));
        f.counts(1, 1);
    }
}
