//! Local terminal filters. A reviewed text block is stdin only. Neither an
//! argument, executable path, working directory nor a shell is supplied by a model.
use super::*;
use std::process::Stdio;
use tokio::{
    io::AsyncWriteExt,
    process::Command,
    time::{Duration, timeout},
};

fn unavailable() -> BridgeError {
    failure("FILTER_UNAVAILABLE")
}

fn specification(operation: &str, input: &str) -> Result<(&'static str, &'static [&'static str])> {
    if input.is_empty()
        || input.len() > 32768
        || input
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
    {
        return Err(failure("FILTER_INPUT"));
    }
    if !cfg!(any(target_os = "macos", target_os = "linux")) {
        return Err(unavailable());
    }
    Ok(match operation {
        "lines" => ("/usr/bin/wc", &["-l"]),
        "bytes" => ("/usr/bin/wc", &["-c"]),
        "words" => ("/usr/bin/wc", &["-w"]),
        "first" => ("/usr/bin/head", &["-n", "20"]),
        "last" => ("/usr/bin/tail", &["-n", "20"]),
        "sort" => ("/usr/bin/sort", &["-u"]),
        _ => return Err(failure("FILTER_OPERATION")),
    })
}

async fn execute(action: &str, text: &str) -> Result<String> {
    let (program, args) = specification(action, text)?;
    let mut child = Command::new(program)
        .args(args)
        .current_dir("/")
        .env_clear()
        .env("LC_ALL", "C")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|_| unavailable())?;
    let mut stdin = child.stdin.take().ok_or_else(unavailable)?;
    // The input limit bounds the output of every approved filter.
    let data = if action == "first" {
        text.split_inclusive('\n').take(20).collect::<String>()
    } else {
        text.to_string()
    };
    let result = timeout(Duration::from_secs(4), async {
        let feed = async move {
            stdin.write_all(data.as_bytes()).await?;
            stdin.shutdown().await
        };
        tokio::try_join!(feed, child.wait_with_output())
    })
    .await
    .map_err(|_| failure("FILTER_TIMEOUT"))?
    .map_err(|_| unavailable())?
    .1;
    if !result.status.success() || result.stdout.len() > 32769 {
        return Err(unavailable());
    }
    let value = String::from_utf8(result.stdout).map_err(|_| unavailable())?;
    Ok(if matches!(action, "lines" | "bytes" | "words") {
        value.trim().to_owned()
    } else {
        value
    })
}

pub(crate) async fn run(
    handle: String,
    scope: StudioToolScope,
    attempt: String,
    operation: String,
    input: String,
) -> Result<String> {
    specification(&operation, &input)?;
    let request = scope.clone();
    let (auth, token) = local(handle.clone(), move |h, c| {
        let auth = tools::ToolAuthority::capture(h, c, Some(request.clone()))?;
        Ok((auth, tasks::take_filter(c, &request, &attempt)?))
    })
    .await?;
    let outcome = execute(&operation, &input).await;
    let digest = outcome
        .as_ref()
        .ok()
        .map(|out| {
            serde_json::to_vec(&(&operation, &input, out))
                .map(work::digest)
                .map_err(storage)
        })
        .transpose()?;
    local(handle, move |h, c| {
        auth.check(h, c)?;
        tasks::settle_filter(c, &scope, token, digest.as_deref())?;
        auth.check(h, c)
    })
    .await?;
    outcome
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    #[cfg(unix)]
    async fn input_is_not_a_command_and_outputs_are_bounded() {
        let text = "b\na\nb\n$(echo test)\n";
        assert_eq!(execute("lines", text).await.unwrap(), "4");
        assert_eq!(execute("sort", text).await.unwrap(), "$(echo test)\na\nb\n");
        assert_eq!(execute("bytes", "橙").await.unwrap(), "3");
        assert_eq!(
            execute("first", &"row\n".repeat(200)).await.unwrap(),
            "row\n".repeat(20)
        );
        assert!(execute("sh", "echo").await.is_err());
        assert!(execute("sort", "x\0").await.is_err());
        assert!(execute("lines", &"a".repeat(32769)).await.is_err());
    }
}
