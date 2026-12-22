use orange_control_plane::{cloud_host::HostTls, store::Store};
use std::{env, error::Error, net::SocketAddr, path::PathBuf};

#[tokio::main]
async fn main() -> std::process::ExitCode {
    orange_control_plane::api_startup::exit(run().await)
}

async fn run() -> Result<(), Box<dyn Error>> {
    if env::var("ORANGE_ENV").as_deref() != Ok("development") {
        return Err("development environment required".into());
    }
    let addr: SocketAddr = env::var("ORANGE_CLOUD_HOST_BIND")
        .unwrap_or_else(|_| "127.0.0.1:43107".into())
        .parse()?;
    if !addr.ip().is_loopback() {
        return Err("development cloud Host gateway must be loopback".into());
    }
    let root = PathBuf::from(
        env::var_os("ORANGE_CLOUD_HOST_TLS_DIR").ok_or("platform Host TLS directory required")?,
    );
    let gateway = HostTls::from_directory(&root)
        .and_then(|tls| tls.configure().map_err(Into::into))
        .map_err(|_| orange_control_plane::api_startup::StartupError {
            code: "HOST_TLS_FILES_INVALID",
            field: "host_tls",
            source: "file",
        })?;
    let store = Store::connect_development(&env::var("DATABASE_URL")?).await?;
    store.prepare_listener_schema().await?;
    let reader = orange_control_plane::artifacts::ArtifactReader::configured(
        store.pool().clone(),
        env::var_os("ORANGE_CLOUD_HOST_ARTIFACT_ROOT"),
        env::var_os("ORANGE_CLOUD_HOST_ARTIFACT_S3_CONFIG"),
    )
    .await?;
    let listener = tokio::net::TcpListener::bind(addr).await?;
    gateway
        .serve(listener, store.pool().clone(), reader.clone(), async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await?;
    if let Some(reader) = reader {
        reader.drain().await?;
    }
    Ok(())
}
