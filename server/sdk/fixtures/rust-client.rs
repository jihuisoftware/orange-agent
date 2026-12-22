use orange_agent_sdk::{AccountClient, Error};
use serde_json::{Value, json};
use std::io::Read;

async fn invoke(input: &Value) -> Result<Value, Error> {
    let client = AccountClient::new(
        input["origin"].as_str().ok_or(Error::InvalidInput)?,
        input["token"].as_str().ok_or(Error::InvalidInput)?,
    )?;
    let client = if input["strict"].as_bool().unwrap_or(false) {
        client.require_version()
    } else {
        client
    };
    match input["op"].as_str() {
        Some("wallet") => Ok(json!(client.wallet().await?)),
        Some(op @ ("budgets" | "earnings")) => {
            let limit = match input.get("limit") {
                Some(n) => u8::try_from(n.as_u64().ok_or(Error::InvalidInput)?)
                    .map_err(|_| Error::InvalidInput)?,
                None => 50,
            };
            let after = input
                .get("after")
                .map(|v| v.as_str().ok_or(Error::InvalidInput))
                .transpose()?;
            if op == "earnings" {
                Ok(json!(client.earnings(after, limit).await?))
            } else {
                Ok(json!(client.budgets(after, limit).await?))
            }
        }
        Some("closure") => Ok(json!(
            client
                .budget_closure(input["root"].as_str().ok_or(Error::InvalidInput)?)
                .await?
        )),
        _ => Err(Error::InvalidInput),
    }
}
fn main() {
    let mut buf = Vec::new();
    std::io::stdin().take(8193).read_to_end(&mut buf).unwrap();
    assert!(buf.len() <= 8192);
    let req: Value = serde_json::from_slice(&buf).unwrap();
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let report = match rt.block_on(invoke(&req)) {
        Ok(value) => json!({"value":value}),
        Err(Error::Api { status, code, .. }) => json!({"error":"api","status":status,"code":code}),
        Err(Error::InvalidInput) => json!({"error":"input"}),
        Err(Error::InvalidResponse) => json!({"error":"response"}),
        Err(Error::Transport) => json!({"error":"transport"}),
    };
    println!("{report}");
}
