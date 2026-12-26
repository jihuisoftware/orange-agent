//! Exchange only public endpoints over an existing verified LAN pairing.
//! Approval files are produced locally by the operator. They contain no
//! inference token, private endpoint key, prompt or execution authority.
use orange_network::{
    Destination, identity,
    protocol::{Binding, hex_digest, valid_id},
};
use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Registration {
    pub request_id: String,
    pub peer: String,
    pub device: String,
    pub caller: String,
}
impl Registration {
    pub fn valid(&self) -> bool {
        valid_id(&self.request_id)
            && valid_id(&self.peer)
            && hex_digest(&self.device)
            && identity(&self.caller).is_ok()
    }
}
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct DirectPair {
    pub caller: std::net::Ipv4Addr,
    pub node: std::net::Ipv4Addr,
}
impl DirectPair {
    pub fn valid(&self) -> bool {
        use std::net::Ipv4Addr;
        let local = Ipv4Addr::LOCALHOST;
        (self.caller == local && self.node == local)
            || (self.caller != self.node
                && [self.caller, self.node]
                    .iter()
                    .all(|ip| ip.is_private() && !matches!(ip.octets()[3], 0 | 255)))
    }
}
/// Only the ephemeral UDP port is learned over an authenticated, one-use
/// Describe request. Neither endpoint can replace a reviewed IP address.
pub const DIRECT_PORT: &str = "private-direct-port-v1";

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Route {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub direct: Option<DirectPair>,
    /// Explicit mutual consent to peer candidate exchange. These are local
    /// interface bindings, not remote destinations or a relay-only fallback.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adaptive: Option<DirectPair>,
    pub relay: String,
    pub coordinator: String,
    pub binding: Binding,
}
impl Route {
    pub fn valid(&self, request: &Registration, node: &str) -> bool {
        request.valid()
            && self.direct.as_ref().is_none_or(DirectPair::valid)
            && self.adaptive.as_ref().is_none_or(|pair| {
                self.direct.is_none()
                    && (pair.valid()
                        || (pair.caller == pair.node
                            && pair.caller.is_private()
                            && !matches!(pair.caller.octets()[3], 0 | 255)))
                    && (pair.caller.is_loopback() || self.relay.starts_with("https://"))
            })
            && self.binding.valid()
            && self.binding.node == node
            && self.binding.caller == request.caller
            && identity(node).is_ok()
            && self.coordinator != self.binding.caller
            && self.coordinator != node
            && Destination::relayed(&self.coordinator, &self.relay).is_ok()
    }
}
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Approval {
    pub registration: Registration,
    pub route: Route,
}
#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Enrollment {
    pub registration: Registration,
    pub node: String,
    pub expires: i64,
    pub state: String,
    pub route: Option<Route>,
}
