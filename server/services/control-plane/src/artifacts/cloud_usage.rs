//! Attributed attempts of a hosted model Run. Only committed measurements can carry priced units.
use super::*;
use serde_json::{Value, json};

impl ArtifactStore {
    pub(super) async fn cloud_usage(
        &self,
        actor: &ArtifactActor,
        run: &str,
    ) -> Result<Value, ArtifactError> {
        if !valid_id(run) {
            return Err(ArtifactError::Invalid);
        }
        let mut tx = self.inner.pool.begin().await?;
        let owner: String =
            sqlx::query_scalar("SELECT personal_owner_id FROM users WHERE user_id=$1")
                .bind(&actor.user)
                .fetch_one(&mut *tx)
                .await?;
        authority::scope(&mut tx, actor, &owner, false).await?;
        let budget:String=sqlx::query_scalar("SELECT r.root_budget_id FROM cloud_runs r JOIN cloud_model_plans p USING(run_id,owner_id)
            JOIN artifacts src ON src.artifact_id=r.input_artifact_id AND src.version_id=p.input_version_id AND src.owner_id=r.owner_id
            WHERE r.run_id=$1 AND r.owner_id=$2 AND r.user_id=$3 AND src.state='available'
            AND orange_artifact_content_live(src.artifact_id) FOR SHARE OF r,src")
            .bind(run).bind(&owner).bind(&actor.user).fetch_optional(&mut *tx).await?.ok_or(ArtifactError::NotFound)?;
        let rows=sqlx::query("SELECT t.turn_id,t.ordinal,t.invocation_id,p.price_version,j.job_id,j.purpose,q.price_version AS quoted_price,
             e.attempt_id,e.attempt_number,e.state,u.meter_profile_digest,u.input_units,u.output_units,u.output_projection_digest,u.response_digest,
             c.commit_id,s.charge,s.transaction_id
           FROM cloud_model_turns t JOIN cloud_model_plans p USING(run_id,owner_id)
           LEFT JOIN cloud_job_turns jt USING(run_id,turn_id)
           LEFT JOIN jobs j ON j.job_id=jt.job_id AND j.invocation_id=t.invocation_id AND j.root_budget_id=$3 AND j.owner_id=t.owner_id
           LEFT JOIN quotes q ON q.quote_id=j.quote_id AND q.owner_id=j.owner_id
           LEFT JOIN worker_execution_attempts e ON e.job_id=j.job_id
           LEFT JOIN worker_output_uploads w ON w.job_id=j.job_id AND w.attempt_id=e.attempt_id
           LEFT JOIN job_response_commits c ON c.job_id=w.job_id AND c.artifact_id=w.artifact_id AND c.response_digest=w.response_digest
           LEFT JOIN job_usage_facts u ON u.job_id=c.job_id AND u.response_digest=c.response_digest AND u.request_projection_digest=t.projection_digest
           LEFT JOIN job_settlements s ON s.job_id=u.job_id
           WHERE t.run_id=$1 AND t.owner_id=$2 ORDER BY t.ordinal,e.attempt_number LIMIT 65")
            .bind(run).bind(&owner).bind(&budget).fetch_all(&mut *tx).await?;
        if rows.len() > 64 {
            return Err(ArtifactError::Integrity);
        }
        let mut entries = Vec::with_capacity(rows.len());
        for r in rows {
            let turn: String = r.try_get("turn_id")?;
            let invocation: String = r.try_get("invocation_id")?;
            let expected = if r.try_get::<i32, _>("ordinal")? == 1 {
                "primary"
            } else {
                "continuation"
            };
            let price: String = r.try_get("price_version")?;
            if let Some(purpose) = r.try_get::<Option<String>, _>("purpose")?
                && (purpose != expected
                    || r.try_get::<Option<&str>, _>("quoted_price")? != Some(price.as_str()))
            {
                return Err(ArtifactError::Integrity);
            }
            let job: Option<String> = r.try_get("job_id")?;
            let attempt: Option<i16> = r.try_get("attempt_number")?;
            let mut row = json!({"turn_id":turn,"invocation_id":invocation,"purpose":expected,
                "job_id":job,"price_version":price,"attempt":attempt.map(|n|n.to_string()),"attempt_id":r.try_get::<Option<String>,_>("attempt_id")?,
                "state":r.try_get::<Option<String>,_>("state")?,"segment":attempt.map(|_|"0"),"usage":Value::Null,"settlement":Value::Null});
            if let Some(meter) = r.try_get::<Option<String>, _>("meter_profile_digest")? {
                let output: String = r.try_get("output_projection_digest")?;
                let commit: String = r.try_get("commit_id")?;
                let n = attempt.ok_or(ArtifactError::Integrity)?;
                let id = orange_protocol::request_digest(
                    "hosted.model-metered-usage.v1",
                    &(
                        &owner,
                        run,
                        &turn,
                        &invocation,
                        &job,
                        n,
                        0,
                        0,
                        &meter,
                        &commit,
                        &output,
                    ),
                )
                .map_err(|_| ArtifactError::Integrity)?;
                row["usage"] = json!({"fact_id":id,"sequence":"0","aggregation":"final_cumulative","unit":"trusted_text_meter_units",
                    "input_units":r.try_get::<i64,_>("input_units")?.to_string(),"output_units":r.try_get::<i64,_>("output_units")?.to_string(),
                    "meter_profile_sha256":meter,"commit_id":commit});
                if let Some(amount) = r.try_get::<Option<i64>, _>("charge")? {
                    row["settlement"] = json!({"transaction_id":r.try_get::<String,_>("transaction_id")?,"microcredits":amount.to_string()});
                }
            }
            entries.push(row);
        }
        authority::finish(tx, actor).await?;
        Ok(
            json!({"schema_version":1,"root_run":run,"owner_id":owner,"root_budget_id":budget,"entries":entries}),
        )
    }
}
