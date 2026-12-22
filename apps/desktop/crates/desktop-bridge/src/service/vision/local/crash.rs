//! Explicit test-only 0.5B process acceptance. The coordinator owns the
//! disposable Rust parent. It never sends a signal to a recovered numeric PID.
use super::*;
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    path::PathBuf,
    thread,
    time::Instant,
};

fn inputs() -> (PathBuf, PathBuf, PathBuf) {
    let root = PathBuf::from(
        std::env::var_os("ORANGE_VISION_FIXTURE").expect("0.5B CPU fixture required"),
    )
    .canonicalize()
    .unwrap();
    let engine = root.join("build/bin/llama-server");
    io::hash_file(
        &engine,
        "d65c8c8f6ceafff9ba11130ba53e6572e1e0f8f2cc03b3aac6851776f4665a23",
        14314912,
    )
    .unwrap();
    let catalog: Value = serde_json::from_str(include_str!(
        "../../../../../../config/vision-model.lock.json"
    ))
    .unwrap();
    let file = |kind: &str| {
        let a = &catalog[kind];
        let path = root.join("smolvlm-500m").join(a["file"].as_str().unwrap());
        let mut f = io::regular(&path, a["bytes"].as_u64().unwrap(), true).unwrap();
        let mut hasher = Sha256::new();
        assert_eq!(f.metadata().unwrap().len(), a["bytes"].as_u64().unwrap());
        let mut buf = vec![0; 1024 * 1024];
        loop {
            let n = f.read(&mut buf).unwrap();
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
        assert_eq!(
            hex::encode(hasher.finalize()),
            a["sha256"].as_str().unwrap()
        );
        path
    };
    (engine, file("model"), file("projector"))
}

fn parent(ipc: &Path, stage: &str) {
    let (engine, model, projection) = inputs();
    let life = Lifetime::begin(ipc).unwrap();
    let path = life.path().unwrap();
    let key = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    let mut owner = launch(life, &engine, ipc, &model, &projection, &path, &key).unwrap();
    let pid = owner.child.id();
    let signal = || {
        fs::write(ipc.join("pid.tmp"), pid.to_string()).unwrap();
        fs::rename(ipc.join("pid.tmp"), ipc.join("pid")).unwrap();
        thread::sleep(Duration::from_secs(30));
        panic!("coordinator did not terminate test parent");
    };
    if stage == "spawn" {
        signal();
    }
    let start = Instant::now();
    loop {
        assert!(start.elapsed() < Duration::from_secs(20));
        if owner.check().unwrap()
            && let Ok(mut conn) = UnixStream::connect(&path)
        {
            conn.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            conn.write_all(b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
                .unwrap();
            let mut status = String::new();
            BufReader::new(conn).read_line(&mut status).unwrap();
            if status.contains(" 200 ") {
                break;
            }
        }
        thread::sleep(Duration::from_millis(30));
    }
    let mut conn = UnixStream::connect(&path).unwrap();
    conn.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    conn.write_all(b"GET /v1/models HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        .unwrap();
    let mut line = String::new();
    BufReader::new(conn).read_line(&mut line).unwrap();
    assert!(line.contains(" 401 "));
    if stage == "run" {
        let mut conn = UnixStream::connect(&path).unwrap();
        conn.set_read_timeout(Some(Duration::from_secs(12)))
            .unwrap();
        let body=serde_json::json!({"model":ALIAS,"max_tokens":192,"temperature":0,"stream":true,
           "messages":[{"role":"user","content":[
          {"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKElEQVR4nO3NsQ0AAAzCMP5/un0CNkuZ41wybXsHAAAAAAAAAAAAxR4yw/wuPL6QkAAAAABJRU5ErkJggg=="}},
          {"type":"text","text":"Describe the image and explain this color in detail. Repeat the word RED twenty times."}]}]}).to_string();
        write!(conn,"POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nAuthorization: Bearer {key}\r\nContent-Length: {}\r\n\r\n{body}",body.len()).unwrap();
        let mut response = BufReader::new(conn.take(65536));
        let mut line = String::new();
        loop {
            line.clear();
            assert!(response.read_line(&mut line).unwrap() > 0);
            if line.starts_with("data: ")
                && line.contains("\"content\":\"")
                && !line.contains("\"content\":\"\"")
            {
                break;
            }
        }
        fs::write(ipc.join("output-seen"), b"1").unwrap();
        signal();
    }
    signal();
}

fn alive(pid: u32) -> bool {
    let ps = Command::new("/bin/ps")
        .args(["-p", &pid.to_string(), "-o", "pid="])
        .output()
        .unwrap();
    if !ps.status.success() {
        assert!(ps.status.code() == Some(1) && ps.stderr.is_empty());
        return false;
    }
    String::from_utf8(ps.stdout).unwrap().trim() == pid.to_string()
}

#[test]
fn parent_loss() {
    if let Some(path) = std::env::var_os("ORANGE_DISPOSABLE_OWNER") {
        parent(
            Path::new(&path),
            &std::env::var("ORANGE_CRASH_STAGE").unwrap(),
        );
        unreachable!()
    }
    for stage in ["spawn", "ready", "run"] {
        let root = tempfile::tempdir_in("/private/tmp").unwrap();
        let ipc = io::directory(&root.path().join("ipc")).unwrap();
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "service::vision::local::crash::parent_loss",
                "--nocapture",
            ])
            .env("ORANGE_DISPOSABLE_OWNER", &ipc)
            .env("ORANGE_CRASH_STAGE", stage)
            .spawn()
            .unwrap();
        let start = Instant::now();
        while !ipc.join("pid").is_file() {
            assert!(
                child.try_wait().unwrap().is_none(),
                "test parent quit before {stage}"
            );
            assert!(start.elapsed() < Duration::from_secs(60));
            thread::sleep(Duration::from_millis(5));
        }
        let pid = fs::read_to_string(ipc.join("pid"))
            .unwrap()
            .parse()
            .unwrap();
        assert!(alive(pid) && lifetime::reserve(&ipc).is_err());
        assert_eq!(ipc.join("output-seen").is_file(), stage == "run");
        let at = Instant::now();
        child.kill().unwrap();
        assert!(!child.wait().unwrap().success());
        while alive(pid) {
            assert!(
                at.elapsed() < Duration::from_secs(10),
                "backend survived {stage}"
            );
            thread::sleep(Duration::from_millis(20));
        }
        let elapsed = at.elapsed().as_millis();
        drop(lifetime::reserve(&ipc).unwrap());
        assert!(!ipc.join("vision-owner-v1.json").exists());
        assert!(
            !fs::read_dir(&ipc)
                .unwrap()
                .filter_map(|v| v.ok())
                .any(|e| e.path().extension().is_some_and(|v| v == "sock"))
        );
        assert_eq!(
            fs::metadata(ipc.join("vision-child-v1.lock"))
                .unwrap()
                .len(),
            0
        );
        println!("VISION_REAP stage={stage} elapsed_ms={elapsed} processGone=true sockets=0");
    }
}
