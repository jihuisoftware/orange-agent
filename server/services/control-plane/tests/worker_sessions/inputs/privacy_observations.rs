use std::net::SocketAddr;
use tokio::io::{BufReader, Lines};
use tokio::process::ChildStderr;

#[derive(Default)]
pub(super) struct Counts {
    pub http: u64,
    pub assignments: u64,
    pub job_links: Vec<String>,
    pub assignment_links: Vec<(String, String, String)>,
}

pub(super) const CONTENT: [&str; 3] = [
    "private-fixture@example.test",
    "Say a short greeting. Contact:",
    "Please greet private-fixture",
];

fn private(value: &str, secrets: &[String]) -> bool {
    CONTENT.iter().any(|m| value.contains(m)) || secrets.iter().any(|m| value.contains(m))
}

pub(super) async fn observe_logs(
    mut lines: Lines<BufReader<ChildStderr>>,
    secrets: Vec<String>,
) -> Counts {
    let mut counts = Counts::default();
    while let Some(line) = lines.next_line().await.expect("read test API diagnostics") {
        assert!(
            !private(&line, &secrets),
            "private fixture data entered API diagnostics"
        );
        if !line.starts_with('{') {
            continue;
        }
        let row: serde_json::Value = serde_json::from_str(&line).expect("structured diagnostic");
        let fields = row.as_object().expect("diagnostic object");
        assert!(
            fields.keys().all(|k| matches!(
                k.as_str(),
                "event"
                    | "role"
                    | "request_id"
                    | "status"
                    | "job"
                    | "attempt"
                    | "node"
                    | "reservation"
                    | "dropped_before"
            )),
            "unapproved diagnostic field"
        );
        assert!(
            row["request_id"]
                .as_str()
                .is_some_and(|id| uuid::Uuid::parse_str(id).is_ok())
        );
        assert_eq!(row["dropped_before"], 0, "missing diagnostic observations");
        for key in ["job", "attempt", "node", "reservation"] {
            if let Some(value) = fields.get(key) {
                assert!(
                    value.as_str().is_some_and(orange_protocol::valid_digest),
                    "unredacted operational link"
                );
            }
        }
        match row["event"].as_str() {
            Some("http_completed") => {
                assert_eq!(row["role"], "user");
                assert!(
                    row["status"]
                        .as_u64()
                        .is_some_and(|n| (100..600).contains(&n))
                );
                if let Some(job) = row["job"].as_str() {
                    assert!(counts.job_links.len() < 256);
                    counts.job_links.push(job.to_owned());
                }
                assert!(fields.get("reservation").is_none());
                counts.http += 1;
            }
            Some("assignment_committed") => {
                assert_eq!(row["role"], "worker_gateway");
                assert!(counts.assignment_links.len() < 256);
                counts.assignment_links.push((
                    row["job"].as_str().expect("job digest").to_owned(),
                    row["attempt"].as_str().expect("attempt digest").to_owned(),
                    row["reservation"]
                        .as_str()
                        .expect("reservation digest")
                        .to_owned(),
                ));
                counts.assignments += 1;
            }
            _ => panic!("unexpected diagnostic event type"),
        }
    }
    counts
}

pub(super) async fn verify_metrics(address: SocketAddr, secrets: &[String]) {
    assert!(address.ip().is_loopback());
    let text = reqwest::Client::builder()
        .no_proxy()
        .build()
        .expect("local metrics client")
        .get(format!("http://{address}/metrics"))
        .send()
        .await
        .expect("metrics read")
        .error_for_status()
        .expect("live observer")
        .text()
        .await
        .expect("prometheus");
    assert!(
        text.lines()
            .any(|line| line.starts_with("orange_http_responses_total{")),
        "metrics had no positive control"
    );
    assert!(
        !private(&text, secrets),
        "private fixture data entered metrics"
    );
}
