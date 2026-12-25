//! Personal budget creation/reads stay in the original user-session transaction.
use super::*;
use crate::auth::users::UserSessionGuard;
use orange_protocol::account::{PersonalBudgetList, WalletView};
impl Store {
    pub(crate) async fn personal_wallet(
        guard: &mut UserSessionGuard,
    ) -> Result<WalletView, StoreError> {
        let user = guard.view().user_id.clone();
        let owner = guard.view().personal_owner_id.clone();
        Self::wallet_for_owner(guard.transaction(), &user, &owner).await
    }
    pub(crate) async fn wallet_for_owner(
        tx: &mut Transaction<'_, Postgres>,
        user: &str,
        owner: &str,
    ) -> Result<WalletView, StoreError> {
        let row = sqlx::query("SELECT gift,earned,purchased,reserved_gift,reserved_earned,reserved_purchased,pending_earned FROM wallets WHERE owner_id=$1")
            .bind(owner)
            .fetch_one(&mut **tx)
            .await?;
        Ok(WalletView {
            user_id: user.to_owned(),
            owner_id: owner.to_owned(),
            gift: Money(credits(row.try_get("gift")?)?),
            earned: Money(credits(row.try_get("earned")?)?),
            purchased: Money(credits(row.try_get("purchased")?)?),
            reserved_gift: Money(credits(row.try_get("reserved_gift")?)?),
            reserved_earned: Money(credits(row.try_get("reserved_earned")?)?),
            reserved_purchased: Money(credits(row.try_get("reserved_purchased")?)?),
            pending_earned: Money(credits(row.try_get("pending_earned")?)?),
        })
    }
    pub(crate) async fn personal_budget(
        guard: &mut UserSessionGuard,
        root: &str,
    ) -> Result<BudgetView, StoreError> {
        if !valid_id(root) {
            return Err(StoreError::Invalid);
        }
        let owner = guard.view().personal_owner_id.clone();
        let row = sqlx::query("SELECT * FROM budget_roots WHERE owner_id=$1 AND root_budget_id=$2")
            .bind(&owner)
            .bind(root)
            .fetch_optional(&mut **guard.transaction())
            .await?
            .ok_or(StoreError::NotFound)?;
        budget_view(&row)
    }
    pub(crate) async fn personal_budgets(
        guard: &mut UserSessionGuard,
        after: &str,
        limit: u16,
    ) -> Result<PersonalBudgetList, StoreError> {
        let user = guard.view().user_id.clone();
        let owner = guard.view().personal_owner_id.clone();
        Self::budgets_for_owner(guard.transaction(), &user, &owner, after, limit).await
    }
    pub(crate) async fn budgets_for_owner(
        tx: &mut Transaction<'_, Postgres>,
        user: &str,
        owner: &str,
        after: &str,
        limit: u16,
    ) -> Result<PersonalBudgetList, StoreError> {
        if (!after.is_empty() && !valid_id(after)) || !(1..=100).contains(&limit) {
            return Err(StoreError::Invalid);
        }
        let rows=sqlx::query("SELECT root_budget_id,scope_id,limit_amount,spent,reserved,state FROM budget_roots WHERE owner_id=$1 AND root_budget_id>$2 ORDER BY root_budget_id LIMIT $3").bind(owner).bind(after).bind(i64::from(limit)+1).fetch_all(&mut **tx).await?;
        let more = rows.len() > usize::from(limit);
        let mut data = Vec::new();
        for row in rows.iter().take(usize::from(limit)) {
            data.push(budget_view(row)?);
        }
        let next_cursor = if more {
            data.last().map(|r| r.root_budget_id.clone())
        } else {
            None
        };
        Ok(PersonalBudgetList {
            user_id: user.to_owned(),
            owner_id: owner.to_owned(),
            data,
            next_cursor,
        })
    }
    pub(crate) async fn create_personal_budget(
        guard: &mut UserSessionGuard,
        key: &str,
        request: &CreateBudget,
    ) -> Result<BudgetView, StoreError> {
        if !valid_id(key) || !valid_id(&request.scope_id) {
            return Err(StoreError::Invalid);
        }
        let owner = guard.view().personal_owner_id.clone();
        Self::insert_personal_budget(guard.transaction(), &owner, key, request, false).await
    }

    /// The order grant can only initialize a funded personal account.
    /// It cannot add a second budget or reopen one the owner closed.
    pub(crate) async fn first_order_budget(
        tx: &mut Transaction<'_, Postgres>,
        owner: &str,
        limit: Money,
    ) -> Result<BudgetView, StoreError> {
        if limit.0.units() <= 0 {
            return Err(StoreError::Invalid);
        }
        let request = CreateBudget {
            scope_id: "personal".into(),
            limit,
        };
        Self::insert_personal_budget(tx, owner, "first-personal-budget", &request, true).await
    }

    async fn insert_personal_budget(
        tx: &mut Transaction<'_, Postgres>,
        owner: &str,
        key: &str,
        request: &CreateBudget,
        first: bool,
    ) -> Result<BudgetView, StoreError> {
        let operation = if first {
            "desktop_first_budget.v1"
        } else {
            "user_create_budget.v1"
        };
        let digest = request_digest("user.create_personal_budget.v1", request)
            .map_err(|_| StoreError::Invalid)?;
        sqlx::query("SET LOCAL lock_timeout='3s'")
            .execute(&mut **tx)
            .await?;
        // Serialize same-owner creation without upgrading the auth guard's owner
        // SHARE lock (two concurrent sessions must not deadlock during an upgrade).
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))")
            .bind(format!("orange.personal_budget:{owner}"))
            .execute(&mut **tx)
            .await?;
        if let Some(root) = prior(tx, owner, operation, key, &digest).await? {
            let row =
                sqlx::query("SELECT * FROM budget_roots WHERE owner_id=$1 AND root_budget_id=$2")
                    .bind(owner)
                    .bind(&root)
                    .fetch_one(&mut **tx)
                    .await?;
            return budget_view(&row);
        }
        if first {
            let exists: bool =
                sqlx::query_scalar("SELECT EXISTS(SELECT FROM budget_roots WHERE owner_id=$1)")
                    .bind(owner)
                    .fetch_one(&mut **tx)
                    .await?;
            if exists {
                return Err(StoreError::Budget);
            }
            let funded:bool=sqlx::query_scalar("SELECT EXISTS(SELECT FROM wallets w CROSS JOIN personal_trial t
                WHERE w.owner_id=$1 AND NOT t.paused AND t.ends_at>clock_timestamp() AND t.sandbox_funds
                  AND w.purchased::numeric + w.earned +
                      CASE WHEN EXISTS(SELECT FROM personal_usd_sandbox) THEN w.gift ELSE 0 END
                      >= $2::bigint FOR SHARE OF w,t)")
                .bind(owner).bind(request.limit.0.units()).fetch_one(&mut **tx).await?;
            if !funded {
                return Err(StoreError::Balance);
            }
        }
        let root = Uuid::new_v4().to_string();
        let row=sqlx::query("INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES($1,$2,$3,$4) RETURNING *").bind(&root).bind(owner).bind(&request.scope_id).bind(request.limit.0.units()).fetch_one(&mut **tx).await?;
        record_key(tx, owner, operation, key, &digest, &root).await?;
        emit(tx, owner, &root, "budget.created", &digest).await?;
        budget_view(&row)
    }
}

impl Store {
    pub(crate) async fn provider_income(
        guard: &mut UserSessionGuard,
        after: Option<&str>,
        limit: u16,
    ) -> Result<orange_protocol::account::ProviderIncomeList, StoreError> {
        let user = guard.view().user_id.clone();
        let owner = guard.view().personal_owner_id.clone();
        Self::provider_income_for_owner(guard.transaction(), &user, &owner, after, limit).await
    }

    pub(crate) async fn provider_income_for_owner(
        tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
        user: &str,
        owner: &str,
        after: Option<&str>,
        limit: u16,
    ) -> Result<orange_protocol::account::ProviderIncomeList, StoreError> {
        use orange_protocol::account::{ProviderIncome, ProviderIncomeList, ProviderIncomeState};
        if !(1..=100).contains(&limit) || after.is_some_and(|id| !valid_id(id)) {
            return Err(StoreError::Invalid);
        }
        if let Some(cursor) = after {
            let owned:bool=sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM provider_earning_origins WHERE job_id=$1 AND provider_owner=$2)")
                .bind(cursor).bind(owner).fetch_one(&mut **tx).await?;
            if !owned {
                return Err(StoreError::Invalid);
            }
        }
        let rows=sqlx::query("SELECT e.job_id,e.units,floor(extract(epoch FROM e.eligible_at))::bigint AS due,
            r.job_id IS NOT NULL AS released,e.eligible_at<=provider_credit_now() AS matured FROM provider_earning_origins e
            LEFT JOIN provider_earning_releases r USING(job_id) WHERE e.provider_owner=$1 AND ($2::text IS NULL OR
              (e.settled_at,e.job_id)<(SELECT c.settled_at,c.job_id FROM provider_earning_origins c WHERE c.provider_owner=$1 AND c.job_id=$2))
            ORDER BY e.settled_at DESC,e.job_id DESC LIMIT $3").bind(owner).bind(after).bind(i64::from(limit)+1).fetch_all(&mut **tx).await?;
        let mut data = Vec::new();
        for row in rows.iter().take(usize::from(limit)) {
            data.push(ProviderIncome {
                job_id: row.try_get("job_id")?,
                units: Money(credits(row.try_get("units")?)?),
                eligible_unix: row.try_get::<i64, _>("due")?.to_string(),
                state: if row.try_get("released")? {
                    ProviderIncomeState::Available
                } else if row.try_get("matured")? {
                    ProviderIncomeState::Review
                } else {
                    ProviderIncomeState::Pending
                },
            });
        }
        let next_cursor = if rows.len() > usize::from(limit) {
            data.last().map(|r| r.job_id.clone())
        } else {
            None
        };
        Ok(ProviderIncomeList {
            user_id: user.into(),
            owner_id: owner.into(),
            data,
            next_cursor,
        })
    }
}
