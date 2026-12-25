//! Explicitly started personal host. No auto-installation or TCP listener.
#![forbid(unsafe_code)]
#[cfg(unix)]
mod server;
#[cfg(unix)]
#[tokio::main(worker_threads = 2)]
async fn main() -> std::process::ExitCode {
    match server::run().await {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("orange-agentd: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}
#[cfg(not(unix))]
fn main() -> std::process::ExitCode {
    eprintln!("Local daemon transport unavailable on this target");
    std::process::ExitCode::FAILURE
}
