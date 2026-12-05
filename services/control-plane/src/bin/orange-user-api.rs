#[path = "user_api/service.rs"]
mod service;

#[tokio::main]
async fn main() -> std::process::ExitCode {
    orange_control_plane::api_startup::exit(
        service::run(
            #[cfg(unix)]
            service::ConnectorLoaders::default(),
        )
        .await,
    )
}
