//! Purpose-bound desktop sign-in. Browser proof and the application-held key
//! must meet in one transaction before any read permission exists.
use super::*;
use sqlx::Row;
use users::DesktopScope;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Challenge {
    grant: String,
    verifier: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Approval {
    proof: String,
    scope: String,
}

pub(super) fn router() -> Router<Arc<UserIdentity>> {
    let mut router = Router::new();
    for (name, scope) in [
        ("job", DesktopScope::Job),
        ("supply", DesktopScope::Supply),
        ("supply-control", DesktopScope::Control),
        ("supply-interrupt", DesktopScope::Interrupt),
        ("supply-settings", DesktopScope::Settings),
        ("supply-statement", DesktopScope::Statement),
        ("media", DesktopScope::Media),
        ("text-stream", DesktopScope::TextStream),
        ("text-cancel", DesktopScope::TextCancel),
        ("text-result", DesktopScope::TextResult),
        ("delivery-review", DesktopScope::Review),
        ("supply-sharing", DesktopScope::Sharing),
        ("text-order", DesktopScope::Order),
        ("test-checkout", DesktopScope::Checkout),
        ("test-refund", DesktopScope::Refund),
        ("wallet-activity", DesktopScope::Activity),
    ] {
        router = router.merge(
            Router::new()
                .route(&format!("/api/v1/auth/desktop-{name}"), get(begin))
                .route(
                    &format!("/api/v1/automation/{name}-pairing"),
                    axum::routing::post(approve).delete(disconnect),
                )
                .layer(axum::Extension(scope)),
        );
    }
    router
}

async fn begin(
    axum::Extension(scope): axum::Extension<DesktopScope>,
    State(identity): State<Arc<UserIdentity>>,
    query: Result<Query<Challenge>, QueryRejection>,
) -> Result<Response, UserApiError> {
    if matches!(
        scope,
        DesktopScope::Checkout
            | DesktopScope::Review
            | DesktopScope::Sharing
            | DesktopScope::Refund
    ) && identity.config.environment != "dev"
    {
        return Err(AuthError::Forbidden.into());
    }
    let Query(request) = query.map_err(|_| AuthError::Invalid)?;
    if !job_grants::id(&request.grant) || !orange_protocol::valid_digest(&request.verifier) {
        return Err(AuthError::Invalid.into());
    }
    let flow = identity
        .begin_login(Some((&request.grant, &request.verifier, scope)))
        .await?;
    let mut response = Redirect::to(&flow.authorization_url).into_response();
    response.headers_mut().append(
        header::SET_COOKIE,
        set_cookie(USER_FLOW_COOKIE, &flow.browser_secret, 300)?,
    );
    Ok(response)
}

pub(super) fn instructions(id: &str, proof: &str, scope: DesktopScope) -> Response {
    // Plain text avoids embedding executable markup or third-party resources.
    let (title, description) = match scope {
        DesktopScope::Job => (
            "个人作业只读授权",
            "可以读取作业状态与费用。不能下单、读取输入或结果。",
        ),
        DesktopScope::Supply => (
            "个人供给状态只读授权",
            "仅可查看本人设备的连接、接单和任务占用状态，不能更改接单策略。",
        ),
        DesktopScope::Activity => (
            "个人钱包流水只读授权",
            "允许查看本人余额、冻结与释放、消费、供给收益、购买和退款状态。不能发起充值、退款、下单或读取任务内容。",
        ),
        DesktopScope::Refund => (
            "个人测试退款授权",
            "仅允许查看本人桌面测试订单的可退金额、冻结原批次未用测试积分并申请或撤销退款。不能支付、审批退款、改变收款方或发起真实资金操作。",
        ),
        DesktopScope::Checkout => (
            "个人测试充值授权",
            "允许查看本人测试充值方案和桌面订单、创建和核对测试支付会话、取消尚未发起支付的订单。仅供开发环境，不可使用真实卡片，不授权推理下单、退款或提现。",
        ),
        DesktopScope::Media => (
            "个人附件管理授权",
            "允许列出、上传、下载和删除本人通过个人附件入口保存的文件。不能读取其他任务输入或回复，不能发起推理或付款。请核对设备和配对编号。",
        ),
        DesktopScope::TextStream => (
            "个人文本实时预览授权",
            "允许查看本人个人文本任务的状态、费用、临时生成片段和已提交的回复。临时内容可能撤回。不能读取输入、下单、取消任务或控制设备。",
        ),
        DesktopScope::TextCancel => (
            "个人文本任务取消授权",
            "允许查看本人提交的个人文本订单状态和费用，并请求取消。不能新建订单或读取输入、回复。执行中的任务需等待清理确认，已完成的交付仍按原规则结算。",
        ),
        DesktopScope::TextResult => (
            "个人文本结果只读授权",
            "允许查看本人已提交并成功生成的个人文本回复。不能读取输入、浏览全部订单、发起任务或付款。仅在本人设备上确认。",
        ),
        DesktopScope::Sharing => (
            "个人算力共享授权",
            "允许查看本人设备的审核模型、试点费率与共享额度，向指定个人授权、公开挂牌或停止对应共享。每次开放须在桌面核对对象、时段、费率与上限。此权限不能读取问答、支付或执行设备命令。",
        ),
        DesktopScope::Review => (
            "个人交付复核授权",
            "仅查看本人参与的开发试点复核和计量证据。供给方可答复，申请人可同意结案或保留异议。不能读取问答、自动退款、下单或控制设备。",
        ),
        DesktopScope::Order => (
            "个人远程文本下单授权",
            "允许桌面端查看个人预算和可用余额、确认后在沙盒余额内创建首个个人预算、上传文本询价并提交推理订单。确认下单后会冻结个人额度，第三方算力设备将收到文本。请勿上传敏感信息。不能充值或提现。",
        ),
        DesktopScope::Statement => (
            "个人供给账单只读授权",
            "可查看本人收益的可用、预留和待确认余额，以及供给任务的交付、失败和取消记录。不能修改设备或订单，微积分不可提现。",
        ),
        DesktopScope::Settings => (
            "个人供给条件设置",
            "可查看设备状态、设置每周接单时段和最低净价。放宽限制后，设备可能接到新任务。不能启动、取消任务或解除暂停。",
        ),
        DesktopScope::Interrupt => (
            "个人设备立即暂停授权",
            "可以查看本人设备并请求取消所选设备上正在执行的任务，同时暂停接单。未交付的任务可能不产生收益。不能恢复接单。",
        ),
        DesktopScope::Control => (
            "个人供给管理授权",
            "可以查看本人设备状态、暂停接单、排空或恢复供给。恢复后设备可能消耗本机资源。",
        ),
    };
    let mut response=format!("Orange Agent · {title}\n\n配对编号 {id}\n\n请与本机桌面中的编号核对。只在发起登录的设备中输入下方配对码，三分钟内有效。\n\n{proof}\n\n授权最长十分钟。{description}\n如果不是你发起的登录，请关闭此窗口，不要转发配对码。").into_response();
    response.headers_mut().insert(
        "content-security-policy",
        HeaderValue::from_static("default-src 'none'; frame-ancestors 'none'; base-uri 'none'"),
    );
    response
        .headers_mut()
        .insert("x-frame-options", HeaderValue::from_static("DENY"));
    response
}

pub(super) fn application(
    headers: &HeaderMap,
    scope: DesktopScope,
) -> Result<(&str, String), UserApiError> {
    if headers.contains_key(header::COOKIE)
        || headers.contains_key(header::ORIGIN)
        || headers.contains_key("sec-fetch-site")
        || headers.get_all(header::AUTHORIZATION).iter().count() != 1
    {
        return Err(AuthError::Unauthenticated.into());
    }
    let key = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .ok_or(AuthError::Unauthenticated)?;
    let (id, secret) = key
        .strip_prefix(scope.prefix())
        .and_then(|v| v.split_once('.'))
        .ok_or(AuthError::Unauthenticated)?;
    if !job_grants::id(id) || !orange_protocol::valid_digest(secret) {
        return Err(AuthError::Unauthenticated.into());
    }
    Ok((id, hash_secret(key)))
}

async fn approve(
    axum::Extension(scope): axum::Extension<DesktopScope>,
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    body: Result<Json<Approval>, JsonRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    let (id, verifier) = application(&headers, scope)?;
    let Json(approval) = body.map_err(|_| AuthError::Invalid)?;
    if approval.scope != scope.name()
        || approval.proof.len() != 32
        || !approval
            .proof
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
    {
        return Err(AuthError::Invalid.into());
    }
    let mut tx = identity.pool.begin().await?;
    let row = sqlx::query(
        "SELECT p.session_id,p.user_id,p.owner_id,p.expires_unix,
            least(s.idle_expires_at,s.absolute_expires_at) AS until_unix
        FROM personal_job_pairings p
        JOIN user_sessions s ON s.session_id=p.session_id AND s.user_id=p.user_id
        JOIN users u ON u.user_id=p.user_id AND u.personal_owner_id=p.owner_id
        JOIN owners o ON o.owner_id=p.owner_id
        WHERE p.pairing_id=$1::text::uuid AND p.verifier=$2 AND p.proof_hash=$3 AND p.desktop_scope=$4 AND NOT p.accepted
            AND NOT s.revoked AND u.active AND o.state='active'
        FOR UPDATE OF p FOR SHARE OF s,u,o",
    )
    .bind(id)
    .bind(&verifier)
    .bind(hash_secret(&approval.proof))
    .bind(scope.name())
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(AuthError::Unauthenticated)?;
    let now = database_time(&mut tx).await?;
    let deadline: i64 = row.try_get("expires_unix")?;
    let expiry: i64 = row.try_get("until_unix")?;
    if now >= deadline.min(expiry) {
        return Err(AuthError::Unauthenticated.into());
    }
    let session: String = row.try_get("session_id")?;
    let user: String = row.try_get("user_id")?;
    let owner: String = row.try_get("owner_id")?;
    let inserted=sqlx::query("INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
        VALUES ($1::text::uuid,$2,$3,$4,$5,$6,$7,$8) ON CONFLICT DO NOTHING")
        .bind(id).bind(&session).bind(&user).bind(&owner).bind(verifier).bind(now).bind(expiry.min(now+600)).bind(scope.name())
        .execute(&mut *tx).await?;
    if inserted.rows_affected() != 1 {
        return Err(UserApiError(StatusCode::CONFLICT, "JOB_GRANT_CONFLICT"));
    }
    sqlx::query("UPDATE personal_job_pairings SET accepted=true,proof_hash=NULL WHERE pairing_id=$1::text::uuid")
        .bind(id).execute(&mut *tx).await?;
    crate::events::append(&mut tx, &owner, id, "job_grant.registered", scope.name()).await?;
    if database_time(&mut tx).await? >= deadline.min(expiry) {
        return Err(AuthError::Unauthenticated.into());
    }
    tx.commit().await?;
    Ok(Json(
        serde_json::json!({"grant_id":id,"scope":scope.name(),"expires_unix":expiry.min(now+600).to_string()}),
    ))
}

async fn disconnect(
    axum::Extension(scope): axum::Extension<DesktopScope>,
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
) -> Result<StatusCode, UserApiError> {
    let (id, verifier) = application(&headers, scope)?;
    let mut tx = identity.pool.begin().await?;
    // Only the dedicated child login can be ended by a pairing key. Ordinary
    // automation credentials have no matching row and cannot log anyone out.
    let row = sqlx::query(
        "SELECT session_id,owner_id FROM personal_job_pairings
          WHERE pairing_id=$1::text::uuid AND verifier=$2 AND desktop_scope=$3 FOR UPDATE",
    )
    .bind(id)
    .bind(verifier)
    .bind(scope.name())
    .fetch_optional(&mut *tx)
    .await?;
    if let Some(row) = row {
        let session: String = row.try_get("session_id")?;
        let owner: String = row.try_get("owner_id")?;
        let changed = sqlx::query(
            "UPDATE user_sessions SET revoked=true WHERE session_id=$1 AND NOT revoked",
        )
        .bind(&session)
        .execute(&mut *tx)
        .await?;
        if changed.rows_affected() == 1 {
            crate::events::append(&mut tx, &owner, id, "job_grant.withdrawn", scope.name()).await?;
        }
        sqlx::query("DELETE FROM personal_job_pairings WHERE pairing_id=$1::text::uuid")
            .bind(id)
            .execute(&mut *tx)
            .await?;
    }
    tx.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}
