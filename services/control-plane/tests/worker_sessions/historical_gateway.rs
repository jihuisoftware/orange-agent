//! Launch a verified release binary against the schema it actually shipped.
use super::*;
use std::net::SocketAddr;
use std::path::Path;
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, Command};

pub(super) struct HistoricalGateway {
    child: Child,
    _config: tempfile::NamedTempFile,
    pub(super) port: u16,
}
impl HistoricalGateway {
    #[cfg(any(
        feature = "transcription-input-tests",
        feature = "transcription-observation-tests"
    ))]
    pub(super) async fn start(version: u32, url: &str, artifacts: Option<&Path>) -> Self {
        let (variable, prefix) = match version {
            50 => ("ORANGE_HISTORICAL_GATEWAY_50", "orange_asr_old_"),
            51 => ("ORANGE_HISTORICAL_GATEWAY_51", "orange_audio_old_"),
            _ => panic!("unknown historical gateway"),
        };
        let exe = PathBuf::from(std::env::var_os(variable).expect("verified historical binary"));
        Self::launch(
            &exe,
            url,
            prefix,
            artifacts.map(|path| ("ORANGE_ARTIFACT_ROOT", path)),
        )
        .await
    }

    #[cfg(feature = "prestart-retry-tests")]
    pub(super) async fn start_prestart(exe: &Path, url: &str) -> Self {
        Self::launch(exe, url, "orange_prestart_", None).await
    }

    #[cfg(feature = "fair-dispatch-tests")]
    pub(super) async fn start_before_quota(exe: &Path, url: &str) -> Self {
        Self::launch(exe, url, "orange_dispatch_old_", None).await
    }

    #[cfg(feature = "fair-dispatch-tests")]
    pub(super) async fn start_buyer_dispatch(exe: &Path, url: &str, root: &Path) -> Self {
        Self::launch(
            exe,
            url,
            "orange_worker_suite_",
            Some(("ORANGE_ARTIFACT_ROOT", root)),
        )
        .await
    }

    #[cfg(feature = "fair-dispatch-tests")]
    pub(super) async fn start_before_subject_limit(exe: &Path, url: &str, root: &Path) -> Self {
        Self::launch(
            exe,
            url,
            "orange_model_limit_old_",
            Some(("ORANGE_ARTIFACT_ROOT", root)),
        )
        .await
    }

    pub(super) async fn start_versioned(exe: &Path, url: &str, config: &Path) -> Self {
        Self::launch(
            exe,
            url,
            "orange_worker_suite_",
            Some(("ORANGE_ARTIFACT_S3_CONFIG", config)),
        )
        .await
    }

    async fn launch(exe: &Path, url: &str, prefix: &str, storage: Option<(&str, &Path)>) -> Self {
        Self::launch_mode(exe, url, prefix, storage, false).await
    }

    #[cfg(feature = "scoped-upload-tests")]
    pub(super) async fn start_scoped_output(exe: &Path, url: &str, root: &Path) -> Self {
        Self::launch_mode(
            exe,
            url,
            "orange_worker_suite_",
            Some(("ORANGE_ARTIFACT_ROOT", root)),
            true,
        )
        .await
    }

    async fn launch_mode(
        exe: &Path,
        url: &str,
        prefix: &str,
        storage: Option<(&str, &Path)>,
        output_api: bool,
    ) -> Self {
        let db = reqwest::Url::parse(url).expect("owned database URL");
        assert!(matches!(db.scheme(), "postgres" | "postgresql"));
        assert!(matches!(
            db.host_str(),
            Some("127.0.0.1" | "localhost" | "[::1]")
        ));
        let name = db
            .path()
            .trim_start_matches('/')
            .strip_prefix(prefix)
            .expect("dedicated historical database");
        assert_eq!(name.len(), 32);
        assert!(name.bytes().all(|v| v.is_ascii_hexdigit()));
        let tls =
            PathBuf::from(std::env::var_os("ORANGE_WORKER_TLS_DIR").expect("test TLS directory"))
                .canonicalize()
                .expect("test TLS directory");
        let conf =
            tempfile::NamedTempFile::new_in(&tls).expect("private historical gateway config");
        serde_json::to_writer(conf.as_file(),&serde_json::json!({
            "gateway_instance_id":Uuid::new_v4().to_string(),"server_certificate_file":tls.join("server.pem"),
            "server_key_file":tls.join("server.key"),"client_ca_file":tls.join("ca.pem")
        })).expect("gateway config");
        conf.as_file().sync_all().expect("flush gateway config");
        assert!(exe.is_absolute() && exe.is_file());
        let mut cmd = Command::new(exe);
        cmd.env_clear()
            .env("DATABASE_URL", url)
            .env("ORANGE_ENV", "development")
            .env("ORANGE_WORKER_GATEWAY_CONFIG", conf.path())
            .env("ORANGE_WORKER_GATEWAY_BIND", "127.0.0.1:0")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        if let Some((variable, path)) = storage {
            cmd.env(variable, path);
        }
        let ready_prefix = if output_api {
            cmd.env("ORANGE_ARTIFACT_BYTE_LIMIT", "1048576")
                .env("ORANGE_ARTIFACT_RECORD_LIMIT", "100")
                .env("ORANGE_USER_BIND", "127.0.0.1:0")
                .env(
                    "ORANGE_USER_CONFIG_FILE",
                    std::env::var_os("ORANGE_TEST_USER_CONFIG_FILE").expect("test identity"),
                );
            "Development output Gateway listening on "
        } else {
            "Development standalone Worker mTLS control on "
        };
        let mut child = cmd.spawn().expect("historical gateway");
        let mut lines = BufReader::new(child.stderr.take().expect("readiness")).lines();
        let port = tokio::time::timeout(Duration::from_secs(35), async {
            let mut startup_code = None;
            while let Some(line) = lines.next_line().await.expect("read startup event") {
                if let Ok(event) = serde_json::from_str::<serde_json::Value>(&line)
                    && event["event"] == "startup_failed"
                    && let Some(code) = event["code"].as_str().filter(|s| {
                        s.len() <= 64 && s.bytes().all(|b| b.is_ascii_uppercase() || b == b'_')
                    })
                {
                    startup_code = Some(code.to_owned());
                }
                if let Some(value) = line
                    .strip_prefix(ready_prefix)
                    .and_then(|s| s.split_once(';'))
                    .map(|v| v.0)
                {
                    let address: SocketAddr = value.parse().expect("gateway address");
                    assert!(address.ip().is_loopback() && address.port() != 0);
                    return address.port();
                }
            }
            panic!("historical gateway exited before readiness: {startup_code:?}")
        })
        .await
        .expect("historical gateway startup deadline");
        // Keep the child's log pipe draining for its entire lifetime without echoing configuration.
        tokio::spawn(async move { while let Ok(Some(_)) = lines.next_line().await {} });
        Self {
            child,
            port,
            _config: conf,
        }
    }
    pub(super) async fn stop(mut self) {
        let pid = self
            .child
            .id()
            .expect("live historical gateway")
            .to_string();
        let signal = Command::new("/bin/kill")
            .args(["-INT", &pid])
            .status()
            .await
            .expect("signal owned gateway");
        assert!(signal.success());
        let status = tokio::time::timeout(Duration::from_secs(15), self.child.wait())
            .await
            .expect("historical gateway shutdown deadline")
            .expect("gateway exit");
        assert!(
            status.success(),
            "unexpected historical gateway exit: {status}"
        );
    }
}
