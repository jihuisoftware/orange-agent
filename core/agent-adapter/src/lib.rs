//! Orange owns the model route, input and limits. An engine may request
//! one generation, never choose a model, grant project access or submit a job.
mod codex;
mod gateway;
mod project;
pub use project::ProjectRead;

use orange_protocol::model::{GatewayIssue, ResponseCandidate};
use tokio::sync::watch;

#[derive(Debug, thiserror::Error)]
pub enum AdapterError {
    #[error("no approved excerpts matched")]
    NoMatches,
    #[error("unsupported or missing local engine")]
    Unavailable,
    #[error("invalid engine request")]
    Invalid,
    #[error("unexpected engine protocol or authority")]
    Protocol,
    #[error("local engine disconnected")]
    Disconnected,
    #[error("engine deadline exceeded")]
    Timeout,
    #[error("turn cancelled")]
    Cancelled,
    #[error("local model failed")]
    Model(GatewayIssue),
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Engine {
    #[default]
    Orange,
    Codex,
}

pub type Result<T> = std::result::Result<T, AdapterError>;
pub type Candidate = std::result::Result<ResponseCandidate, GatewayIssue>;

/// A turn is scoped to the caller's existing cancellation ticket. The
/// host supplies a lazy future, which cannot be run twice. No fallback.
impl Engine {
    /// Versioned capability for a single local, tool-free text role. A
    /// project MCP grant must never travel through the collaboration path.
    pub fn text_profile(self) -> String {
        use sha2::{Digest, Sha256};
        match self {
            Self::Orange => "orange.text.v1".into(),
            Self::Codex => {
                let mut hash = Sha256::new();
                hash.update(codex::PIN);
                hash.update(include_bytes!("profile.toml"));
                format!("codex.text.v1.{}", hex::encode(hash.finalize()))
            }
        }
    }

    /// Must run before reserving a mission step. No process, socket or
    /// provider request is created by this availability check.
    pub fn verify_text_profile(self, expected: &str) -> Result<()> {
        if expected != self.text_profile() {
            return Err(AdapterError::Protocol);
        }
        if self == Self::Codex {
            codex::executable()?;
        }
        Ok(())
    }

    /// Prepare a text-only request for an asynchronous inference provider.
    /// Never include CLI metadata, history, or any credential in the transfer.
    /// The caller must still obtain a fresh provider-specific approval.
    pub async fn deferred_text(self, question: &str) -> Result<String> {
        if question.trim().is_empty() || question.len() > 8192 || question.contains('\0') {
            return Err(AdapterError::Invalid);
        }
        match self {
            Self::Orange => Ok(question.to_owned()),
            Self::Codex => codex::handoff(question, None).await,
        }
    }

    pub async fn turn(
        self,
        question: &str,
        cancel: watch::Receiver<bool>,
        model: impl Future<Output = Candidate>,
    ) -> Result<ResponseCandidate> {
        if *cancel.borrow() {
            return Err(AdapterError::Cancelled);
        }
        match self {
            Self::Orange => model.await.map_err(AdapterError::Model),
            Self::Codex => {
                if question.trim().is_empty() || question.len() > 8192 || question.contains('\0') {
                    return Err(AdapterError::Invalid);
                }

                codex::run(question, cancel, None, |_| model).await
            }
        }
    }
}

/// Prepare an asynchronous project turn. Only a single preselected block of
/// numbered evidence is served over MCP. The host still owns the prompt and
/// requires a separate, exact device approval before any model request.
pub async fn project_handoff(question: &str, scope: ProjectRead) -> Result<String> {
    if question.trim().is_empty() || question.contains('\0') || question.len() > 3000 {
        return Err(AdapterError::Invalid);
    }
    codex::handoff(question, Some(scope)).await
}

/// Explicit project mode. The model future receives only validated MCP
/// results in selection order. No fallback to broader context.
pub async fn project_turn<Fut: Future<Output = Candidate>>(
    question: &str,
    scope: ProjectRead,
    cancel: watch::Receiver<bool>,
    model: impl FnOnce(Vec<String>) -> Fut,
) -> Result<ResponseCandidate> {
    if question.trim().is_empty() || question.contains('\0') || question.len() > 3000 {
        return Err(AdapterError::Invalid);
    }
    if *cancel.borrow() {
        return Err(AdapterError::Cancelled);
    }
    codex::run(question, cancel, Some(scope), model).await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn text_profiles_never_fall_back_to_another_engine() {
        let native = Engine::Orange.text_profile();
        let codex = Engine::Codex.text_profile();
        assert!(Engine::Orange.verify_text_profile(&native).is_ok());
        assert!(Engine::Orange.verify_text_profile(&codex).is_err());
        assert!(Engine::Codex.verify_text_profile(&native).is_err());
        assert!(Engine::Codex.verify_text_profile("codex.text.v0").is_err());
    }

    #[tokio::test]
    async fn cancellation_and_invalid_prompts_never_call_model() {
        let (stop, cancel) = watch::channel(false);
        assert!(matches!(
            Engine::Codex
                .turn(" ", cancel.clone(), async { panic!("invalid") })
                .await,
            Err(AdapterError::Invalid)
        ));
        stop.send(true).expect("cancel");
        for engine in [Engine::Orange, Engine::Codex] {
            assert!(matches!(
                engine
                    .turn("test", cancel.clone(), async { panic!("cancelled") })
                    .await,
                Err(AdapterError::Cancelled)
            ));
        }
    }
}
