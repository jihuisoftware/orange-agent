//! The node admission policy is distinct from physical execution, cleanup and device commands.
use super::*;

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Payload {
    pub node_id: String,
    pub change: Change,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(tag = "mode", rename_all = "snake_case", deny_unknown_fields)]
pub enum Change {
    Set { limit: u16 },
    Default {},
}
impl Change {
    fn value(&self) -> Option<i32> {
        match self {
            Self::Set { limit } => Some(i32::from(*limit)),
            Self::Default {} => None,
        }
    }
}
impl Payload {
    pub(super) fn validate(&self, r: &ActionRequest) -> Result<(), AdminError> {
        if r.action_type != "node.output_limit"
            || r.scope.environment != "dev"
            || !id(&self.node_id)
            || self.change.value().is_some_and(|v| v > 1024)
        {
            return Err(AdminError::Invalid);
        }
        let (rev, prior) = r
            .target_version
            .strip_prefix("output-limit-v")
            .and_then(|s| s.split_once('-'))
            .ok_or(AdminError::Invalid)?;
        if !rev
            .parse::<i64>()
            .is_ok_and(|v| v > 0 && v.to_string() == rev)
            || !(prior == "default"
                || prior
                    .parse::<u16>()
                    .is_ok_and(|v| v <= 1024 && v.to_string() == prior))
        {
            return Err(AdminError::Invalid);
        }
        Ok(())
    }
}
struct Policy {
    revision: i64,
    limit: Option<i32>,
    effective: i32,
}
impl Policy {
    fn version(&self) -> String {
        format!(
            "output-limit-v{}-{}",
            self.revision,
            self.limit
                .map_or_else(|| "default".into(), |v| v.to_string())
        )
    }
}
async fn locked(tx: &mut Tx<'_>, scope: &Scope, node: &str) -> Result<Policy, AdminError> {
    sqlx::query("SELECT node_id FROM nodes WHERE node_id=$1 AND environment=$2 AND (($3='platform' AND $4='platform') OR ($3='region' AND region_id=$4)
        OR ($3='tenant' AND owner_id=$4) OR ($3='resource' AND node_id=$4)) FOR SHARE")
        .bind(node).bind(&scope.environment).bind(&scope.kind).bind(&scope.scope_id).fetch_optional(&mut **tx).await?.ok_or(AdminError::NotFound)?;
    // Share-lock the admission row first. Take the revision from a fresh statement after any wait.
    let limit: Option<i32> = sqlx::query_scalar(
        "SELECT limit_override FROM artifact_upload_limits WHERE node_id=$1 FOR SHARE",
    )
    .bind(node)
    .fetch_one(&mut **tx)
    .await?;
    let (revision,effective):(i64,i32)=sqlx::query_as("SELECT v.revision,l.writer_limit FROM node_output_policy_versions v
        JOIN effective_artifact_upload_limits l ON l.kind='node' AND l.subject=v.node_id WHERE v.node_id=$1")
        .bind(node).fetch_one(&mut **tx).await?;
    Ok(Policy {
        revision,
        limit,
        effective,
    })
}
async fn checked(tx: &mut Tx<'_>, r: &ActionRequest, p: &Payload) -> Result<Policy, AdminError> {
    p.validate(r)?;
    let policy = locked(tx, &r.scope, &p.node_id).await?;
    if policy.version() != r.target_version {
        return Err(AdminError::Precondition);
    }
    if policy.limit == p.change.value() {
        return Err(AdminError::Conflict);
    }
    Ok(policy)
}
pub(super) async fn target(
    tx: &mut Tx<'_>,
    r: &ActionRequest,
    p: &Payload,
) -> Result<(i64, String), AdminError> {
    Ok((
        checked(tx, r, p).await?.revision,
        "output_policy".to_owned(),
    ))
}
pub(super) async fn apply(
    tx: &mut Tx<'_>,
    r: &ActionRequest,
    p: &Payload,
    action: &str,
    maker: &str,
    checker: &str,
) -> Result<(), AdminError> {
    if maker == checker {
        return Err(AdminError::Forbidden);
    }
    let previous = checked(tx, r, p).await?;
    let next = p.change.value();
    let changed=sqlx::query("UPDATE artifact_upload_limits SET limit_override=$2 WHERE node_id=$1 AND limit_override IS NOT DISTINCT FROM $3")
        .bind(&p.node_id).bind(next).bind(previous.limit).execute(&mut **tx).await?;
    if changed.rows_affected() != 1 {
        return Err(AdminError::Precondition);
    }
    let version = previous
        .revision
        .checked_add(1)
        .ok_or(AdminError::Unavailable)?;
    sqlx::query("INSERT INTO node_output_policy_changes(action_id,node_id,old_override,new_override,prior_revision,applied_revision,maker_id,checker_id)
        VALUES($1,$2,$3,$4,$5,$6,$7,$8)").bind(action).bind(&p.node_id).bind(previous.limit).bind(next)
        .bind(previous.revision).bind(version).bind(maker).bind(checker).execute(&mut **tx).await?;
    Ok(())
}
pub async fn review(
    State(identity): State<Arc<AdminIdentity>>,
    headers: HeaderMap,
    Path(node): Path<String>,
    query: Result<Query<super::super::routes::ScopedQuery>, QueryRejection>,
) -> Result<Response, AdminError> {
    let scope = query.map_err(|_| AdminError::Invalid)?.0.single_scope()?;
    if !id(&node) || scope.environment != identity.config.environment {
        return Err(AdminError::Invalid);
    }
    let mut tx = begin(&identity).await?;
    let session = identity.current_in(&headers, &mut tx).await?;
    let deadline = actor(&mut tx, &session.view.principal_id, &scope, &["nodes.read"]).await?;
    let policy = locked(&mut tx, &scope, &node).await?;
    let doc = json!({"scope":scope,"node_id":node,"limit_override":policy.limit,"effective_limit":policy.effective,"target_version":policy.version()});
    commit_node_read(
        &identity,
        &headers,
        tx,
        NodeAudit {
            scope: &scope,
            principal: &session.view.principal_id,
            deadline,
            node: &node,
            event: "node.output_limit_read",
        },
    )
    .await?;
    Ok(Json(doc).into_response())
}
