//! A live session may discover its personal or currently joined team's logical write domain.
use super::*;
use orange_protocol::owner_authority::AuthorityBinding;
use sqlx::types::Json as DbJson;

fn private_owner(error: TeamError) -> UserApiError {
    match error {
        TeamError::Forbidden | TeamError::NotFound => {
            UserApiError(StatusCode::NOT_FOUND, "OWNER_NOT_FOUND")
        }
        other => other.into(),
    }
}

pub(super) async fn get(
    State(identity): State<Arc<UserIdentity>>,
    Path(owner): Path<String>,
    headers: HeaderMap,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
) -> Result<Json<AuthorityBinding>, UserApiError> {
    let mut guard = identity.authenticate(&headers).await?;
    if query.is_some() || !orange_protocol::valid_id(&owner) {
        return Err(AuthError::Invalid.into());
    }
    if guard.view().personal_owner_id != owner {
        let user = guard.view().user_id.clone();
        crate::team::organization_row(guard.transaction(), &owner, false)
            .await
            .map_err(private_owner)?;
        crate::team::membership(guard.transaction(), &owner, &user)
            .await
            .map_err(private_owner)?;
    }
    let binding: DbJson<AuthorityBinding> = sqlx::query_scalar(
        "SELECT jsonb_build_object('owner_id',owner_id,'state',state,'home_domain',home_domain,
         'authority_epoch',authority_epoch::text,'policy_version',policy_version::text)
         FROM public.owner_route_bindings WHERE owner_id=$1",
    )
    .bind(&owner)
    .fetch_optional(&mut **guard.transaction())
    .await?
    .ok_or(UserApiError(
        StatusCode::SERVICE_UNAVAILABLE,
        "OWNER_AUTHORITY_UNAVAILABLE",
    ))?;
    guard.finish().await?;
    Ok(Json(binding.0))
}

#[cfg(test)]
mod tests {
    use orange_protocol::owner_authority::AuthorityBinding;
    use serde_json::{Value, json};

    #[test]
    fn published_route_schema_and_rust_agree_on_shapes_and_full_integer_range() {
        let schema: Value = serde_json::from_str(include_str!(
            "../../../../server/contracts/json-schema/owner-authority.v1.json"
        ))
        .expect("published owner route schema");
        let validator = jsonschema::validator_for(&schema).expect("local owner route schema");
        for (state, domain, epoch, policy, valid) in [
            ("legacy", Value::Null, json!("0"), Value::Null, true),
            ("fenced", Value::Null, json!("0"), Value::Null, true),
            (
                "active",
                json!("us"),
                json!("9223372036854775807"),
                json!("9007199254740993"),
                true,
            ),
            ("fenced", json!("hk"), json!("2"), json!("1"), true),
            (
                "active",
                json!("jp"),
                json!("9223372036854775808"),
                json!("1"),
                false,
            ),
            ("active", json!("cn"), json!(1), json!("1"), false),
            ("fenced", Value::Null, json!("1"), Value::Null, false),
            ("legacy", Value::Null, json!("00"), Value::Null, false),
            ("active", json!("unknown"), json!("1"), json!("1"), false),
            ("active", json!("us"), json!("3"), json!("0"), false),
        ] {
            let example = json!({"owner_id":"tenant:one","state":state,"home_domain":domain,"authority_epoch":epoch,"policy_version":policy});
            assert_eq!(validator.is_valid(&example), valid, "{example}");
            assert_eq!(
                serde_json::from_value::<AuthorityBinding>(example.clone()).is_ok(),
                valid,
                "{example}"
            );
        }
    }
}
