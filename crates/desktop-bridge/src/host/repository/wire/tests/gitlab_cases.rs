use super::*;

const PROJECT: &str = "demo%2Fsub%2Frepo";
const ACTIONS: [&str; 6] = [
    "list_projects",
    "read_file",
    "list_issues",
    "read_issue",
    "list_merge_requests",
    "read_merge_request",
];

fn permit(op: &str) -> RepositoryReadReview {
    let mut p = review("list_repositories");
    p.provider = "gitlab".into();
    p.action = op.into();
    p.repositories = vec!["demo/sub/repo".into()];
    match op {
        "read_file" => {
            p.target = "src/lib.rs".into();
            p.revision = "HEAD".into();
        }
        "read_issue" | "read_merge_request" => p.target = "12".into(),
        _ => (),
    }
    p.max_requests = validate(&p).expect("validate test request");
    p
}

fn project() -> Reply {
    (PROJECT,200,json!({"path_with_namespace":"demo/sub/repo","id":71,"visibility":"private","description":"ok"}).to_string())
}

#[test]
fn provider_scope_actions_and_tokens_are_disjoint() {
    assert!(credential("github", true, Some(LAB_SAMPLE.into())).is_err());
    assert!(credential("gitlab", true, Some(SAMPLE.into())).is_err());
    assert!(credential("gitlab", false, Some(LAB_SAMPLE.into())).is_err());
    assert!(credential("gitlab", true, Some(format!("{LAB_SAMPLE}\n"))).is_err());
    assert!(
        credential("gitlab", true, Some(LAB_SAMPLE.into()))
            .expect("check credential format")
            .expect("expected value present")
            .is_sensitive()
    );
    for op in ACTIONS {
        let mut p = permit(op);
        for bad in [
            "file://else",
            "a/b%2Frepo",
            "a/b/../repo",
            "team//repo",
            "repo",
            "owner/.hidden",
            "a/b?x=y",
            "a/x#1",
            "a/b/",
        ] {
            p.repositories = vec![bad.into()];
            assert!(validate(&p).is_err());
        }
        p.provider = "self-hosted".into();
        p.repositories = vec!["demo/repo".into()];
        assert!(validate(&p).is_err());
    }
    for foreign in [
        "list_repositories",
        "read_pull_request",
        "list_pull_requests",
        "create_issue",
    ] {
        let mut p = permit("list_projects");
        p.action = foreign.into();
        assert!(validate(&p).is_err());
    }
    assert_eq!(gitlab::encode("a/文 件"), "a%2F%E6%96%87%20%E4%BB%B6");
}

#[tokio::test]
async fn all_actions_stop_on_denial_rate_limit_redirect_schema_change_or_timeout() {
    for action in ACTIONS {
        let p = permit(action);
        for (status, expected) in [
            (401, "REPOSITORY_DENIED"),
            (403, "REPOSITORY_DENIED"),
            (404, "REPOSITORY_MISSING"),
            (429, "REPOSITORY_RATE"),
            (301, "REPOSITORY_REDIRECT"),
            (200, "REPOSITORY_SCHEMA"),
            (200, "REPOSITORY_TIMEOUT"),
        ] {
            let (mut s, server) = serve_provider(
                "gitlab",
                vec![(PROJECT, status, "{}".into())],
                expected == "REPOSITORY_TIMEOUT",
            );
            let err = execute(&mut s, &p)
                .await
                .expect_err("reject invalid repository request");
            assert_eq!(err.code, expected);
            assert_eq!(s.requests, 1);
            server.join().expect("join test server");
        }
    }
}

#[tokio::test]
async fn projects_and_iids_bind_to_one_namespace() {
    let mut p = permit("list_projects");
    let (mut s, server) = serve_provider("gitlab", vec![project()], false);
    let result = execute(&mut s, &p).await.expect("read repository fixture");
    assert_eq!(result.records[0].state, "private");
    assert_eq!(result.provider, "gitlab");
    server.join().expect("join test server");
    p = permit("read_issue");
    let item = json!({"iid":12,"id":345,"project_id":71,"title":"One","state":"opened","description":"body",
        "web_url":"https://gitlab.com/demo/sub/repo/-/work_items/12"});
    for (key, value) in [
        ("iid", json!(345)),
        ("project_id", json!(77)),
        ("web_url", json!("https://gitlab.com/else/repo/-/issues/12")),
        (
            "web_url",
            json!("https://gitlab.com/demo/sub/repo/-/merge_requests/12"),
        ),
        ("description", json!(LAB_SAMPLE)),
    ] {
        let mut changed = item.clone();
        changed[key] = value;
        let (mut s, server) = serve_provider(
            "gitlab",
            vec![project(), ("71/issues/12", 200, changed.to_string())],
            false,
        );
        assert_eq!(
            execute(&mut s, &p)
                .await
                .expect_err("reject invalid repository request")
                .code,
            "REPOSITORY_SCHEMA"
        );
        server.join().expect("join test server");
    }
    let (mut s, server) = serve_provider(
        "gitlab",
        vec![project(), ("71/issues/12", 200, item.to_string())],
        false,
    );
    let r = execute(&mut s, &p).await.expect("read repository fixture");
    assert_eq!(r.records[0].number, 12);
    assert_eq!(r.records[0].text, "body");
    server.join().expect("join test server");
}

#[tokio::test]
async fn pagination_uses_approved_page_and_ignores_external_link_target() {
    for (op, route, part) in [
        (
            "list_merge_requests",
            "71/merge_requests?state=opened&per_page=10&page=2",
            "merge_requests",
        ),
        (
            "list_issues",
            "71/issues?state=opened&per_page=10&page=2",
            "issues",
        ),
        (
            "read_merge_request",
            "71/merge_requests/12",
            "merge_requests",
        ),
    ] {
        let mut p = permit(op);
        let detail = op.starts_with("read");
        if !detail {
            p.page = 2;
        }
        let item = json!({"iid":12,"project_id":71,"title":"One","state":"opened","description":"body",
            "web_url":format!("https://gitlab.com/demo/sub/repo/-/{part}/12")});
        let payload = if detail { item } else { json!([item]) };
        let (mut s, server) = serve_provider(
            "gitlab",
            vec![project(), (route, 200, payload.to_string())],
            false,
        );
        let result = execute(&mut s, &p).await.expect("read repository fixture");
        assert_eq!(result.records[0].number, 12);
        assert_eq!(result.has_next, !detail);
        assert_eq!(s.requests, 2);
        server.join().expect("join test server");
    }
}

#[tokio::test]
async fn file_is_bound_to_sha256_blob_mode_and_commit() {
    let p = permit("read_file");
    let blob = "ce013625030ba8dba906f756967f9e9ca394464a";
    let data = json!({"file_path":"src/lib.rs","size":6,"ref":"HEAD","encoding":"base64",
        "content":STANDARD.encode("hello\n"),"blob_id":blob,"commit_id":"1".repeat(40),
        "content_sha256":hex::encode(Sha256::digest(b"hello\n"))});
    for mode in ["100644", "120000", "160000", "corrupt", "other-blob"] {
        let mut file = data.clone();
        if mode == "corrupt" {
            file["content_sha256"] = json!("0".repeat(64));
        }
        let entry = json!({"id":if mode=="other-blob"{"bad"}else{blob},"type":"blob","path":"src/lib.rs",
            "mode":if mode=="corrupt"{"100644"}else{mode}});
        let (mut s, server) = serve_provider(
            "gitlab",
            vec![
                project(),
                (
                    "71/repository/files/src%2Flib.rs?ref=HEAD",
                    200,
                    file.to_string(),
                ),
                (
                    "71/repository/tree?ref=1111111111111111111111111111111111111111&per_page=100&page=1&path=src",
                    200,
                    "[]".into(),
                ),
                (
                    "71/repository/tree?ref=1111111111111111111111111111111111111111&per_page=100&page=2&path=src",
                    200,
                    json!([entry]).to_string(),
                ),
            ],
            false,
        );
        let result = execute(&mut s, &p).await;
        if mode == "100644" {
            assert_eq!(
                result.expect("read verified file").records[0].text,
                "hello\n"
            )
        } else {
            assert!(result.is_err())
        }
        assert_eq!(s.requests, 4);
        server.join().expect("join test server");
    }
}

#[tokio::test]
async fn switching_provider_revokes_pending_and_inflight_authority() {
    for op in ACTIONS {
        let mut s = Registry::default();
        s.replace(permit(op));
        let (_, mut rx) = s.start("approval", "bound").expect("start reviewed read");
        let mut next = review("list_repositories");
        next.id = "new".into();
        s.replace(next);
        assert!(rx.changed().await.is_err());
        assert!(s.finish("approval").is_err());
        assert!(s.start("approval", "bound").is_err());
        s.clear("approval");
        assert!(s.start("new", "bound").is_ok());
    }
}
