//! Single-answer reads never submit an order or persist the response.
use super::{account, failure, personal_jobs, personal_order};
use crate::{
    actor,
    api::{
        host::BridgeError,
        personal_result::{TextAnswer, TextResultKey},
    },
};
use orange_protocol::personal_result::{MAX_BYTES, PersonalTextResult, result_id};
use reqwest::{Client, header};

pub(super) const MAX_WIRE: usize = MAX_BYTES + 8192;
static READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

fn invalid() -> BridgeError {
    failure("RESULT_INVALID")
}

fn route(k: &TextResultKey) -> Result<String, BridgeError> {
    if ![&k.user_id, &k.owner_id, &k.invocation_id, &k.job_id]
        .into_iter()
        .all(|v| result_id(v))
    {
        return Err(invalid());
    }
    Ok(format!(
        "/api/v1/automation/text-result/orders/{}/jobs/{}",
        k.invocation_id, k.job_id
    ))
}

async fn session(
    handle: &str,
    reference: &str,
    key: &TextResultKey,
) -> Result<(Client, header::HeaderValue), BridgeError> {
    let handle = handle.to_owned();
    let reference = reference.to_owned();
    let key = key.clone();
    actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let (client, auth, service) = personal_jobs::result_session(host, &reference)?;
        if !personal_order::known_order(
            &host.root,
            &service,
            &key.user_id,
            &key.owner_id,
            &key.invocation_id,
            &key.job_id,
        )? {
            return Err(failure("RESULT_UNKNOWN_ORDER"));
        }
        Ok((client, auth))
    })
    .await
}

pub(super) fn decode(key: &TextResultKey, bytes: &[u8]) -> Result<TextAnswer, BridgeError> {
    if bytes.len() > MAX_WIRE {
        return Err(invalid());
    }
    let answer: PersonalTextResult = serde_json::from_slice(bytes).map_err(|_| invalid())?;
    if !answer.matches(&key.user_id, &key.owner_id, &key.invocation_id, &key.job_id) {
        return Err(invalid());
    }
    Ok(TextAnswer {
        commit_id: answer.commit_id,
        text: answer.text,
        text_sha256: answer.text_sha256,
    })
}

pub(crate) async fn read(
    handle: String,
    reference: String,
    key: TextResultKey,
) -> Result<TextAnswer, BridgeError> {
    let path = route(&key)?;
    let _permit = READS.try_acquire().map_err(|_| failure("RESULT_BUSY"))?;
    let (client, auth) = session(&handle, &reference, &key).await?;
    let mut url = account::profile()?.0;
    url.set_path(&path);
    let response = client
        .get(url)
        .header(header::AUTHORIZATION, auth)
        .header(header::ACCEPT, "application/json")
        .send()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?;
    let bytes = checked_body(response, MAX_WIRE).await?;
    let answer = decode(&key, &bytes)?;
    session(&handle, &reference, &key).await?;
    Ok(answer)
}

pub(super) async fn checked_body(
    mut response: reqwest::Response,
    limit: usize,
) -> Result<Vec<u8>, BridgeError> {
    match response.status().as_u16() {
        200 => (),
        401 | 403 => return Err(failure("ACCOUNT_KEY_INACTIVE")),
        404 => return Err(failure("RESULT_NOT_VISIBLE")),
        410 => return Err(failure("RESULT_EXPIRED")),
        422 => return Err(invalid()),
        _ => return Err(failure("ACCOUNT_READ_UNCONFIRMED")),
    }
    if response.content_length().is_some_and(|n| n > limit as u64)
        || response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(';').next())
            != Some("application/json")
        || !response
            .headers()
            .get_all(header::CACHE_CONTROL)
            .iter()
            .filter_map(|v| v.to_str().ok())
            .flat_map(|s| s.split(','))
            .any(|s| s.trim().eq_ignore_ascii_case("no-store"))
    {
        return Err(invalid());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| failure("ACCOUNT_CONNECTION_FAILED"))?
    {
        if chunk.len() > limit - bytes.len() {
            return Err(invalid());
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use sha2::{Digest, Sha256};
    fn key() -> TextResultKey {
        TextResultKey {
            user_id: "user".into(),
            owner_id: "owner".into(),
            invocation_id: "i".into(),
            job_id: "j".into(),
        }
    }
    #[test]
    fn only_original_identifiers_can_form_a_read_route() {
        let mut k = key();
        assert_eq!(
            route(&k).expect("relative path"),
            "/api/v1/automation/text-result/orders/i/jobs/j"
        );
        for id in ["..", ".", "x/y", "x#fragment", "%2F", "x?token"] {
            k.job_id = id.into();
            assert!(route(&k).is_err());
        }
    }
    #[test]
    fn verified_text_only_and_no_cross_order_or_rewritten_response() {
        let text = "  模型\n<test>🍊  ";
        let v = json!({"user_id":"user","owner_id":"owner","invocation_id":"i","job_id":"j",
            "commit_id":"c","text":text,"text_sha256":hex::encode(Sha256::digest(text.as_bytes()))});
        assert_eq!(
            decode(&key(), v.to_string().as_bytes())
                .expect("answer")
                .text,
            text
        );
        for field in [
            "user_id",
            "owner_id",
            "invocation_id",
            "job_id",
            "text",
            "text_sha256",
            "signed_url",
        ] {
            let mut other = v.clone();
            other[field] = json!("unrelated");
            assert!(decode(&key(), other.to_string().as_bytes()).is_err());
        }
        let duplicate = v.to_string().replacen('{', "{\"text\":\"other\",", 1);
        assert!(decode(&key(), duplicate.as_bytes()).is_err());
        assert!(decode(&key(), &vec![0; MAX_WIRE + 1]).is_err());
    }
}
