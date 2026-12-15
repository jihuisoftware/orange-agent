use super::{BridgeError, failure, local_txt};
use orange_protocol::model::{GenerateRequest, Message, Role};
use std::time::Duration;
use tokio::sync::watch;
use uuid::Uuid;

fn request(
    id: String,
    model: String,
    history: Vec<String>,
    question: String,
    context: u32,
) -> Result<GenerateRequest, BridgeError> {
    if history.len() > 16
        || !history.len().is_multiple_of(2)
        || history
            .iter()
            .chain([&question])
            .any(|s| s.trim().is_empty() || s.contains('\0'))
    {
        return Err(failure("CHAT_INVALID"));
    }
    let mut messages = vec![Message::plain(Role::System,
        "Answer the user directly. Use the previous conversation when relevant. You have no tools or file access.".into())];
    for (i, content) in history.into_iter().enumerate() {
        messages.push(Message::plain(
            if i % 2 == 0 {
                Role::User
            } else {
                Role::Assistant
            },
            content,
        ));
    }
    messages.push(Message::plain(Role::User, question));
    if messages.iter().map(|m| m.content.len() + 32).sum::<usize>() + 512 > context as usize {
        return Err(failure("CHAT_LIMIT"));
    }
    let request = GenerateRequest {
        invocation_id: id,
        model_version: model,
        messages,
        tools: vec![],
        max_output_tokens: 256,
    };
    request.validate().map_err(|_| failure("CHAT_INVALID"))?;
    Ok(request)
}

pub(crate) async fn prepare(handle: String) -> Result<String, BridgeError> {
    crate::actor::call(handle.clone(), move |r, _| {
        let _ = r.current(&handle)?;
        let id = Uuid::new_v4().to_string();
        let (tx, _) = watch::channel(false);
        r.signals.lock().map_err(|_| failure("HOST_INTERNAL"))?.chat = Some((id.clone(), tx));
        Ok(id)
    })
    .await
}

pub(crate) async fn answer(
    handle: String,
    id: String,
    model: String,
    history: Vec<String>,
    question: String,
) -> Result<String, BridgeError> {
    perform(handle, id, model, history, question, Delivery::Final).await
}

pub(super) enum Delivery {
    Final,
    Saved(Option<orange_agent_runtime::workspace::WorkspaceGrant>),
    Attachment(orange_agent_runtime::workspace::WorkspaceGrant),
}

tokio::task_local! {
    static PREVIEW: (String, watch::Sender<String>);
}
pub(super) fn preview_sender(id: &str) -> Option<watch::Sender<String>> {
    PREVIEW
        .try_with(|(request, sender)| (request == id).then(|| sender.clone()))
        .ok()
        .flatten()
}

pub(super) async fn perform(
    handle: String,
    id: String,
    model: String,
    history: Vec<String>,
    question: String,
    delivery: Delivery,
) -> Result<String, BridgeError> {
    crate::actor::call(handle.clone(),move |r,rt|{
        let signals=r.signals.clone();
        let mut stop={
            let state=signals.lock().map_err(|_|failure("HOST_INTERNAL"))?;
            let (_,sender)=state.chat.as_ref().filter(|(expected,_)|expected==&id).ok_or_else(||failure("CHAT_STALE"))?;
            sender.subscribe()
        };
        let result=(||{
            let connection=local_txt::model(r.current(&handle)?)?;
            if connection.view.model_id!=model{return Err(failure("CHAT_MODEL_CHANGED"));}
            if connection.view.display_name=="orange-local-qwen-coder-v1"{return Err(failure("MODEL_CAPABILITY_UNAVAILABLE"));}
            let input=request(id.clone(),model,history,question,connection.view.context_tokens)?;
            let grant=match &delivery{
                Delivery::Saved(g)=>g.as_ref(),
                Delivery::Attachment(g)=>Some(g),
                Delivery::Final=>None,
            };
            let revoked=||grant.is_some_and(|g|g.is_revoked());
            if *stop.borrow()||revoked(){return Err(failure("CHAT_CANCELLED"));}
            let live=if let Delivery::Saved(g)=&delivery{
                let (sender,receiver)=watch::channel(String::new());
                signals.lock().map_err(|_|failure("HOST_INTERNAL"))?.live_chat=Some(crate::actor::LiveChat{
                    request:id.clone(),receiver,grant:g.clone()
                });
                Some(sender)
            }else{None};
            let response=rt.block_on(async{
                let cancel=stop.clone();
                let generate=async{
                    let response=connection.gateway.generate_observed(&input,cancel);
                    match live {
                        Some(sender)=>PREVIEW.scope((id,sender),response).await,
                        None=>response.await
                    }
                };
                tokio::select!{
                    biased;
                    _=stop.changed()=>Err(failure("CHAT_CANCELLED")),
                    _=async{while !revoked(){tokio::time::sleep(Duration::from_millis(75)).await}},if grant.is_some()=>Err(failure("STUDIO_LOCKED")),
                    output=tokio::time::timeout(Duration::from_secs(120),generate)=>{
                        output.ok().and_then(Result::ok).ok_or_else(||failure("CHAT_UNCONFIRMED"))
                    }
                }
            })?;
            if *stop.borrow()||revoked(){return Err(failure("CHAT_CANCELLED"));}
            if response.finish_reason!="stop" || !response.tool_calls.is_empty() || response.text.trim().is_empty() || response.text.len()>16384 {
                return Err(failure("CHAT_UNCONFIRMED"));
            }
            Ok(response.text)
        })();
        let mut state=signals.lock().map_err(|_|failure("HOST_INTERNAL"))?;
        state.live_chat=None;
        state.chat=None;
        result
    }).await
}

#[cfg(test)]
mod tests {
    use super::*;
    fn make(h: Vec<String>, q: &str) -> Result<GenerateRequest, BridgeError> {
        request(
            Uuid::new_v4().to_string(),
            "orange-local-qwen-v1".into(),
            h,
            q.into(),
            4096,
        )
    }
    #[test]
    fn history_is_complete_pairs_and_never_tools() {
        let r = make(vec!["first".into(), "reply".into()], "follow-up").expect("valid");
        assert_eq!(r.messages.len(), 4);
        assert_eq!(r.messages[2].role, Role::Assistant);
        assert_eq!(r.messages[3].content, "follow-up");
        assert!(r.tools.is_empty());
        assert!(make(vec!["only".into()], "next").is_err());
        assert!(make(vec!["input".into(); 18], "next").is_err());
        assert!(make(vec![], "  ").is_err());
        assert!(make(vec![], &"橙".repeat(1300)).is_err());
    }
}
