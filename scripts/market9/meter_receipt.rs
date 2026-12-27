//! Temporary acceptance companion. Use the server's private configuration
//! loader and actual counting process. There is no endpoint for injecting
//! a caller's usage claims or writing an execution approval.
use orange_model_runtime::market_text;

#[tokio::main(worker_threads = 2)]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let config = std::env::current_dir()?.join("meter.json");
    let meter = orange_control_plane::meter_bootstrap::load(&config).await?;
    let descriptor = meter.descriptor().clone();
    let available = meter.available();
    meter.shutdown().await?;
    assert!(available);
    assert!(market_text::matches(
        &descriptor.model_version,
        &descriptor.model_sha256,
        descriptor.context_tokens
    ));
    println!("{}", serde_json::to_string(&descriptor)?);
    Ok(())
}
