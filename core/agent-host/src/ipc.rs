//! One bounded request per connection. OS peer credentials and a private
//! directory authenticate both endpoints. A daemon incarnation fences stale
//! approvals. A transport error is *never* retried by this module.
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::Value;
use std::{
    io,
    os::unix::fs::{FileTypeExt, MetadataExt},
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
};
use uuid::Uuid;

pub const VERSION: u32 = 1;
pub const MAX_REQUEST: usize = 16 * 1024;
pub const MAX_RESPONSE: usize = 256 * 1024;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub version: u32,
    pub id: String,
    pub instance: Option<String>,
    pub command: Command,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Command {
    Status,
    Changes {
        after: u64,
        wait_ms: u32,
    },
    Models {
        include_owned: bool,
    },
    /// No arbitrary paths. Create only the service profile's private inbox.
    PrepareDigestInbox {},
    /// Private socket only. A preview is inert until the matching, single-use
    /// approval is redeemed in this daemon incarnation.
    PreviewMission {
        objective: String,
    },
    /// Select a directory target without granting any inference calls.
    PreviewDeviceMission {
        objective: String,
        target: String,
    },
    DelegateMission {
        ticket: String,
    },
    /// Preview one exact device payload, then consume its short-lived ticket.
    ReviewMissionStep {
        id: String,
        revision: String,
    },
    ConfirmMissionStep {
        id: String,
        revision: String,
        ticket: String,
    },
    /// Reconcile only the device request stored with this mission version.
    SyncMissionStep {
        id: String,
        revision: String,
    },
    DelegatedMissions {},
    InspectMission {
        id: String,
    },
    ControlMission {
        id: String,
        revision: String,
        action: String,
        proof: Option<String>,
    },
    DigestFiles {},
    PreviewDigest {
        schedule: crate::digest::Schedule,
    },
    ApproveDigest {
        ticket: String,
    },
    Digests {},
    ControlDigest {
        id: String,
        revision: String,
        action: String,
    },
    /// Model management is restricted to an explicitly managed local service.
    WakeModel {},
    ReleaseModel {
        instance_id: String,
    },
    /// A read-only lookup. Never converts an unconfirmed submission into a retry.
    Receipt {
        ticket: String,
    },
    Preview {
        target: String,
        text: String,
        limit: u32,
        codex: bool,
    },
    /// Inspect one expired personal job. No replacement job is created.
    PreviewRenewal {
        job: String,
    },
    ApproveRenewal {
        job: String,
        ticket: String,
    },
    /// Read the previously dispatched task at its original device.
    CheckDevice {
        job: String,
    },
    Confirm {
        ticket: String,
    },
    Discard {
        ticket: String,
    },
    Answer {
        job: String,
    },
    Control {
        job: String,
        action: String,
    },
    Suspend,
    Resume,
    /// Valid only when the operator started the daemon with delegation enabled.
    Grant {
        job: String,
        may_cancel: bool,
    },
    Withdraw {
        job: String,
    },
    Redeem {
        ticket: String,
        action: String,
    },
    Shutdown,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Response {
    pub version: u32,
    pub id: String,
    pub instance: String,
    pub error: Option<String>,
    pub value: Value,
}

pub fn forbidden() -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, "host access refused")
}
pub fn uid() -> u32 {
    rustix::process::geteuid().as_raw()
}
pub fn socket(profile: &Path) -> io::Result<PathBuf> {
    if !profile.is_absolute() || profile.canonicalize()? != profile {
        return Err(forbidden());
    }
    let m = profile.symlink_metadata()?;
    if !m.is_dir() || m.uid() != uid() || m.mode() & 0o077 != 0 {
        return Err(forbidden());
    }
    let path = profile.join("agent.sock");
    if path.as_os_str().len() > 100 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "IPC path too long",
        ));
    }
    Ok(path)
}
pub fn verify_peer(s: &UnixStream) -> io::Result<()> {
    if s.peer_cred()?.uid() != uid() {
        return Err(forbidden());
    }
    Ok(())
}
pub fn verify_socket(p: &Path) -> io::Result<()> {
    let m = p.symlink_metadata()?;
    if !m.file_type().is_socket() || m.nlink() != 1 || m.uid() != uid() || m.mode() & 0o077 != 0 {
        return Err(forbidden());
    }
    Ok(())
}
pub async fn read<T: DeserializeOwned>(s: &mut UnixStream, limit: usize) -> io::Result<T> {
    let n = s.read_u32().await? as usize;
    if n == 0 || n > limit {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut buf = vec![0u8; n];
    s.read_exact(&mut buf).await?;
    serde_json::from_slice(&buf).map_err(|_| io::ErrorKind::InvalidData.into())
}
pub async fn write<T: Serialize>(s: &mut UnixStream, data: &T, limit: usize) -> io::Result<()> {
    let buf = serde_json::to_vec(data).map_err(|_| io::ErrorKind::InvalidData)?;
    if buf.is_empty() || buf.len() > limit {
        return Err(io::ErrorKind::InvalidData.into());
    }
    s.write_u32(buf.len() as u32).await?;
    s.write_all(&buf).await?;
    s.flush().await
}
pub async fn exchange(
    profile: &Path,
    instance: Option<String>,
    command: Command,
) -> io::Result<Response> {
    let p = socket(profile)?;
    verify_socket(&p)?;
    let deadline = if matches!(command, Command::WakeModel { .. }) {
        155
    } else {
        35
    };
    let request = Request {
        version: VERSION,
        id: Uuid::new_v4().to_string(),
        instance,
        command,
    };
    tokio::time::timeout(Duration::from_secs(deadline), async {
        let mut s = UnixStream::connect(&p).await?;
        verify_peer(&s)?;
        write(&mut s, &request, MAX_REQUEST).await?;
        let response: Response = read(&mut s, MAX_RESPONSE).await?;
        if response.version != VERSION
            || request.id != response.id
            || (request.instance.is_some_and(|i| i != response.instance)
                && !(response.error.as_deref() == Some("STALE_INSTANCE")
                    && response.value.is_null()))
            || Uuid::parse_str(&response.instance).is_err()
        {
            return Err(forbidden());
        }
        Ok(response)
    })
    .await
    .map_err(|_| io::ErrorKind::TimedOut)?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn no_implicit_extra_capabilities() {
        assert!(serde_json::from_str::<Command>(r#"{"op":"preview","target":"local","text":"x","limit":64,"codex":false,"approve":true}"#).is_err());
        assert!(serde_json::from_str::<Command>(r#"{"op":"shell","command":"echo"}"#).is_err());
    }
    #[test]
    fn local_controls_do_not_accept_implicit_dispatch() {
        for raw in [
            r#"{"op":"prepare_digest_inbox","path":"/tmp"}"#,
            r#"{"op":"approve_digest","ticket":"x","target":"different"}"#,
            r#"{"op":"control_digest","id":"x","revision":"y","action":"resume","submit":true}"#,
            r#"{"op":"preview_device_mission","objective":"x","target":"x","send":true}"#,
            r#"{"op":"review_mission_step","id":"x","revision":"r","question":"rogue"}"#,
            r#"{"op":"confirm_mission_step","id":"x","revision":"r","ticket":"t","target":"other"}"#,
            r#"{"op":"sync_mission_step","id":"x","revision":"r","retry":true}"#,
            r#"{"op":"wake_model","approve":true}"#,
            r#"{"op":"release_model"}"#,
            r#"{"op":"receipt","ticket":"a","retry":true}"#,
        ] {
            assert!(serde_json::from_str::<Command>(raw).is_err());
        }
    }
    #[tokio::test]
    async fn oversized_frame_fails_before_body() {
        let (mut s, mut t) = UnixStream::pair().unwrap();
        s.write_u32(u32::MAX).await.unwrap();
        assert!(read::<Request>(&mut t, MAX_REQUEST).await.is_err());
    }
}
