//! Read-only capability receipts for the four pinned reference manifests.
use crate::{
    adapter_contract::LocalAdapterSpec,
    manifest::{self, ManifestError, ValidatedManifest},
};
use orange_protocol::{
    model_capabilities::{
        CapabilityDescriptor, CapabilityReceipt, ChatTemplatePin, ModelProtocol, ToolGeneration,
    },
    model_versions::ModelInterface,
};

pub fn bundled(version: &str) -> Result<CapabilityReceipt, ManifestError> {
    describe(manifest::find(version)?)
}
fn describe(model: &ValidatedManifest) -> Result<CapabilityReceipt, ManifestError> {
    let receipt = model.receipt();
    let m = &receipt.manifest;
    let mut profiles = Vec::new();
    let mut chat_template = None;
    let mut text_generation = None;
    match &m.interface {
        ModelInterface::Text { context_tokens, .. } => {
            let LocalAdapterSpec::Text {
                context_tokens: limit,
                chat_template: "gguf_embedded",
                ..
            } = LocalAdapterSpec::bundled(&m.model_version)
                .map_err(|_| ManifestError::Catalogue)?
            else {
                return Err(ManifestError::Catalogue);
            };
            if limit != *context_tokens || m.model_version != "qwen-local-test-v1" {
                return Err(ManifestError::Catalogue);
            }
            let pin: ChatTemplatePin =
                serde_json::from_str(include_str!("../capability-pins/qwen-local-test-v1.json"))
                    .map_err(|_| ManifestError::Catalogue)?;
            if pin.kind != "gguf_embedded_jinja"
                || pin.metadata_key != "tokenizer.chat_template"
                || pin.utf8_bytes == 0
                || !orange_protocol::valid_digest(&pin.template_sha256)
                || !m.artifacts.iter().any(|a| a.sha256 == pin.artifact_sha256)
            {
                return Err(ManifestError::Catalogue);
            }
            chat_template = Some(pin);
            text_generation = Some(ToolGeneration::local_limits());
            profiles.push(ModelProtocol::Responses.parameters());
            profiles.push(ModelProtocol::ChatCompletions.parameters());
        }
        ModelInterface::Embedding { .. } => {
            if !matches!(
                LocalAdapterSpec::bundled(&m.model_version),
                Ok(LocalAdapterSpec::Embedding { .. })
            ) {
                return Err(ManifestError::Catalogue);
            }
            profiles.push(ModelProtocol::Embeddings.parameters());
        }
        ModelInterface::Image { .. } | ModelInterface::Transcription { .. } => {}
    }
    // Describes the marketplace envelope only. A model manifest cannot authorize a Worker, price, or Job.
    profiles.push(ModelProtocol::OrangeInference.parameters());
    let descriptor = CapabilityDescriptor {
        model_version: m.model_version.clone(),
        manifest_sha256: receipt.manifest_sha256.clone(),
        runtime: m.runtime.clone(),
        interface: m.interface.clone(),
        chat_template,
        text_generation,
        protocols: profiles,
    };
    let capability_sha256 =
        orange_protocol::request_digest("orange.model-capabilities.v1", &descriptor)
            .map_err(|_| ManifestError::Catalogue)?;
    let result = CapabilityReceipt {
        schema_version: 1,
        capability_sha256,
        descriptor,
    };
    result
        .verify_pinned(receipt, &result.capability_sha256)
        .map_err(|_| ManifestError::Catalogue)?;
    Ok(result)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn each_supported_reference_keeps_its_own_limits_and_template_provenance() {
        let pins: serde_json::Value =
            serde_json::from_str(include_str!("../capability-pins/bundled.v1.json"))
                .expect("client pins");
        assert_eq!(pins["schema_version"], 1);
        let mut seen = std::collections::HashSet::new();
        for model in manifest::bundled().expect("locked models") {
            let r = bundled(&model.receipt().manifest.model_version).expect("known capability");
            assert!(seen.insert(r.capability_sha256.clone()));
            assert_eq!(
                pins["models"][&r.descriptor.model_version]["manifest_sha256"],
                r.descriptor.manifest_sha256
            );
            assert_eq!(
                pins["models"][&r.descriptor.model_version]["capability_sha256"],
                r.capability_sha256
            );
            assert_eq!(
                r.capability_sha256,
                orange_protocol::request_digest("orange.model-capabilities.v1", &r.descriptor)
                    .expect("canonical digest")
            );
            assert_eq!(r.descriptor.interface, model.receipt().manifest.interface);
            let p = &r.descriptor.protocols;
            assert_eq!(
                p.last().expect("job").profile,
                ModelProtocol::OrangeInference
            );
            match r.descriptor.interface {
                ModelInterface::Text { .. } => {
                    assert_eq!(p.len(), 3);
                    assert_eq!(p[0].profile, ModelProtocol::Responses);
                    assert_eq!(p[1].profile, ModelProtocol::ChatCompletions);
                    let pin = r.descriptor.chat_template.expect("GGUF template");
                    assert_eq!(pin.utf8_bytes, 2509);
                    assert_eq!(
                        r.descriptor
                            .text_generation
                            .expect("text limits")
                            .max_output_tokens,
                        4096
                    );
                }
                ModelInterface::Embedding { .. } => {
                    assert_eq!(p.len(), 2);
                    assert_eq!(p[0].profile, ModelProtocol::Embeddings);
                    assert!(r.descriptor.chat_template.is_none());
                }
                _ => {
                    assert_eq!(p.len(), 1);
                    assert!(r.descriptor.text_generation.is_none());
                    assert!(r.descriptor.chat_template.is_none());
                }
            }
        }
        assert_eq!(seen.len(), 4);
        assert_eq!(
            pins["models"].as_object().expect("pinned versions").len(),
            seen.len()
        );
        assert!(matches!(
            bundled("unregistered"),
            Err(ManifestError::NotFound)
        ));
    }

    #[test]
    fn schemas_limits_and_runtime_manifests_must_match_the_authenticated_release() {
        let schema: serde_json::Value = serde_json::from_str(include_str!(
            "../../../server/contracts/json-schema/model-capabilities.v1.json"
        ))
        .expect("schema");
        let prior: serde_json::Value = serde_json::from_str(include_str!(
            "../../../server/contracts/json-schema/model-version.v1.json"
        ))
        .expect("manifest schema");
        for d in ["digest", "revision", "id", "runtime", "interface"] {
            assert_eq!(schema["$defs"][d], prior["$defs"][d]);
        }
        let validator = jsonschema::validator_for(&schema).expect("standalone schema");
        for model in manifest::bundled().expect("versions") {
            let r = bundled(&model.receipt().manifest.model_version).expect("profile");
            let value = serde_json::to_value(&r).expect("wire");
            assert!(validator.is_valid(&value));
            let received: CapabilityReceipt =
                serde_json::from_value(value.clone()).expect("strict wire");
            received
                .verify_pinned(model.receipt(), &r.capability_sha256)
                .expect("pinned client");
            let mut changed = value;
            changed["descriptor"]["protocols"][0]["cancellation"] =
                "instant_resource_release".into();
            assert!(!validator.is_valid(&changed));
            let mut forged: CapabilityReceipt = serde_json::from_value(changed).expect("wire data");
            forged.capability_sha256 =
                orange_protocol::request_digest("orange.model-capabilities.v1", &forged.descriptor)
                    .expect("digest");
            assert!(
                forged
                    .verify_pinned(model.receipt(), &r.capability_sha256)
                    .is_err()
            );
            assert!(
                forged
                    .verify_pinned(model.receipt(), &forged.capability_sha256)
                    .is_err()
            );
        }
    }
}
