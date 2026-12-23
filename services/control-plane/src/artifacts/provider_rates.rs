use super::*;
use orange_protocol::provider_rates::SetMinimumNetRates;
use orange_protocol::team::TeamRole;
use serde_json::{Value, json};
use sqlx::postgres::PgRow;

async fn access(
    tx: &mut Tx<'_>,
    actor: &ArtifactActor,
    owner: &str,
    kind: &str,
    write: bool,
) -> Result<(), ArtifactError> {
    if !matches!(kind, "text" | "transcription") {
        return Err(ArtifactError::Invalid);
    }
    let role = authority::scope(tx, actor, owner, write).await?;
    if !matches!(role, None | Some(TeamRole::Owner | TeamRole::Admin)) {
        return Err(ArtifactError::Forbidden);
    }
    Ok(())
}
fn checked_revision(s: &str) -> Result<i64, ArtifactError> {
    let n: i64 = s.parse().map_err(|_| ArtifactError::Invalid)?;
    if n < 0 || n.to_string() != s {
        return Err(ArtifactError::Invalid);
    }
    Ok(n)
}
fn view(row: &PgRow, revision: i64, first: i64, output: i64) -> Result<Value, ArtifactError> {
    let gross_first: i64 = row.try_get("first_rate")?;
    let gross_output: i64 = row.try_get("output_rate")?;
    let fee: i32 = row.try_get("fee_bps")?;
    let kind: &str = row.try_get("modality")?;
    let meets = |rate: i64, floor: i64| {
        i128::from(rate) * i128::from(10_000 - fee) >= i128::from(floor) * 10_000
    };
    let terms = |a: i64, b: i64| {
        if kind == "text" {
            json!({"modality":kind,"input_per_1000":a.to_string(),"output_per_1000":b.to_string()})
        } else {
            json!({"modality":kind,"per_minute":a.to_string()})
        }
    };
    Ok(
        json!({"owner_id":row.try_get::<String,_>("owner_id")?,"node_id":row.try_get::<String,_>("node_id")?,
        "model_version":row.try_get::<String,_>("model_version_id")?,"execution_profile_id":row.try_get::<String,_>("execution_profile_id")?,
        "price_version":row.try_get::<String,_>("price_version")?,"revision":revision.to_string(),"fee_bps":fee,
        "gross":terms(gross_first,gross_output),"minimum":terms(first,output),"price_enabled":row.try_get::<bool,_>("enabled")?,
        "meets_minimum":meets(gross_first,first)&&meets(gross_output,output)}),
    )
}
macro_rules! offers { ($tail:literal)=>{concat!("SELECT o.*,coalesce(r.revision,0) AS rev,coalesce(r.minimum_first,0) AS first,coalesce(r.minimum_output,0) AS output
  FROM provider_owned_offers o LEFT JOIN LATERAL (SELECT revision,minimum_first,minimum_output FROM provider_rate_revisions
    WHERE node_id=o.node_id AND execution_profile_id=o.execution_profile_id AND modality=o.modality AND owner_id=o.owner_id ORDER BY revision DESC LIMIT 1) r ON true
  WHERE o.owner_id=$1 AND o.modality=$2 ",$tail)};}
impl ArtifactStore {
    pub(super) async fn provider_offers(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        kind: &str,
        after: Option<String>,
        limit: u16,
    ) -> Result<Value, ArtifactError> {
        if !(1..=64).contains(&limit) || after.as_ref().is_some_and(|v| !valid_id(v)) {
            return Err(ArtifactError::Invalid);
        }
        let mut tx = self.inner.pool.begin().await?;
        access(&mut tx, actor, owner, kind, false).await?;
        let sql = offers!(
            " AND ($3::text IS NULL OR (o.price_version COLLATE \"C\")>$3) ORDER BY o.price_version COLLATE \"C\" LIMIT $4"
        );
        let rows = sqlx::query(sql)
            .bind(owner)
            .bind(kind)
            .bind(after)
            .bind(i64::from(limit) + 1)
            .fetch_all(&mut *tx)
            .await?;
        let more = rows.len() > usize::from(limit);
        let items: Vec<Value> = rows
            .iter()
            .take(usize::from(limit))
            .map(|r| {
                view(
                    r,
                    r.try_get("rev")?,
                    r.try_get("first")?,
                    r.try_get("output")?,
                )
            })
            .collect::<Result<_, _>>()?;
        let next = if more {
            items.last().map(|v| v["price_version"].clone())
        } else {
            None
        };
        authority::finish(tx, actor).await?;
        Ok(json!({"owner_id":owner,"items":items,"next_cursor":next}))
    }
    pub(super) async fn set_provider_floor(
        &self,
        actor: &ArtifactActor,
        owner: &str,
        kind: &str,
        price: &str,
        key: &str,
        change: SetMinimumNetRates,
    ) -> Result<Value, ArtifactError> {
        let expected = checked_revision(&change.expected_revision)?;
        let (mode, first, output) = change.minimum.parts();
        if mode != kind || !valid_id(price) || !valid_id(key) {
            return Err(ArtifactError::Invalid);
        }
        let dg = request_digest(
            "provider.minimum-net-rates.v1",
            &(owner, &actor.user, kind, price, &change),
        )
        .map_err(|_| ArtifactError::Invalid)?;
        let mut tx = self.inner.pool.begin().await?;
        access(&mut tx, actor, owner, kind, true).await?;
        let intent_lock = request_digest(
            "provider.minimum-rate-owner-intent.v1",
            &(owner, &actor.user, key),
        )
        .map_err(|_| ArtifactError::Invalid)?;
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,105))")
            .bind(intent_lock)
            .execute(&mut *tx)
            .await?;
        let node:String=sqlx::query_scalar("SELECT node_id FROM provider_owned_offers WHERE owner_id=$1 AND modality=$2 AND price_version=$3")
            .bind(owner).bind(kind).bind(price).fetch_optional(&mut *tx).await?.ok_or(ArtifactError::NotFound)?;
        sqlx::query("SELECT generation FROM provider_rate_locks WHERE node_id=$1 FOR UPDATE")
            .bind(&node)
            .fetch_one(&mut *tx)
            .await?;
        let sql = offers!(" AND o.price_version=$3 AND o.node_id=$4");
        let row = sqlx::query(sql)
            .bind(owner)
            .bind(kind)
            .bind(price)
            .bind(node.as_str())
            .fetch_optional(&mut *tx)
            .await?
            .ok_or(ArtifactError::NotFound)?;
        let prior:Option<(String,i64)>=sqlx::query_as("SELECT request_digest,revision FROM provider_rate_revisions WHERE owner_id=$1 AND actor_id=$2 AND request_key=$3")
            .bind(owner).bind(&actor.user).bind(key).fetch_optional(&mut *tx).await?;
        let revision = if let Some((old, rev)) = prior {
            if old != dg {
                return Err(ArtifactError::Conflict);
            }
            rev
        } else {
            if expected != row.try_get::<i64, _>("rev")? {
                return Err(ArtifactError::Conflict);
            }
            let next = expected.checked_add(1).ok_or(ArtifactError::Conflict)?;
            sqlx::query("INSERT INTO provider_rate_revisions(node_id,execution_profile_id,modality,revision,owner_id,actor_id,request_key,request_digest,minimum_first,minimum_output)
              VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)").bind(&node).bind(row.try_get::<&str,_>("execution_profile_id")?)
              .bind(kind).bind(next).bind(owner).bind(&actor.user).bind(key).bind(&dg).bind(first).bind(output).execute(&mut *tx).await?;
            next
        };
        let receipt = view(&row, revision, first, output)?;
        authority::finish(tx, actor).await?;
        Ok(receipt)
    }
}
