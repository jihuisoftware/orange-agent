//! Manual local acceptance. Run via scripts/check_agent_adapter.py.
#[cfg(unix)]
#[tokio::main(flavor = "current_thread")]
async fn main() {
    use orange_agent_adapter::{AdapterError, Engine};
    use orange_model_runtime::llama::LlamaClient;
    use orange_protocol::model::{GatewayIssue, GenerateRequest, Message, Role};
    use tokio::sync::watch;
    let dir = std::path::PathBuf::from(
        std::env::args_os()
            .nth(1)
            .expect("isolated model directory"),
    );
    let model = "orange-local";
    let client = LlamaClient::private_socket(
        &dir.join("a.sock"),
        std::fs::read_to_string(dir.join("token")).expect("ephemeral key"),
        model.into(),
        4096,
    )
    .expect("private model");
    client.health().await.expect("healthy model");
    let question = "Reply only with the word orange.";
    let (stop, cancel) = watch::channel(false);
    for engine in [Engine::Orange, Engine::Codex] {
        let request = GenerateRequest {
            invocation_id: uuid::Uuid::new_v4().to_string(),
            model_version: model.into(),
            messages: vec![Message::plain(Role::User, question.into())],
            tools: vec![],
            max_output_tokens: 64,
        };
        let answer = engine
            .turn(question, cancel.clone(), async {
                client
                    .generate(&request, cancel.clone())
                    .await
                    .map_err(GatewayIssue::from)
            })
            .await
            .expect("verified engine turn");
        assert!(answer.text.to_lowercase().contains("orange") && answer.tool_calls.is_empty());
        println!("PASS {engine:?} real_model=true text=true tools=0");
    }
    let result = Engine::Codex
        .turn(question, cancel.clone(), async {
            stop.send(true).expect("cancel active generation");
            std::future::pending().await
        })
        .await;
    assert!(matches!(result, Err(AdapterError::Cancelled)));
    println!("PASS interrupted during model request");
    let result = Engine::Codex
        .turn(question, cancel, async {
            panic!("cancelled before launch")
        })
        .await;
    assert!(matches!(result, Err(AdapterError::Cancelled)));
    println!("PASS cancelled before dispatch");
}

#[cfg(not(unix))]
fn main() {
    panic!("requires the local Unix model fixture");
}
