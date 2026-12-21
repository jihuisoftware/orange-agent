use super::*;
use orange_protocol::team::{ResourceAccess, TeamRole};
/// Current user session, owner and organization are locked only during database
/// decisions. Object I/O always happens after committing/releasing this scope.
pub(crate) async fn scope(
    tx: &mut Tx<'_>,
    actor: &ArtifactActor,
    owner: &str,
    write: bool,
) -> Result<Option<TeamRole>, ArtifactError> {
    if !valid_id(owner) || write && !actor.write {
        return Err(ArtifactError::Forbidden);
    }
    let personal = authenticated_personal(tx, actor).await?;
    if (actor.order.is_some() || actor.media.is_some()) && owner != personal {
        return Err(ArtifactError::Forbidden);
    }
    user_scope(tx, &actor.user, owner, write).await
}
pub(super) async fn authenticated_personal(
    tx: &mut Tx<'_>,
    actor: &ArtifactActor,
) -> Result<String, ArtifactError> {
    let personal:Option<String>=sqlx::query_scalar("SELECT u.personal_owner_id FROM user_sessions s JOIN users u USING(user_id) JOIN owners o ON o.owner_id=u.personal_owner_id WHERE s.session_id=$1 AND s.user_id=$2 AND NOT s.revoked AND s.idle_expires_at>floor(extract(epoch FROM clock_timestamp()))::bigint AND s.absolute_expires_at>floor(extract(epoch FROM clock_timestamp()))::bigint AND u.active AND o.state='active' FOR SHARE OF s,u,o").bind(&actor.session).bind(&actor.user).fetch_optional(&mut **tx).await?;
    let personal = personal.ok_or(ArtifactError::Forbidden)?;
    check_desktop_grant(tx, actor, &personal).await?;
    Ok(personal)
}
pub(crate) async fn user_scope(
    tx: &mut Tx<'_>,
    user: &str,
    owner: &str,
    write: bool,
) -> Result<Option<TeamRole>, ArtifactError> {
    let personal:Option<String>=sqlx::query_scalar("SELECT u.personal_owner_id FROM users u JOIN owners o ON o.owner_id=u.personal_owner_id WHERE u.user_id=$1 AND u.active AND o.state='active' FOR SHARE OF u,o").bind(user).fetch_optional(&mut **tx).await?;
    let personal = personal.ok_or(ArtifactError::Forbidden)?;
    if personal == owner {
        return Ok(None);
    }
    crate::team::organization_row(tx, owner, false)
        .await
        .map_err(|_| ArtifactError::Forbidden)?;
    let role = crate::team::membership(tx, owner, user)
        .await
        .map_err(|_| ArtifactError::Forbidden)?;
    if !role.can_read_content() || write && !role.can_create_content() {
        return Err(ArtifactError::Forbidden);
    }
    Ok(Some(role))
}
/// Bind every personal output read to the original grant. A later invite
/// for the same peer cannot revive a withdrawn answer. Older reviews used
/// the hold as the source of truth; a listing-backed invite is not a friend.
pub(super) async fn personal_output_source(
    tx: &mut Tx<'_>,
    job: &str,
) -> Result<(), ArtifactError> {
    let withdrawn: Option<bool> = sqlx::query_scalar(
        "SELECT i.revoked_at IS NOT NULL FROM jobs j
           JOIN personal_text_reviews r USING(quote_id)
           LEFT JOIN personal_trial_holds h ON h.job_id=j.job_id AND h.quote_id=j.quote_id
           JOIN personal_invites i ON i.invite_id=coalesce(r.friend_id,h.invite_id)
          WHERE j.job_id=$1 AND i.listing_id IS NULL FOR SHARE OF i",
    )
    .bind(job)
    .fetch_optional(&mut **tx)
    .await?;
    if withdrawn == Some(true) {
        return Err(ArtifactError::NotFound);
    }
    Ok(())
}

pub(crate) async fn resource(
    tx: &mut Tx<'_>,
    actor: &ArtifactActor,
    owner: &str,
    row: &sqlx::postgres::PgRow,
    write: bool,
    deleted_metadata: bool,
) -> Result<(), ArtifactError> {
    if row.try_get::<String, _>("owner_id")? != owner {
        return Err(ArtifactError::NotFound);
    }
    let role = scope(tx, actor, owner, write).await?;
    if actor.media.is_some() {
        sqlx::query("SELECT 1 FROM personal_media_uploads WHERE artifact_id=$1 AND owner_id=$2 AND user_id=$3")
            .bind(row.try_get::<&str,_>("artifact_id")?).bind(owner).bind(&actor.user)
            .fetch_optional(&mut **tx).await?.ok_or(ArtifactError::NotFound)?;
    }
    resource_role(tx, &actor.user, owner, row, role, write, deleted_metadata).await
}
pub(super) async fn resource_role(
    tx: &mut Tx<'_>,
    user: &str,
    owner: &str,
    row: &sqlx::postgres::PgRow,
    role: Option<TeamRole>,
    write: bool,
    deleted_metadata: bool,
) -> Result<(), ArtifactError> {
    if row.try_get::<String, _>("owner_id")? != owner {
        return Err(ArtifactError::NotFound);
    }
    if !deleted_metadata && !write {
        crate::cloud_model::output_access(tx, row.try_get("artifact_id")?).await?;
    }
    let resource: Option<String> = row.try_get("resource_id")?;
    match (role, resource) {
        (None, None) => Ok(()),
        (Some(role), Some(id)) => {
            let exists:Option<String>=sqlx::query_scalar("SELECT resource_id FROM team_resources WHERE resource_id=$1 AND organization_id=$2 AND kind='artifact' AND ($3 OR NOT deleted) FOR SHARE").bind(&id).bind(owner).bind(deleted_metadata).fetch_optional(&mut **tx).await?;
            if exists.is_none() {
                return Err(ArtifactError::Forbidden);
            }
            crate::team::resource_permission(
                tx,
                user,
                &id,
                role,
                if write {
                    ResourceAccess::Write
                } else {
                    ResourceAccess::Read
                },
            )
            .await
            .map_err(|_| ArtifactError::Forbidden)
        }
        _ => Err(ArtifactError::Integrity),
    }?;
    if !deleted_metadata && row.try_get::<&str, _>("state")? == "available" {
        let live: bool = sqlx::query_scalar("SELECT orange_artifact_content_live($1)")
            .bind(row.try_get::<&str, _>("artifact_id")?)
            .fetch_one(&mut **tx)
            .await?;
        if !live {
            return Err(ArtifactError::RetentionExpired);
        }
    }
    if !write {
        let job: Option<String> =
            sqlx::query_scalar("SELECT job_id FROM worker_output_uploads WHERE artifact_id=$1")
                .bind(row.try_get::<String, _>("artifact_id")?)
                .fetch_optional(&mut **tx)
                .await?;
        if let Some(job) = job {
            if role.is_none() {
                personal_output_source(tx, &job).await?;
            }
            super::inputs::source_read_in(tx, &job, user).await?;
        }
    }
    Ok(())
}
pub(crate) async fn finish(mut tx: Tx<'_>, actor: &ArtifactActor) -> Result<(), ArtifactError> {
    let live:bool=sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM user_sessions WHERE session_id=$1 AND user_id=$2 AND NOT revoked AND idle_expires_at>floor(extract(epoch FROM clock_timestamp()))::bigint AND absolute_expires_at>floor(extract(epoch FROM clock_timestamp()))::bigint)").bind(&actor.session).bind(&actor.user).fetch_one(&mut *tx).await?;
    if let Some(grant) = actor.order.as_ref().or(actor.media.as_ref()) {
        check_desktop_grant(&mut tx, actor, &grant.owner).await?;
    }
    if !live {
        return Err(ArtifactError::Forbidden);
    }
    tx.commit().await.map_err(upload_admission_error)?;
    Ok(())
}

pub(super) async fn stamp(
    tx: &mut Tx<'_>,
    row: &sqlx::postgres::PgRow,
) -> Result<ReadStamp, ArtifactError> {
    let resource: Option<String> = row.try_get("resource_id")?;
    if let Some(resource) = resource {
        let (organization,acl):(i64,i64)=sqlx::query_as("SELECT o.policy_version,r.acl_version FROM team_resources r JOIN organizations o ON o.organization_id=r.organization_id WHERE r.resource_id=$1 FOR SHARE OF o,r").bind(resource).fetch_one(&mut **tx).await?;
        Ok(ReadStamp {
            organization: Some(organization),
            acl: Some(acl),
        })
    } else {
        Ok(ReadStamp {
            organization: None,
            acl: None,
        })
    }
}

async fn check_desktop_grant(
    tx: &mut Tx<'_>,
    actor: &ArtifactActor,
    personal: &str,
) -> Result<(), ArtifactError> {
    let (g, purpose) = match (&actor.order, &actor.media) {
        (Some(g), None) => (g, "text:order"),
        (None, Some(g)) => (g, "media:manage"),
        (None, None) => return Ok(()),
        _ => return Err(ArtifactError::Forbidden),
    };
    if personal != g.owner {
        return Err(ArtifactError::Forbidden);
    }
    let expiry:Option<i64>=sqlx::query_scalar("SELECT least(g.expires_unix,s.idle_expires_at,s.absolute_expires_at)
        FROM personal_job_grants g JOIN personal_job_pairings p ON p.pairing_id=g.grant_id
        AND p.session_id=g.session_id AND p.owner_id=g.owner_id AND p.user_id=g.user_id AND p.accepted
        AND p.desktop_scope=g.desktop_scope AND p.verifier=g.verifier
        JOIN user_sessions s ON s.session_id=g.session_id AND s.user_id=g.user_id
        JOIN users u ON u.user_id=s.user_id AND u.personal_owner_id=g.owner_id
        JOIN owners o ON o.owner_id=g.owner_id
        WHERE g.grant_id=$1::text::uuid AND g.verifier=$2 AND g.session_id=$3 AND g.user_id=$4
        AND g.owner_id=$5 AND g.desktop_scope=$6 AND NOT g.revoked AND NOT s.revoked
        AND u.active AND o.state='active' FOR SHARE OF g,p,s,u,o")
        .bind(&g.id).bind(&g.verifier).bind(&actor.session).bind(&actor.user).bind(personal).bind(purpose)
        .fetch_optional(&mut **tx).await?;
    let now: i64 =
        sqlx::query_scalar("SELECT floor(extract(epoch FROM clock_timestamp()))::bigint")
            .fetch_one(&mut **tx)
            .await?;
    if expiry.is_none_or(|until| until <= now) {
        return Err(ArtifactError::Forbidden);
    }
    Ok(())
}
