//! Privileged local Host consent for the tool-free text summary. Nothing here is a model-callable tool.
use crate::{
    Journal, JournalError, calendar, engine::EngineError, skills::SkillPin,
    workspace::WorkspaceGrant,
};
use orange_protocol::{
    Money, request_digest,
    schedule_calendar::CalendarRule,
    schedule_drafts::{ForecastCalendar, ForecastSlots},
    valid_id,
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SummaryConsent {
    pub schedule_id: String,
    pub grant_id: String,
    pub previous_grant_id: Option<String>,
    pub workspace_id: String,
    pub workspace_revision: String,
    pub template: SkillPin,
    #[serde(with = "decimal")]
    pub template_revision: i64,
    pub model_version: String,
    pub rule: CalendarRule,
    pub instruction: String,
    #[serde(default = "default_ttl")]
    pub ttl_days: u8,
    #[serde(default = "default_duration")]
    pub run_minutes: u8,
    pub per_run_limit: Money,
    pub daily_limit: Money,
}
fn default_ttl() -> u8 {
    30
}
fn default_duration() -> u8 {
    10
}
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ConsentReceipt {
    pub schedule_id: String,
    pub grant_id: String,
    #[serde(serialize_with = "decimal::serialize")]
    pub revision: i64,
    pub current: bool,
    pub state: String,
    #[serde(serialize_with = "decimal::serialize")]
    pub authorized_unix: i64,
    #[serde(serialize_with = "decimal::serialize")]
    pub expires_unix: i64,
}
mod decimal {
    use serde::{Deserialize, Deserializer, Serializer, de::Error};
    pub fn serialize<S: Serializer>(value: &i64, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&value.to_string())
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<i64, D::Error> {
        let raw = String::deserialize(d)?;
        raw.parse::<i64>()
            .ok()
            .filter(|n| *n > 0 && n.to_string() == raw)
            .ok_or_else(|| D::Error::custom("positive canonical decimal required"))
    }
}
fn uuid4(id: &str) -> bool {
    uuid::Uuid::parse_str(id).is_ok_and(|v| {
        v.get_version_num() == 4 && v.get_variant() == uuid::Variant::RFC4122 && v.to_string() == id
    })
}
fn hash<T: Serialize>(tag: &str, value: &T) -> Result<String, EngineError> {
    request_digest(tag, value).map_err(|_| EngineError::Invalid)
}
pub(crate) fn preflight(db: &Connection) -> rusqlite::Result<()> {
    let n:u8=db.query_row("SELECT count(*) FROM sqlite_schema WHERE (type='table' AND name IN('local_schedule_consents','local_schedule_heads','local_schedule_inputs','local_schedule_clock'))
        OR (type='view' AND name='local_active_schedule_grants') OR (type='trigger' AND name IN('guard_local_schedule_insert','retain_local_schedule','guard_local_schedule_retirement','local_schedule_head','local_schedule_scrub',
        'guard_local_schedule_input','retain_live_schedule_input','fixed_local_schedule_input','revoke_workspace_schedules','guard_local_schedule_head_change','retain_local_schedule_head','change_skill_schedules','remove_skill_schedules','protect_local_schedule_clock','retain_local_schedule_clock'))",[],|r|r.get(0))?;
    let bad:bool=db.query_row("SELECT (SELECT count(*) FROM local_schedule_clock WHERE singleton=1 AND seen>=0)<>1 OR EXISTS(
        SELECT 1 FROM local_schedule_consents c LEFT JOIN local_schedule_heads h ON h.schedule_id=c.schedule_id AND h.owner=c.owner
          LEFT JOIN local_schedule_inputs i ON i.grant_id=c.grant_id
        WHERE h.grant_id IS NULL OR (c.retired_at IS NULL AND (h.grant_id<>c.grant_id OR i.instruction IS NULL))
          OR (c.retired_at IS NOT NULL AND i.grant_id IS NOT NULL)
          OR (c.revision=1 AND c.prior_id IS NOT NULL) OR (c.revision>1 AND NOT EXISTS(SELECT 1 FROM local_schedule_consents p
            WHERE p.grant_id=c.prior_id AND p.owner=c.owner AND p.schedule_id=c.schedule_id AND p.revision=c.revision-1))
        UNION ALL SELECT 1 FROM local_schedule_heads h WHERE NOT EXISTS(SELECT 1 FROM local_schedule_consents c WHERE c.grant_id=h.grant_id AND c.owner=h.owner
          AND c.schedule_id=h.schedule_id AND c.revision=(SELECT max(revision) FROM local_schedule_consents s WHERE s.schedule_id=h.schedule_id AND s.owner=h.owner)))",[],|r|r.get(0))?;
    if n != 20 || bad {
        return Err(rusqlite::Error::InvalidQuery);
    }
    let mut q=db.prepare("SELECT i.instruction,c.input_digest FROM local_schedule_inputs i JOIN local_schedule_consents c USING(grant_id)")?;
    let mut rows = q.query([])?;
    while let Some(row) = rows.next()? {
        let input: String = row.get(0)?;
        let saved: String = row.get(1)?;
        if request_digest("local.schedule.input.v1", &input)
            .ok()
            .as_deref()
            != Some(saved.as_str())
        {
            return Err(rusqlite::Error::InvalidQuery);
        }
    }
    Ok(())
}
fn observe(tx: &Connection) -> Result<i64, EngineError> {
    tx.execute(
        "UPDATE local_schedule_clock SET seen=unixepoch() WHERE singleton=1 AND seen<unixepoch()",
        [],
    )?;
    let now = tx.query_row(
        "SELECT seen FROM local_schedule_clock WHERE singleton=1",
        [],
        |r| r.get(0),
    )?;
    tx.execute("UPDATE local_schedule_consents SET retired_at=?1,reason='expired' WHERE retired_at IS NULL AND expires_at<=?1",[now])?;
    Ok(now)
}
fn receipt(
    db: &Connection,
    owner: &str,
    id: &str,
    grant: &str,
) -> Result<ConsentReceipt, EngineError> {
    db.query_row("SELECT c.revision,c.created_at,c.expires_at,c.reason,h.grant_id=c.grant_id FROM local_schedule_consents c
        JOIN local_schedule_heads h ON h.schedule_id=c.schedule_id AND h.owner=c.owner WHERE c.owner=? AND c.schedule_id=? AND c.grant_id=?",params![owner,id,grant],|r|
        Ok(ConsentReceipt{schedule_id:id.to_owned(),grant_id:grant.to_owned(),revision:r.get(0)?,authorized_unix:r.get(1)?,expires_unix:r.get(2)?,
            state:r.get::<_,Option<String>>(3)?.unwrap_or_else(||"granted".into()),current:r.get(4)?})).optional()?.ok_or(EngineError::Forbidden)
}

impl Journal {
    // Commit expiry before processing the request. A rejected request and a clock rollback cannot revive deleted input.
    fn observe_schedule_time(&mut self) -> Result<i64, EngineError> {
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let now = observe(&tx)?;
        tx.commit()?;
        Ok(now)
    }
    pub fn grant_summary_schedule(
        &mut self,
        owner: &str,
        req: &SummaryConsent,
        access: &WorkspaceGrant,
        connected_model: &str,
    ) -> Result<ConsentReceipt, EngineError> {
        if !uuid4(&req.grant_id)
            || !uuid4(&req.schedule_id)
            || req
                .previous_grant_id
                .as_deref()
                .is_some_and(|s| !uuid4(s) || s == req.grant_id)
            || !valid_id(owner)
            || !valid_id(&req.workspace_id)
            || !valid_id(&req.model_version)
            || req.instruction.len() > 65536
            || req.instruction.trim().is_empty()
            || !(1..=90).contains(&req.ttl_days)
            || !(1..=60).contains(&req.run_minutes)
            || req.per_run_limit.0.units() != 0
            || req.daily_limit.0.units() != 0
        {
            return Err(EngineError::Invalid);
        }
        if access.is_revoked() || access.owner() != owner || connected_model != req.model_version {
            return Err(EngineError::Forbidden);
        }
        calendar::validate_rule(&req.rule).map_err(|_| EngineError::Invalid)?;
        let (template, activation) = self.resolve_skill(owner, &req.template)?;
        if template.id != "orange.text-summary"
            || !template.tools.is_empty()
            || activation != req.template_revision
        {
            return Err(EngineError::Forbidden);
        }
        let workspace = self
            .workspace(owner, &req.workspace_id)
            .map_err(|_| EngineError::Forbidden)?;
        if !workspace.active
            || workspace.version != req.workspace_revision
            || workspace.resource_identity != access.resource_identity()
            || workspace.environment != access.environment()
            || workspace.policy != access.policy()
        {
            return Err(EngineError::Forbidden);
        }
        let digest = hash("local.schedule.consent.v1", &(owner, req))?;
        let input_hash = hash("local.schedule.input.v1", &req.instruction)?;
        let now = self.observe_schedule_time()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let prior: Option<String> = tx
            .query_row(
                "SELECT request_digest FROM local_schedule_consents WHERE grant_id=?",
                [&req.grant_id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(stored) = prior {
            if stored != digest {
                return Err(JournalError::Conflict.into());
            }
        } else {
            let head:Option<(String,i64)>=tx.query_row("SELECT h.grant_id,c.revision FROM local_schedule_heads h JOIN local_schedule_consents c USING(grant_id) WHERE h.owner=? AND h.schedule_id=?",
                params![owner,req.schedule_id],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
            if head.as_ref().map(|v| v.0.as_str()) != req.previous_grant_id.as_deref() {
                return Err(JournalError::Conflict.into());
            }
            let occupied:i64=tx.query_row(
                "SELECT count(*) FROM local_active_schedule_grants WHERE owner=? AND schedule_id<>? AND expires_at>?",
                params![owner,req.schedule_id,now],|r|r.get(0))?;
            if occupied >= 20 {
                return Err(EngineError::ScheduleCapacity);
            }
            let revision =
                head.map_or(Ok(1), |v| v.1.checked_add(1).ok_or(EngineError::Invalid))?;
            let expires = now
                .checked_add(i64::from(req.ttl_days) * 86400)
                .ok_or(EngineError::Invalid)?;
            let rule = serde_json::to_string(&req.rule).map_err(|_| EngineError::Invalid)?;
            tx.execute("INSERT INTO local_schedule_consents(grant_id,schedule_id,owner,revision,prior_id,workspace_id,workspace_version,resource,environment,policy,
                model_version,skill_digest,skill_revision,rule,run_minutes,request_digest,input_digest,created_at,expires_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",params![req.grant_id,req.schedule_id,owner,revision,req.previous_grant_id,req.workspace_id,
                    req.workspace_revision,workspace.resource_identity,workspace.environment,workspace.policy,req.model_version,req.template.digest,activation,
                    rule,req.run_minutes,digest,input_hash,now,expires])?;
            tx.execute(
                "INSERT INTO local_schedule_inputs(grant_id,instruction) VALUES(?,?)",
                params![req.grant_id, req.instruction],
            )?;
        }
        let result = receipt(&tx, owner, &req.schedule_id, &req.grant_id)?;
        tx.commit()?;
        Ok(result)
    }

    pub fn schedule_consent(
        &mut self,
        owner: &str,
        schedule: &str,
        grant: &str,
    ) -> Result<ConsentReceipt, EngineError> {
        self.observe_schedule_time()?;
        let tx = self.connection.unchecked_transaction()?;
        let result = receipt(&tx, owner, schedule, grant)?;
        tx.commit()?;
        Ok(result)
    }

    pub fn withdraw_schedule_consent(
        &mut self,
        owner: &str,
        schedule: &str,
        grant: &str,
    ) -> Result<ConsentReceipt, EngineError> {
        let now = self.observe_schedule_time()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let prior = receipt(&tx, owner, schedule, grant)?;
        if prior.state == "granted" {
            tx.execute("UPDATE local_schedule_consents SET retired_at=?,reason='owner_withdrawn' WHERE grant_id=? AND owner=? AND schedule_id=? AND retired_at IS NULL",
                params![now,grant,owner,schedule])?;
        }
        let result = receipt(&tx, owner, schedule, grant)?;
        tx.commit()?;
        Ok(result)
    }
    /// Only eligible trigger times are returned. No Run, dispatch or wallet side effect is created.
    pub fn consent_forecast(
        &mut self,
        owner: &str,
        schedule: &str,
        grant: &str,
        access: &WorkspaceGrant,
        model: &str,
        limit: u8,
    ) -> Result<ForecastSlots, EngineError> {
        let now = self.observe_schedule_time()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let r = receipt(&tx, owner, schedule, grant)?;
        if !r.current || r.state != "granted" || access.is_revoked() || access.owner() != owner {
            return Err(EngineError::Forbidden);
        }
        let binding:Option<(String,String,String)>=tx.query_row(
            "SELECT c.rule,i.instruction,c.input_digest FROM local_schedule_consents c JOIN local_schedule_inputs i USING(grant_id)
             JOIN local_workspaces w ON w.workspace_id=c.workspace_id
             JOIN available_skill_versions s ON s.owner=c.owner AND s.package_id='orange.text-summary' AND s.digest=c.skill_digest AND s.revision=c.skill_revision AND s.enabled
             WHERE c.grant_id=? AND c.workspace_version=w.version AND w.owner=c.owner AND w.active=1 AND w.resource_identity=? AND c.environment=? AND c.policy=? AND c.model_version=?",
            params![grant,access.resource_identity(),access.environment(),access.policy(),model],|row|Ok((row.get(0)?,row.get(1)?,row.get(2)?))
        ).optional()?;
        let (raw, input, saved) = binding.ok_or(EngineError::Forbidden)?;
        if hash("local.schedule.input.v1", &input)? != saved {
            return Err(EngineError::RecoveryRequired);
        }
        let rule = serde_json::from_str(&raw).map_err(|_| EngineError::Invalid)?;
        let instant = jiff::Timestamp::from_second(now).map_err(|_| EngineError::Invalid)?;
        let mut result = calendar::forecast(ForecastCalendar {
            owner_id: owner.into(),
            schedule_id: schedule.into(),
            rule,
            as_of_utc: instant.to_string(),
            limit,
        })
        .map_err(|_| EngineError::Invalid)?;
        let expiry = jiff::Timestamp::from_second(r.expires_unix)
            .map_err(|_| EngineError::Invalid)?
            .to_string();
        result
            .upcoming
            .retain(|slot| slot.slot.scheduled_utc < expiry);
        tx.commit()?;
        Ok(result)
    }
}

mod inventory;
pub use inventory::LocalScheduleSummary;
pub(crate) use inventory::inventory;
mod dispatch;
pub use dispatch::{ActivatedRun, ActivationReceipt, OccurrenceReceipt, ScheduleTick};
pub(crate) use dispatch::{ScheduleAdmission, dispatch_preflight, latest};
#[cfg(test)]
mod tests;
