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
pub struct Route {
    pub relay: String,
    pub coordinator: String,
    pub binding: Binding,
}
impl Route {
    pub fn valid(&self, request: &Registration, node: &str) -> bool {
        request.valid()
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
