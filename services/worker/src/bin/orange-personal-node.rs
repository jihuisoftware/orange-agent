//! Foreground only. The explicit --pair mode issues a single-use private offer.
#[cfg(unix)]
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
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
    let pairing = match args.next().as_deref() {
        None => false,
        Some(flag) if flag == "--pair" => true,
        _ => return Err("unexpected option".into()),
    };
    if args.next().is_some() {
        return Err("unexpected argument".into());
    }
    let config = serde_json::from_reader(std::fs::File::open(config)?)?;
    orange_worker::owned::serve(std::path::Path::new(&root), config, pairing).await?;
    Ok(())
}
#[cfg(not(unix))]
fn main() -> Result<(), &'static str> {
    Err("Use the Linux binary under WSL2 or a supported Unix host")
}
