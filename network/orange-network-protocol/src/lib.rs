//! Orange Network. Authority is the authenticated transport identity, never
//! an ID asserted by a sender. No address, model data or credential in grants.
use serde::{Deserialize, Serialize};
use uuid::Uuid;

pub const CONTROL: &[u8] = b"orange/network/control/2";
pub const PRIVATE: &[u8] = b"orange/network/owned/3";
/// One call per stream. After this many completed streams both sides
/// retire the connection even when its authenticated peer remains online.
pub const STREAMS_PER_CONNECTION: usize = 64;
pub const CHALLENGE_SECONDS: i64 = 300;
pub const PRESENCE_SECONDS: i64 = 45;
pub const PERMIT_SECONDS: i64 = 15;
pub const MAX_CONTROL: usize = 2048;
pub const MAX_REQUEST: usize = 24 * 1024;
pub const MAX_REPLY: usize = 132 * 1024;

pub fn valid_id(id: &str) -> bool {
    Uuid::parse_str(id).is_ok_and(|u| {
        u.get_version_num() == 4 && u.get_variant() == uuid::Variant::RFC4122 && u.to_string() == id
    })
}
pub fn new_id() -> String {
    Uuid::new_v4().to_string()
}

pub fn hex_digest(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Operation {
    Describe,
    Models,
    Readiness,
    Submit,
    Get,
    Cancel,
    Forget,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Binding {
    pub id: String,
    pub caller: String,
    pub node: String,
    pub epoch: i64,
}
impl Binding {
    pub fn valid(&self) -> bool {
        valid_id(&self.id)
            && hex_digest(&self.caller)
            && hex_digest(&self.node)
            && self.caller != self.node
            && self.epoch > 0
            && self.epoch < i64::MAX
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Permit {
    pub binding: Binding,
    pub id: String,
    pub presence: String,
    pub request_hash: String,
    pub operation: Operation,
    pub until: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Control {
    Approve {
        binding: Binding,
    },
    Open {
        binding: Binding,
    },
    Renew {
        binding: Binding,
        presence: String,
        sequence: i64,
    },
    Close {
        binding: Binding,
        presence: String,
    },
    Locate {
        binding: Binding,
        operation: Operation,
        request_hash: String,
    },
    Claim {
        permit: Permit,
    },
    Revoke {
        binding: Binding,
    },
}
impl Control {
    pub fn binding(&self) -> &Binding {
        match self {
            Self::Approve { binding }
            | Self::Open { binding }
            | Self::Renew { binding, .. }
            | Self::Close { binding, .. }
            | Self::Locate { binding, .. }
            | Self::Revoke { binding } => binding,
            Self::Claim { permit } => &permit.binding,
        }
    }
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "state", rename_all = "snake_case", deny_unknown_fields)]
pub enum Decision {
    Pending,
    Ready,
    Present { presence: String, until: i64 },
    Located { permit: Permit },
    Granted,
    Closed,
    Revoked,
    Rejected { reason: Refusal },
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq, thiserror::Error)]
#[serde(rename_all = "snake_case")]
pub enum Refusal {
    #[error("not authorized")]
    Denied,
    #[error("expired or superseded")]
    Stale,
    #[error("peer not online")]
    Offline,
    #[error("already consumed")]
    Used,
    #[error("request limit reached")]
    Busy,
    #[error("authority unavailable")]
    Unavailable,
}

/// Single bounded operation per bidirectional stream. The payload is interpreted
/// only by the destination's typed application adapter.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Call {
    pub permit: Permit,
    pub nonce: String,
    pub payload: String,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case", deny_unknown_fields)]
pub enum Reply {
    Ok { payload: String },
    Rejected { reason: Refusal },
    Unknown,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn strict_control_and_data_boundary() {
        let b = Binding {
            id: new_id(),
            caller: "1".repeat(64),
            node: "2".repeat(64),
            epoch: 1,
        };
        assert!(b.valid());
        let mut op = serde_json::to_value(Control::Open { binding: b }).expect("encode");
        op["address"] = "127.0.0.1".into();
        assert!(serde_json::from_value::<Control>(op).is_err());
        for tag in [
            "shell",
            "http",
            "proxy",
            "pair",
            "read_file",
            "worker_control",
        ] {
            assert!(serde_json::from_str::<Operation>(&format!("{tag:?}")).is_err());
        }
    }
}
