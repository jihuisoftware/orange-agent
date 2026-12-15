//! Foreground only. The explicit --pair mode issues a single-use private offer.
#[cfg(unix)]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    if std::env::args_os()
        .skip(1)
        .eq([std::ffi::OsString::from("--workspace-guest")])
    {
        orange_worker::owned::execute_guest()?;
        return Ok(());
    }
    run()
}
#[cfg(unix)]
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args_os().skip(1);
    let config = args.next().ok_or("expected config file")?;
    let root = args.next().ok_or("expected private state directory")?;
    if config == "--control" {
        let command = args
            .map(|v| v.into_string().map_err(|_| "invalid command"))
            .collect::<Result<Vec<_>, _>>()?
            .join(" ");
        let answer = orange_worker::owned::control(std::path::Path::new(&root), &command).await?;
        println!("{answer}");
        return Ok(());
    }
    let (mut pairing, mut workspaces, mut pool) = (false, false, false);
    for flag in args {
        if flag == "--pair" && !pairing {
            pairing = true;
        } else if flag == "--pool" && !pool {
            pool = true;
        } else if flag == "--workspaces" && !workspaces {
            workspaces = true;
        } else {
            return Err("unexpected option".into());
        }
    }
    let config = serde_json::from_reader(std::fs::File::open(config)?)?;
    orange_worker::owned::serve_with_options(
        std::path::Path::new(&root),
        config,
        pairing,
        workspaces,
        pool,
    )
    .await?;
    Ok(())
}
#[cfg(not(unix))]
fn main() -> Result<(), &'static str> {
    Err("Use the Linux binary under WSL2 or a supported Unix host")
}
