//! One ephemeral loopback connection for one selected project. No command
//! strings, executable names, paths, persistent keys or OS grants on the wire.
use ring::{
    aead, hmac,
    rand::{SecureRandom, SystemRandom},
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{
    io::{self, Read, Write},
    net::TcpStream,
    os::unix::fs::MetadataExt,
    path::Path,
    time::{Duration, Instant},
};

const LABEL: &[u8] = b"orange.project.desk/7";
const MAX: usize = 512 * 1024;
pub const LIFE: Duration = Duration::from_secs(1800);

/// Case labels stay inside the runner. This projection is temporary and only
/// ranks already eligible expressions. It never authorizes a path or an edit.
pub fn case_id(lang: &str, name: &str) -> String {
    let leaf = match lang {
        "python" => name.rsplit('.').next().unwrap_or_default(),
        "rust" => name.rsplit("::").next().unwrap_or_default(),
        _ => name,
    };
    super::project_schema::digest(format!("case-v1\0{lang}\0{leaf}"))
}

pub const MAX_CASE_HINTS: usize = 256;
pub const RETEST_LIMIT: u32 = 8;

/// Independent of the signed change receipt. Failed trials can only
/// influence a later read-only preview, never the write gate.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct CaseDelta {
    pub id: String,
    pub before: bool,
    pub after: bool,
}

#[derive(Serialize, Deserialize, Debug, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Binding {
    pub id: String,
    pub snapshot: Option<String>,
    pub suite: Option<String>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Envelope {
    pub goal: Option<Binding>,
    pub request: Request,
}
#[derive(Serialize, Deserialize, Debug, PartialEq)]
#[serde(deny_unknown_fields)]
pub enum Request {
    CompareHead,
    FlutterSet {
        test_keys: Vec<String>,
        snapshot: String,
        patch: Option<super::project_schema::scope::Patch>,
    },
    // Only hashes of paths from the authorized index. No project paths,
    // executable names, source text or external Git arguments.
    IndexedSourceHead,
    Assess {
        fingerprint: String,
        request: String,
        slot: String,
        system: String,
        prompt: String,
    },
    Check,
    CompilePatch {
        snapshot: String,
        diagnostic: String,
        edits: Vec<super::project_schema::scope::Replacement>,
    },
    Repair {
        guided: bool,
        snapshot: String,
        suite: String,
        passed: u32,
        failed: u32,
        edits: Option<Vec<super::project_schema::scope::Replacement>>,
    },
    Code {
        input: String,
    },
    Create {
        input: String,
    },
    Review,
    Apply {
        fingerprint: String,
    },
    Rollback {
        fingerprint: String,
    },
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum Reply<T> {
    Comparison(Comparison),
    IndexKeys,
    IndexedHead {
        head: String,
        versions: Vec<Option<String>>,
    },
    Ready {
        language: String,
        coder: bool,
    },
    Assessment {
        request: String,
        slot: String,
        output: String,
        usage: Option<u32>,
        model: String,
    },
    Guard,
    Model,
    Done(T, Option<String>, Vec<(String, bool)>, Vec<CaseDelta>),
    Error(String),
    ModelFailure(ModelFault),
}
/// Never include prompts, paths, credentials, raw HTTP bodies, or backend logs.
#[derive(Clone, Copy, Serialize, Deserialize, Debug, PartialEq, Eq)]
pub enum Phase {
    Startup,
    Input,
    Submission,
    Stream,
    Completion,
    Cleanup,
}
#[derive(Clone, Copy, Serialize, Deserialize, Debug, PartialEq, Eq)]
pub enum Cause {
    Artifact,
    Busy,
    Unavailable,
    Timeout,
    Rejected,
    Context,
    Protocol,
    Incomplete,
    Cancelled,
    Unknown,
}
#[derive(Clone, Copy, Serialize, Deserialize, Debug, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ModelFault {
    pub phase: Phase,
    pub cause: Cause,
    pub status: Option<u16>,
    pub checks: u8,
}
impl ModelFault {
    pub fn valid(self) -> bool {
        let count = match self.phase {
            Phase::Startup | Phase::Cleanup => self.checks == 0 && self.status.is_none(),
            _ => (1..=2).contains(&self.checks),
        };
        count && self.status.is_none_or(|v| (100..600).contains(&v))
    }
    pub fn before_submission(self) -> bool {
        matches!(self.phase, Phase::Startup | Phase::Input)
    }
    pub fn code(self) -> &'static str {
        match self.phase {
            Phase::Startup if self.cause == Cause::Artifact => "DESK_MODEL_ARTIFACT",
            Phase::Startup => "DESK_MODEL_START",
            Phase::Input if self.cause == Cause::Context => "DESK_MODEL_CONTEXT",
            Phase::Input => "DESK_MODEL_INPUT",
            Phase::Submission => "DESK_MODEL_SUBMISSION",
            Phase::Stream => "DESK_MODEL_STREAM",
            Phase::Completion => "DESK_MODEL_COMPLETION",
            Phase::Cleanup => "DESK_MODEL_CLEANUP",
        }
    }
}
impl std::fmt::Display for ModelFault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "{} cause={:?} http={:?} checks={} before_submission={} automatic_generation_retry=false",
            self.code(),
            self.cause,
            self.status,
            self.checks,
            self.before_submission()
        )
    }
}
impl std::error::Error for ModelFault {}
fn invalid() -> io::Error {
    io::ErrorKind::InvalidData.into()
}
pub fn random<const N: usize>() -> io::Result<[u8; N]> {
    let mut b = [0; N];
    SystemRandom::new().fill(&mut b).map_err(|_| invalid())?;
    Ok(b)
}
pub fn identity(path: &Path) -> io::Result<Vec<u8>> {
    let m = path.symlink_metadata()?;
    if !m.is_dir() || path.canonicalize()? != path {
        return Err(invalid());
    }
    Ok(serde_json::to_vec(&(path, m.dev(), m.ino(), m.created()?))?)
}
pub struct Wire {
    pub stream: TcpStream,
    key: aead::LessSafeKey,
    send: u64,
    recv: u64,
    start: Instant,
}
impl Wire {
    pub fn new(
        mut stream: TcpStream,
        secret: &[u8; 24],
        root: &[u8],
        server: bool,
    ) -> io::Result<Self> {
        if !stream.peer_addr()?.ip().is_loopback() {
            return Err(invalid());
        }
        stream.set_nodelay(true)?;
        stream.set_read_timeout(Some(Duration::from_secs(5)))?;
        stream.set_write_timeout(Some(Duration::from_secs(5)))?;
        let ours = random::<32>()?;
        let mut theirs = [0; 32];
        stream.write_all(&ours)?;
        stream.read_exact(&mut theirs)?;
        let (a, b) = if server {
            (ours, theirs)
        } else {
            (theirs, ours)
        };
        let mut k = hmac::Context::with_key(&hmac::Key::new(hmac::HMAC_SHA256, secret));
        for field in [LABEL, &a, &b, root] {
            k.update(field)
        }
        let key = aead::UnboundKey::new(&aead::CHACHA20_POLY1305, k.sign().as_ref())
            .map_err(|_| invalid())?;
        Ok(Self {
            stream,
            key: aead::LessSafeKey::new(key),
            send: server as u64,
            recv: (!server) as u64,
            start: Instant::now(),
        })
    }
    fn next(n: &mut u64) -> io::Result<aead::Nonce> {
        let mut bytes = [0; 12];
        bytes[4..].copy_from_slice(&n.to_be_bytes());
        *n = n.checked_add(2).ok_or_else(invalid)?;
        Ok(aead::Nonce::assume_unique_for_key(bytes))
    }
    pub fn send<T: Serialize>(&mut self, msg: &T) -> io::Result<()> {
        let mut data = serde_json::to_vec(msg)?;
        if data.len() + 16 > MAX || self.start.elapsed() >= LIFE {
            return Err(invalid());
        }
        self.key
            .seal_in_place_append_tag(
                Self::next(&mut self.send)?,
                aead::Aad::from(LABEL),
                &mut data,
            )
            .map_err(|_| invalid())?;
        self.stream.write_all(&(data.len() as u32).to_be_bytes())?;
        self.stream.write_all(&data)
    }
    fn exact(&mut self, mut slice: &mut [u8], limit: Duration) -> io::Result<()> {
        let end = (Instant::now() + limit).min(self.start + LIFE);
        while !slice.is_empty() {
            let remaining = end
                .checked_duration_since(Instant::now())
                .ok_or_else(invalid)?;
            self.stream.set_read_timeout(Some(remaining))?;
            let n = self.stream.read(slice)?;
            if n == 0 {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            slice = &mut slice[n..];
        }
        Ok(())
    }
    pub fn receive<T: DeserializeOwned>(&mut self, wait: Duration, max: usize) -> io::Result<T> {
        let mut head = [0; 4];
        self.exact(&mut head, wait)?;
        let size = u32::from_be_bytes(head) as usize;
        if !(17..=max.min(MAX)).contains(&size) {
            return Err(invalid());
        }
        let mut data = vec![0; size];
        self.exact(&mut data, Duration::from_secs(5))?;
        let msg = self
            .key
            .open_in_place(
                Self::next(&mut self.recv)?,
                aead::Aad::from(LABEL),
                &mut data,
            )
            .map_err(|_| invalid())?;
        Ok(serde_json::from_slice(msg)?)
    }
}

/// A one-shot local view. It never carries an approval receipt or model budget.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Comparison {
    pub head: String,
    pub files: std::collections::BTreeMap<String, String>,
    pub patch: String,
}
impl Comparison {
    pub fn valid(&self) -> bool {
        self.head.len() == 40
            && self.head.bytes().all(|b| b.is_ascii_hexdigit())
            && self.patch.len() <= 32768
            && (self.patch.is_empty() || self.patch.starts_with("diff --git "))
            && !self.patch.chars().any(|c| {
                c.is_control() && !matches!(c, '\t' | '\r' | '\n')
                    || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
            })
            && self
                .patch
                .lines()
                .filter_map(|s| s.strip_prefix("diff --git "))
                .all(|line| {
                    let Some((a, b)) = line.split_once(" b/new/") else {
                        return false;
                    };
                    self.files.contains_key(b)
                        && (a.strip_prefix("a/old/") == Some(b)
                            || a.strip_prefix("a/new/") == Some(b))
                })
    }
}
