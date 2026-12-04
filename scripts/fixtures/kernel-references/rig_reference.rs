//! Test executable compiled inside the pinned rig-core package. It only projects messages.
use rig_core::message::{AssistantContent, ToolName, ToolResultContent};
use serde::Deserialize;
use serde_json::{Value, json};
use std::io::{self, Read};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Proposal {
    id: String,
    tool: String,
    arguments: Value,
}

fn project(request: Proposal) -> Result<Value, &'static str> {
    if request.id.is_empty() || request.id.len() > 128 || request.tool != "read_file" {
        return Err("unknown model call or tool");
    }
    if !request.arguments.is_object() {
        return Err("tool arguments must already be an object");
    }
    let name = ToolName::new(request.tool).map_err(|_| "empty name")?;
    let AssistantContent::ToolCall(call) = AssistantContent::tool_call(request.id, name, request.arguments) else {
        return Err("missing call");
    };
    let id = call.id.provider().ok_or("provider call ID required")?.as_str();
    if call.function.invalid_arguments.is_some() {
        return Err("invalid arguments");
    }
    // Only check result identity. No local tool has been called by the reference process.
    let pairing = call.result(vec![ToolResultContent::text("identity fixture")]);
    if pairing.call != call.id || pairing.name != call.function.name {
        return Err("call and result identity differ");
    }
    Ok(json!({"id":id,"tool":call.function.name.as_str(),"arguments":call.function.arguments,
              "paired_result_id":pairing.call.to_string()}))
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut bytes=Vec::new();
    io::stdin().take(65537).read_to_end(&mut bytes)?;
    if bytes.len()>65536 { return Err("oversize proposal".into()); }
    let projected=project(serde_json::from_slice(&bytes)?)?;
    println!("{}",serde_json::to_string(&projected)?);
    Ok(())
}
