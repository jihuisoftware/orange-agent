//! Stop each original job in its own transaction. The queue signal carries no spending authority.
use super::*;

impl Store {
    pub async fn maintain_budget_closures(&self, limit: u16) -> Result<(u32, u32), StoreError> {
        if !(1..=100).contains(&limit) {
            return Err(StoreError::Invalid);
        }
        let stops: Vec<(String, String, String, String)> = sqlx::query_as(
            "SELECT s.job_id,c.owner_id,c.root_budget_id,c.closure_id
            FROM budget_closure_job_stops s JOIN budget_root_closures c USING(root_budget_id)
            WHERE s.retry_at<=clock_timestamp() ORDER BY s.retry_at,s.job_id LIMIT $1",
        )
        .bind(i64::from(limit))
        .fetch_all(&self.pool)
        .await?;
        let (mut stopped, mut deferred) = (0, 0);
        for (job, owner, root, closure) in stops {
            let outcome=async {
                let mut tx=self.begin().await?;
                // Lock the budget first, in the same order as submission and settlement.
                sqlx::query("SELECT root_budget_id FROM budget_roots WHERE owner_id=$1 AND root_budget_id=$2 FOR UPDATE")
                    .bind(&owner).bind(&root).fetch_one(&mut *tx).await?;
                let original=sqlx::query("DELETE FROM budget_closure_job_stops WHERE job_id=$1 AND root_budget_id=$2")
                    .bind(&job).bind(&root).execute(&mut *tx).await?;
                if original.rows_affected()!=0{
                    stop_bound_job(&mut tx,&owner,&root,&job,"budget.stop-job.v1",&closure).await?;
                    sqlx::query("SELECT finish_budget_root_closure($1)").bind(&root).execute(&mut *tx).await?;
                }
                tx.commit().await?;
                Ok::<bool,StoreError>(original.rows_affected()!=0)
            }.await;
            match outcome {
                Ok(true) => stopped += 1,
                Ok(false) => {}
                Err(_) => {
                    sqlx::query("UPDATE budget_closure_job_stops SET retry_at=clock_timestamp()+interval '5 seconds' WHERE job_id=$1 AND root_budget_id=$2")
                        .bind(&job).bind(&root).execute(&self.pool).await?;
                    deferred += 1;
                }
            }
        }
        Ok((stopped, deferred))
    }
}
