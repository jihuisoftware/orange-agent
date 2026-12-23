//! Public route requirements. An owner, server or endpoint supplied here is never a credential.
use crate::{
    model_capabilities::{CapabilityReceipt, ModelProtocol},
    valid_id,
};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RoutingPolicy {
    LocalOnly,
    CloudAllowed,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum ModelEndpoint {
    LocalModelHost {
        connection_id: String,
        endpoint_sha256: String,
        credential_scope_sha256: String,
    },
    OrangeInferenceJob {
        owner_id: String,
        user_id: String,
        root_budget_id: String,
    },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProviderRoute {
    pub schema_version: u16,
    pub policy: RoutingPolicy,
    pub model_version: String,
    pub capability_sha256: String,
    pub protocol: ModelProtocol,
    pub endpoint: ModelEndpoint,
}

impl ProviderRoute {
    pub fn matches_release(&self, capabilities: &CapabilityReceipt) -> bool {
        self.schema_version == 1
            && self.model_version == capabilities.descriptor.model_version
            && self.capability_sha256 == capabilities.capability_sha256
            && capabilities
                .descriptor
                .protocols
                .iter()
                .any(|p| p.profile == self.protocol)
    }

    pub fn allows_hosted(&self, owner: &str, user: &str, root_budget: &str) -> bool {
        self.policy == RoutingPolicy::CloudAllowed
            && self.protocol == ModelProtocol::OrangeInference
            && [owner, user, root_budget].into_iter().all(valid_id)
            && matches!(&self.endpoint,ModelEndpoint::OrangeInferenceJob {owner_id,user_id,root_budget_id}
               if owner_id==owner && user_id==user && root_budget_id==root_budget)
    }

    pub fn allows_local(&self, observed_connection: &str, protocol: ModelProtocol) -> bool {
        matches!(
            protocol,
            ModelProtocol::ChatCompletions | ModelProtocol::Responses
        ) && self.protocol == protocol
            && matches!(&self.endpoint,ModelEndpoint::LocalModelHost{connection_id, endpoint_sha256, credential_scope_sha256} if crate::valid_digest(endpoint_sha256) && crate::valid_digest(credential_scope_sha256) &&
                 connection_id==observed_connection && connection_id.strip_prefix("local-").is_some_and(crate::valid_digest))
    }
}
