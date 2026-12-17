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
    #[cfg(target_os = "linux")]
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("--rust-vm-guest")) {
        return orange_worker::owned::rust_vm::launch();
    }
    run()
}
#[cfg(unix)]
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args_os().skip(1);
    let config = args.next().ok_or("expected config file")?;
    if config == "--personal-inference" {
        if args.next().is_some() {
            return Err("unexpected inference arguments".into());
        }
        orange_worker::owned::inference_guard().await?;
        return Ok(());
    }
    let root = args.next().ok_or("expected private state directory")?;
    if config == "--check-recovery" {
        let path = args.next().ok_or("expected profile")?;
        if args.next().is_some() {
            return Err("unexpected diagnostic argument".into());
        }
        let cfg = serde_json::from_reader(std::fs::File::open(path)?)?;
        let report =
            orange_worker::owned::inspect_recovery(std::path::Path::new(&root), &cfg).await?;
        println!("{report}");
        return Ok(());
    }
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
    let mut vm = None;
    let mut cargo = None;
    while let Some(flag) = args.next() {
        if flag == "--rust-vm" || flag == "--cargo-vm" {
            let dest = if flag == "--rust-vm" {
                &mut vm
            } else {
                &mut cargo
            };
            if dest.is_some() {
                return Err("duplicate VM option".into());
            }
            let path = args.next().ok_or("missing VM directory")?;
            let pin = args
                .next()
                .and_then(|v| v.into_string().ok())
                .ok_or("missing VM digest")?;
            *dest = Some(orange_worker::owned::rust_vm::Profile::open(
                path.into(),
                pin,
            )?);
            continue;
        }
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
    orange_worker::owned::serve_with_vm(
        std::path::Path::new(&root),
        config,
        pairing,
        workspaces,
        pool,
        vm,
        cargo,
    )
    .await?;
    Ok(())
}
#[cfg(not(unix))]
fn main() -> Result<(), &'static str> {
    Err("Use the Linux binary under WSL2 or a supported Unix host")
}
