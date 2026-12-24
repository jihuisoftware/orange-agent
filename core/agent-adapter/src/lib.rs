//! Orange owns the model route, input and limits. An engine may request
//! one generation, never choose a model, authorize a tool or submit a job.
mod codex;
mod gateway;

use orange_protocol::model::{GatewayIssue, ResponseCandidate};
use tokio::sync::watch;

#[derive(Debug, thiserror::Error)]
pub enum AdapterError {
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

                codex::run(question, cancel, model).await
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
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
