//! Private subprocess for abrupt-exit tests. Input is read only from the harness pipe.
use orange_desktop_bridge::api::{host, personal_jobs};
use serde::Deserialize;
use std::io::{self, BufRead, Write};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Probe {
    data: String,
    certificate: String,
    credential: String,
    job: Option<String>,
    hold_after_save: bool,
}
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut input = io::stdin().lock();
    let mut line = String::new();
    input.read_line(&mut line)?;
    let probe: Probe = serde_json::from_str(&line)?;
    let handle = host::initialize_host(probe.data)?.handle;
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    match rt.block_on(personal_jobs::read_personal_job(
        handle.clone(),
        probe.credential,
        Some(probe.certificate),
        probe.job,
    )) {
        Ok(result) => {
            println!(
                "{}",
                serde_json::json!({"job_id":result.job_id,"version":result.version,"execution":result.execution_state,"settlement":result.settlement_state,"charge":result.charge})
            );
            io::stdout().flush()?;
            if probe.hold_after_save {
                let mut signal = String::new();
                input.read_line(&mut signal)?;
            }
        }
        Err(e) => println!("{}", serde_json::json!({"error":e.code})),
    }
    host::close_host(handle)?;
    Ok(())
}
