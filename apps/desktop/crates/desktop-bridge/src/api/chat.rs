//! Local, ephemeral text only. No workspace, remote endpoint or tool authority.
use super::host::BridgeError;

pub async fn prepare_local_chat(handle: String) -> Result<String, BridgeError> {
    crate::host::chat::prepare(handle).await
}

pub async fn answer_local_chat(
    handle: String,
    request_id: String,
    model_id: String,
    history: Vec<String>,
    question: String,
) -> Result<String, BridgeError> {
    crate::host::chat::answer(handle, request_id, model_id, history, question).await
}

pub async fn cancel_local_chat(handle: String, request_id: String) -> Result<(), BridgeError> {
    crate::actor::cancel_chat(&handle, &request_id)
}
