#[cfg(unix)]
#[tokio::main]
async fn main() -> std::process::ExitCode {
    orange_control_plane::api_startup::exit(run().await)
}

#[cfg(unix)]
async fn run() -> Result<(), Box<dyn std::error::Error>> {
    if std::env::var("ORANGE_ENV").as_deref() != Ok("development") {
        return Err("explicit local development environment required".into());
    }
    let path =
        std::env::var_os("ORANGE_CLOUD_HOST_CONFIG").ok_or("cloud Host configuration required")?;
    let config = orange_control_plane::cloud_node::Config::load(std::path::Path::new(&path))
        .map_err(|_| orange_control_plane::api_startup::StartupError {
            code: "HOST_CONFIGURATION_INVALID",
            field: "host_config",
            source: "file",
        })?;
    let node = orange_control_plane::cloud_node::Node::connect(config)
        .await
        .map_err(|cause| -> Box<dyn std::error::Error> {
            if matches!(
                cause,
                orange_control_plane::cloud_node::Error::CredentialFile
            ) {
                return Box::new(orange_control_plane::api_startup::StartupError {
                    code: "HOST_TLS_FILES_INVALID",
                    field: "host_tls",
                    source: "file",
                });
            }
            Box::new(cause)
        })?;
    let (stop, signal) = tokio::sync::watch::channel(false);
    tokio::spawn(async move {
        let _ = tokio::signal::ctrl_c().await;
        let _ = stop.send(true);
    });
    node.serve(signal).await?;
    Ok(())
}
#[cfg(not(unix))]
fn main() -> Result<(), &'static str> {
    Err("the local platform Host requires its Unix controller and dedicated Linux guest")
}
