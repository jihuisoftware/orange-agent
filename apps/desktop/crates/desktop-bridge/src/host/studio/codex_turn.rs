//! The paired device can run only after the pinned engine asks for the exact
//! approved text. A complete matching engine reply gates the journal commit.
//! Channel loss, cancellation and engine failure never cause a second POST.
use super::*;
use orange_agent_adapter::{AdapterError, Engine};
use orange_protocol::model::{GatewayIssue, ResponseCandidate};
use tokio::sync::{oneshot, watch};

pub(super) fn engine(pin: &str) -> Result<Engine> {
    [Engine::Orange, Engine::Codex]
        .into_iter()
        .find(|e| e.text_profile() == pin)
        .ok_or_else(|| failure("STUDIO_ENGINE_CHANGED"))
}

fn issue(e: AdapterError) -> BridgeError {
    failure(match e {
        AdapterError::Unavailable => "CODEX_UNAVAILABLE",
        AdapterError::Cancelled => "CHAT_CANCELLED",
        AdapterError::Timeout => "CODEX_TIMEOUT",
        _ => "CODEX_UNCONFIRMED",
    })
}

fn candidate(id: String, text: String) -> ResponseCandidate {
    ResponseCandidate {
        response_id: id,
        text,
        tool_calls: vec![],
        native_usage: None,
        finish_reason: "stop".into(),
    }
}

pub(super) struct Gate {
    answer: oneshot::Sender<ResponseCandidate>,
    verified: oneshot::Receiver<ResponseCandidate>,
}
impl Gate {
    pub(super) async fn verify(self, id: &str, text: &str) -> Result<()> {
        self.answer
            .send(candidate(id.into(), text.into()))
            .map_err(|_| changed())?;
        let reply = self.verified.await.map_err(|_| changed())?;
        if reply.response_id != id || reply.text != text {
            return Err(changed());
        }
        Ok(())
    }
}

pub(super) async fn drive<F: Future<Output = Result<()>>>(
    question: String,
    dispatch: impl FnOnce(Gate) -> F,
) -> Result<()> {
    let (ready, start) = oneshot::channel();
    let (answer, receipt) = oneshot::channel();
    let (accept, verified) = oneshot::channel();
    let (_stop, cancel) = watch::channel(false);
    let run = async {
        let response = Engine::Codex
            .turn(&question, cancel, async move {
                ready.send(()).map_err(|_| GatewayIssue::Cancelled)?;
                receipt.await.map_err(|_| GatewayIssue::Incomplete)
            })
            .await
            .map_err(issue)?;
        accept.send(response).map_err(|_| changed())
    };
    let caller = async {
        start.await.map_err(|_| changed())?;
        dispatch(Gate { answer, verified }).await
    };
    tokio::try_join!(run, caller)?;
    Ok(())
}

/// A reopened session may verify an already delivered result. It must not
/// enqueue a new device turn or consume anyone else's pending approval.
pub(in crate::host) async fn recover(question: String, id: &str, text: &str) -> Result<()> {
    let (_stop, cancel) = watch::channel(false);
    let reply = Engine::Codex
        .turn(&question, cancel, async {
            Ok(candidate(id.into(), text.into()))
        })
        .await
        .map_err(issue)?;
    if reply.response_id != id || reply.text != text {
        return Err(changed());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn changed_engine_does_not_downgrade_to_orange() {
        assert_eq!(
            engine(&Engine::Codex.text_profile()).unwrap(),
            Engine::Codex
        );
        assert!(engine("codex.text.v1.changed").is_err());
    }
    #[tokio::test]
    async fn a_different_turn_or_output_cannot_release_the_gate() {
        for (id, text) in [("other", "answer"), ("request", "different")] {
            let (answer, mut rx) = oneshot::channel();
            let (tx, verified) = oneshot::channel();
            tx.send(candidate(id.into(), text.into())).unwrap();
            assert!(
                Gate { answer, verified }
                    .verify("request", "answer")
                    .await
                    .is_err()
            );
            assert_eq!(rx.try_recv().unwrap().response_id, "request");
        }
    }
}
