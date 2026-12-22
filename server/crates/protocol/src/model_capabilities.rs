//! Immutable model/adapter capabilities. Admission to a particular execution environment is separate.
use crate::model_versions::{ModelInterface, ModelManifestReceipt, RuntimePin};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChatTemplatePin {
    pub kind: String,
    pub artifact_sha256: String,
    pub metadata_key: String,
    pub utf8_bytes: u32,
    pub template_sha256: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ToolGeneration {
    pub definition_format: String,
    pub max_tool_definitions: usize,
    pub max_messages: usize,
    pub max_output_tokens: u32,
    pub context_admission: String,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ModelProtocol {
    #[serde(rename = "MP-01")]
    Responses,
    #[serde(rename = "MP-02")]
    ChatCompletions,
    #[serde(rename = "MP-03")]
    Embeddings,
    #[serde(rename = "MP-04")]
    OrangeInference,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProtocolCapability {
    pub profile: ModelProtocol,
    pub transport: String,
    pub output: String,
    pub argument_stream: String,
    pub usage: String,
    pub cancellation: String,
    pub admission: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapabilityDescriptor {
    pub model_version: String,
    pub manifest_sha256: String,
    pub runtime: RuntimePin,
    pub interface: ModelInterface,
    pub chat_template: Option<ChatTemplatePin>,
    pub text_generation: Option<ToolGeneration>,
    pub protocols: Vec<ProtocolCapability>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapabilityReceipt {
    pub schema_version: u32,
    pub capability_sha256: String,
    pub descriptor: CapabilityDescriptor,
}

impl ModelProtocol {
    pub fn parameters(self) -> ProtocolCapability {
        let (transport, output, argument_stream, usage, cancellation, admission) = match self {
            Self::Responses | Self::ChatCompletions => (
                "local_http",
                "committed_sse_response",
                if self == Self::Responses {
                    "responses_argument_delta_by_item"
                } else {
                    "chat_argument_delta_by_call_index"
                },
                "optional_terminal_native_totals",
                "stop_request_and_discard_uncommitted_output",
                "bound_local_adapter",
            ),
            Self::Embeddings => (
                "local_http",
                "ordered_complete_vectors",
                "none",
                "required_batch_prompt_and_total_tokens",
                "cancel_entire_batch",
                "bound_local_adapter",
            ),
            Self::OrangeInference => (
                "leased_job",
                "versioned_job_delivery",
                "none",
                "versioned_meter_receipt",
                "request_then_confirm_at_executor",
                "requires_reviewed_eligible_execution_profile",
            ),
        };
        ProtocolCapability {
            profile: self,
            transport: transport.into(),
            output: output.into(),
            argument_stream: argument_stream.into(),
            usage: usage.into(),
            cancellation: cancellation.into(),
            admission: admission.into(),
        }
    }
}
impl ToolGeneration {
    pub fn local_limits() -> Self {
        use crate::model::{MAX_GENERATED_TOKENS, MAX_GENERATION_MESSAGES, MAX_TOOL_DEFINITIONS};
        Self {
            definition_format: "json_schema_object".into(),
            max_tool_definitions: MAX_TOOL_DEFINITIONS,
            max_messages: MAX_GENERATION_MESSAGES,
            max_output_tokens: MAX_GENERATED_TOKENS,
            context_admission: "tokenized_input_plus_reserved_output".into(),
        }
    }
}
#[derive(Debug)]
pub struct CapabilityMismatch;
impl std::fmt::Display for CapabilityMismatch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("model capability profile differs from the expected release")
    }
}
impl std::error::Error for CapabilityMismatch {}

impl CapabilityReceipt {
    /// The caller obtains the expected digest through a trusted release or authenticated metadata channel.
    pub fn verify_pinned(
        &self,
        manifest: &ModelManifestReceipt,
        expected: &str,
    ) -> Result<(), CapabilityMismatch> {
        let d = &self.descriptor;
        if self.schema_version != 1
            || !crate::valid_digest(expected)
            || self.capability_sha256 != expected
            || crate::request_digest("orange.model-capabilities.v1", d)
                .map_err(|_| CapabilityMismatch)?
                != expected
            || manifest
                .manifest
                .manifest_sha256()
                .map_err(|_| CapabilityMismatch)?
                != manifest.manifest_sha256
            || d.manifest_sha256 != manifest.manifest_sha256
            || d.model_version != manifest.manifest.model_version
            || d.runtime != manifest.manifest.runtime
            || d.interface != manifest.manifest.interface
        {
            return Err(CapabilityMismatch);
        }
        let profiles: &[ModelProtocol] = match &d.interface {
            ModelInterface::Text { .. } => {
                let pin = d.chat_template.as_ref().ok_or(CapabilityMismatch)?;
                if pin.kind != "gguf_embedded_jinja"
                    || pin.metadata_key != "tokenizer.chat_template"
                    || !(1..=1048576).contains(&pin.utf8_bytes)
                    || !crate::valid_digest(&pin.template_sha256)
                    || !manifest
                        .manifest
                        .artifacts
                        .iter()
                        .any(|a| a.sha256 == pin.artifact_sha256)
                    || d.text_generation.as_ref() != Some(&ToolGeneration::local_limits())
                {
                    return Err(CapabilityMismatch);
                }
                &[
                    ModelProtocol::Responses,
                    ModelProtocol::ChatCompletions,
                    ModelProtocol::OrangeInference,
                ]
            }
            other => {
                if d.chat_template.is_some() || d.text_generation.is_some() {
                    return Err(CapabilityMismatch);
                }
                if matches!(other, ModelInterface::Embedding { .. }) {
                    &[ModelProtocol::Embeddings, ModelProtocol::OrangeInference]
                } else {
                    &[ModelProtocol::OrangeInference]
                }
            }
        };
        if d.protocols.len() != profiles.len()
            || d.protocols
                .iter()
                .zip(profiles)
                .any(|(v, p)| v != &p.parameters())
        {
            return Err(CapabilityMismatch);
        }
        Ok(())
    }
}
