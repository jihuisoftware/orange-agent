use super::*;
use serde_json::json;
use std::io::{Read, Write};
use std::net::TcpListener;

const SAMPLE: &str = "github_pat_only_a_local_fixture_0123456789";
const LAB_SAMPLE: &str = "glpat-local_only_fixture_0123456789";
mod gitlab_cases;
const ALL: [&str; 6] = [
    "list_repositories",
    "read_file",
    "list_issues",
    "read_issue",
    "list_pull_requests",
    "read_pull_request",
];

fn review(action: &str) -> RepositoryReadReview {
    let mut r = RepositoryReadReview {
        provider: "github".into(),
        id: "approval".into(),
        digest: "bound".into(),
        repositories: vec!["demo/repo".into()],
        action: action.into(),
        target: match action {
            "read_file" => "src/lib.rs",
            "read_issue" | "read_pull_request" => "12",
            _ => "",
        }
        .into(),
        revision: if action == "read_file" { "main" } else { "" }.into(),
        page: 1,
        authenticated: true,
        max_requests: 0,
    };
    r.max_requests = validate(&r).expect("validate test request");
    r
}

#[test]
fn exact_scope_only_no_path_or_query_injection() {
    for action in ALL {
        for bad in [
            "a",
            "demo/../mirror",
            "a/.",
            "a/b?tab=c",
            "a/b%2Fhidden",
            "a@x/b",
            "https://api.github.com/a/b",
            "a/b\n",
        ] {
            let mut r = review(action);
            r.repositories = vec![bad.into()];
            assert!(validate(&r).is_err());
        }
        let mut grant = review(action);
        grant.repositories.push("DEMO/Repo".into());
        assert!(validate(&grant).is_err());
    }
    let mut r = review("read_file");
    for bad in [
        "a/../b",
        "a//b",
        "/foo",
        "a/b/",
        "a%2fb",
        "..",
        "README?ref=alt",
        "a\u{202e}rs",
        "a\\b",
        "a/b/c/d/e/f/g/h/i",
    ] {
        r.target = bad.into();
        assert!(validate(&r).is_err());
    }
    for bad in [
        "01",
        "-2",
        "0",
        "1?sort=updated",
        "1/comment",
        "123456789012345",
    ] {
        let mut r = review("read_issue");
        r.target = bad.into();
        assert!(validate(&r).is_err());
    }
    let mut r = review("list_issues");
    r.action = "create_issue".into();
    assert!(validate(&r).is_err());
}

#[test]
fn authenticated_and_anonymous_requests_cannot_change_modes() {
    assert!(
        credential("github", false, None)
            .expect("check credential format")
            .is_none()
    );
    assert!(
        credential("github", true, Some(SAMPLE.into()))
            .expect("check credential format")
            .expect("expected value present")
            .is_sensitive()
    );
    assert!(credential("github", true, None).is_err());
    assert!(credential("github", false, Some(SAMPLE.into())).is_err());
    assert!(credential("github", true, Some(format!("{SAMPLE}\n"))).is_err());
}

#[tokio::test]
async fn permits_expire_and_revoked_requests_cannot_publish() {
    for action in ALL {
        let mut state = Registry::default();
        state.replace(review(action));
        assert!(state.start("approval", "wrong").is_err());
        assert!(state.start("approval", "bound").is_err());
        state.replace(review(action));
        state.pending.as_mut().expect("access pending state").0 = Instant::now() - TTL;
        assert!(state.start("approval", "bound").is_err());
        state.replace(review(action));
        let (_, mut stop) = state
            .start("approval", "bound")
            .expect("start reviewed read");
        assert!(state.start("approval", "bound").is_err());
        state.clear("approval");
        assert!(stop.changed().await.is_err());
        assert!(state.finish("approval").is_err());
        state.store("id".into(), "source");
        state.clear("id");
        assert!(state.consume("id", "source").is_err());
        state.store("id".into(), "source");
        assert!(state.consume("id", "modified").is_err());
        assert!(state.consume("id", "source").is_err());
        state.store("id".into(), "source");
        state.consume("id", "source").expect("use approved excerpt");
        assert!(state.consume("id", "source").is_err());
    }
}

type Reply = (&'static str, u16, String);
fn serve(replies: Vec<Reply>, delay: bool) -> (Session, std::thread::JoinHandle<()>) {
    serve_provider("github", replies, delay)
}

fn serve_provider(
    provider: &'static str,
    replies: Vec<Reply>,
    delay: bool,
) -> (Session, std::thread::JoinHandle<()>) {
    let socket = TcpListener::bind("127.0.0.1:0").expect("bind local test listener");
    let fixture = Some(format!(
        "http://{}",
        socket.local_addr().expect("get test address")
    ));
    let server = std::thread::spawn(move || {
        socket.set_nonblocking(true).expect("set socket mode");
        for (path, status, body) in replies {
            let deadline = Instant::now() + Duration::from_secs(4);
            let mut stream = loop {
                if let Ok((s, _)) = socket.accept() {
                    break s;
                }
                assert!(Instant::now() < deadline, "request missing");
                std::thread::sleep(Duration::from_millis(2));
            };
            stream.set_nonblocking(false).expect("set socket mode");
            stream
                .set_read_timeout(Some(Duration::from_secs(3)))
                .expect("bound request read");
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                let mut b = [0];
                stream.read_exact(&mut b).expect("read test request");
                head.push(b[0]);
                assert!(head.len() < 4096);
            }
            let request = String::from_utf8(head).expect("decode request headers");
            if provider == "gitlab" {
                assert!(request.starts_with(&format!("GET /api/v4/projects/{path} HTTP/1.1\r\n")));
                assert!(request.contains(&format!("private-token: {LAB_SAMPLE}\r\n")));
                assert!(!request.to_ascii_lowercase().contains("authorization:"));
                assert!(
                    !request
                        .to_ascii_lowercase()
                        .contains("x-github-api-version")
                );
            } else {
                assert!(request.starts_with(&format!("GET /repos/demo/repo{path} HTTP/1.1\r\n")));
                assert!(!request.to_ascii_lowercase().contains("private-token:"));
                assert!(request.contains(&format!("Bearer {SAMPLE}\r\n")));
                assert!(
                    request
                        .to_ascii_lowercase()
                        .contains("x-github-api-version: 2026-03-10")
                );
            }
            if delay {
                std::thread::sleep(Duration::from_millis(160));
            }
            let _ = write!(
                stream,
                "HTTP/1.1 {status} Test\r\nContent-Type: application/json\r\nConnection: close\r\nLink: <https://untrusted.invalid/>; rel=\"next\"\r\nLocation: https://untrusted.invalid/\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            );
        }
    });
    let client = Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .timeout(Duration::from_millis(if delay { 80 } else { 2500 }))
        .build()
        .expect("build test client");
    (
        Session {
            provider: provider.into(),
            client,
            authorization: credential(
                provider,
                true,
                Some(
                    if provider == "gitlab" {
                        LAB_SAMPLE
                    } else {
                        SAMPLE
                    }
                    .into(),
                ),
            )
            .expect("check credential format"),
            requests: 0,
            fixture,
        },
        server,
    )
}

fn path(action: &str) -> &'static str {
    match action {
        "list_repositories" => "",
        "read_file" => "/git/trees/main",
        "list_issues" => "/issues?state=open&per_page=10&page=1",
        "read_issue" => "/issues/12",
        "list_pull_requests" => "/pulls?state=open&per_page=10&page=1",
        "read_pull_request" => "/pulls/12",
        _ => unreachable!(),
    }
}

#[tokio::test]
async fn real_http_verbs_and_failures_across_all_six_operations() {
    for action in ALL {
        let r = review(action);
        for (status, code) in [
            (401, "REPOSITORY_DENIED"),
            (403, "REPOSITORY_DENIED"),
            (404, "REPOSITORY_MISSING"),
            (429, "REPOSITORY_RATE"),
            (302, "REPOSITORY_REDIRECT"),
            (200, "REPOSITORY_SCHEMA"),
            (200, "REPOSITORY_TIMEOUT"),
        ] {
            let (mut session, server) = serve(
                vec![(path(action), status, "{}".into())],
                code == "REPOSITORY_TIMEOUT",
            );
            let err = execute(&mut session, &r)
                .await
                .expect_err("reject invalid repository request");
            assert_eq!(err.code, code, "{action}");
            assert_eq!(session.requests, 1);
            server.join().expect("join test server");
        }
    }
}

#[tokio::test]
async fn revoking_a_live_stream_prevents_the_second_repository_read() {
    let socket = TcpListener::bind("127.0.0.1:0").expect("bind local test listener");
    let origin = format!("http://{}", socket.local_addr().expect("get test address"));
    let (seen, confirmed) = tokio::sync::oneshot::channel();
    let (proceed, gate) = std::sync::mpsc::channel();
    let server = std::thread::spawn(move || {
        let (mut stream, _) = socket.accept().expect("accept test client");
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .expect("bound request read");
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            let mut byte = [0];
            stream.read_exact(&mut byte).expect("read test request");
            request.push(byte[0]);
            assert!(request.len() < 4096);
        }
        assert!(request.starts_with(b"GET /repos/demo/repo HTTP/1.1"));
        let body = r#"{"full_name":"demo/repo","private":true,"description":"temporary"}"#;
        write!(stream,"HTTP/1.1 200 OK\r\nContent-Length: {}\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n",body.len()).expect("apply test input");
        seen.send(()).expect("send test signal");
        gate.recv_timeout(Duration::from_secs(3))
            .expect("wait for test signal");
        let _ = stream.write_all(body.as_bytes());
    });
    let mut p = review("list_repositories");
    p.repositories.push("demo/second".into());
    p.max_requests = 2;
    let mut state = Registry::default();
    state.replace(p);
    let (p, stop) = state
        .start("approval", "bound")
        .expect("start reviewed read");
    let mut session = Session {
        provider: "github".into(),
        client: Client::builder()
            .no_proxy()
            .build()
            .expect("build test client"),
        authorization: credential("github", true, Some(SAMPLE.into()))
            .expect("check credential format"),
        requests: 0,
        fixture: Some(origin),
    };
    let cancel = async {
        tokio::time::timeout(Duration::from_secs(3), confirmed)
            .await
            .expect("finish within timeout")
            .expect("expected value present");
        state.clear("approval");
        proceed.send(()).expect("send test signal");
    };
    let (answer, ()) = tokio::join!(guarded_read(stop, execute(&mut session, &p)), cancel);
    assert_eq!(
        answer.expect_err("reject invalid repository request").code,
        "REPOSITORY_STALE"
    );
    assert_eq!(session.requests, 1);
    assert!(state.finish("approval").is_err());
    server.join().expect("join test server");
}

#[tokio::test]
async fn issue_filter_scope_and_paging() {
    let mut issue = json!({"number":12,"title":"Task","state":"open","url":"https://api.github.com/repos/demo/repo/issues/12","body":"Review"});
    let mut pull = issue.clone();
    pull["pull_request"] = json!({});
    let r = review("list_issues");
    let (mut session, server) = serve(
        vec![(path(&r.action), 200, json!([pull, issue]).to_string())],
        false,
    );
    let result = execute(&mut session, &r)
        .await
        .expect("read repository fixture");
    assert_eq!(result.records.len(), 1);
    assert_eq!(result.requests, 1);
    assert!(result.has_next);
    server.join().expect("join test server");
    assert_eq!(
        issue_row("demo/repo", &pull, false, Some(12))
            .expect_err("reject invalid repository request")
            .code,
        "REPOSITORY_IS_PULL"
    );
    issue["url"] = json!("https://api.github.com/repos/other/repo/issues/12");
    assert!(issue_row("demo/repo", &issue, false, Some(12)).is_err());
    assert!(
        repo_row(
            "demo/repo",
            &json!({"private":true,"full_name":"demo/repo","description":null}),
            false
        )
        .is_err()
    );
}

#[tokio::test]
async fn ordinary_text_requires_verified_tree_and_blob() {
    let r = review("read_file");
    let tree = "1".repeat(40);
    let blob = "ce013625030ba8dba906f756967f9e9ca394464a";
    let make = |mode: &str, data: &str| {
        let mut responses=vec![
            ("/git/trees/main",200,json!({"truncated":false,"sha":"2".repeat(40),"tree":[{"path":"src","sha":tree,"mode":"040000","type":"tree"}]}).to_string()),
            ("/git/trees/1111111111111111111111111111111111111111",200,json!({"truncated":false,"sha":tree,"tree":[{"path":"lib.rs","size":6,"sha":blob,"mode":mode,"type":"blob"}]}).to_string())];
        if mode == "100644" {
            responses.push((
                "/git/blobs/ce013625030ba8dba906f756967f9e9ca394464a",
                200,
                json!({"sha":blob,"encoding":"base64","size":6,"content":STANDARD.encode(data)})
                    .to_string(),
            ));
        }
        serve(responses, false)
    };
    for (mode, data, expected) in [
        ("120000", "", "REPOSITORY_FILE"),
        ("160000", "", "REPOSITORY_FILE"),
        ("100644", "wrong\n", "REPOSITORY_SCHEMA"),
        ("100644", "hello\n", "ok"),
    ] {
        let (mut session, server) = make(mode, data);
        let res = execute(&mut session, &r).await;
        if expected == "ok" {
            assert_eq!(res.expect("read verified file").records[0].text, "hello\n")
        } else {
            assert_eq!(
                res.expect_err("reject invalid repository request").code,
                expected
            )
        }
        server.join().expect("join test server");
    }
}
