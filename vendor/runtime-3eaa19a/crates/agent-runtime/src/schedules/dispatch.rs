use super::*;
use crate::engine::{ModelGateway, RunConfig, RunView};
use orange_protocol::{
    local_model::LocalModelIdentity,
    schedule_calendar::{PreviewCalendar, PreviewEffect},
};
use tokio::sync::watch;

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct ActivationReceipt {
    pub schedule_id: String,
    pub grant_id: String,
    pub activation_id: String,
    pub model_connection_id: String,
    pub activated_unix: String,
}
#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct OccurrenceReceipt {
    pub occurrence_id: String,
    pub scheduled_utc: String,
    pub run_id: Option<String>,
    pub skip_reason: Option<String>,
}
#[derive(Debug, Serialize)]
pub struct ScheduleTick {
    pub occurrence: Option<OccurrenceReceipt>,
    pub runnable_run_id: Option<String>,
    pub reconciliation_required: bool,
}
/// A non-secret address. The current local consent, workspace, template and model are checked independently.
pub struct ActivatedRun<'a> {
    pub activation_id: &'a str,
    pub run_id: &'a str,
}
pub(crate) struct ScheduleAdmission {
    pub(crate) activation_id: String,
    pub(crate) occurrence_id: String,
    owner: String,
    schedule: String,
    utc: String,
    instant: i64,
    claimed: i64,
}
impl ScheduleAdmission {
    fn record(
        &self,
        tx: &Connection,
        run: Option<&str>,
        skip: Option<&str>,
    ) -> Result<OccurrenceReceipt, EngineError> {
        tx.execute("INSERT INTO local_schedule_occurrences(occurrence_id,activation_id,owner,schedule_id,scheduled_utc,scheduled_unix,claimed_at,run_id,skip_reason)
             VALUES(?,?,?,?,?,?,?,?,?)",params![self.occurrence_id,self.activation_id,self.owner,self.schedule,self.utc,self.instant,self.claimed,run,skip])?;
        Ok(OccurrenceReceipt {
            occurrence_id: self.occurrence_id.clone(),
            scheduled_utc: self.utc.clone(),
            run_id: run.map(str::to_owned),
            skip_reason: skip.map(str::to_owned),
        })
    }
    pub(crate) fn link(&self, tx: &Connection, config: &RunConfig) -> Result<(), EngineError> {
        if config.owner != self.owner || config.run_id != format!("auto-{}", self.occurrence_id) {
            return Err(EngineError::Forbidden);
        }
        self.record(tx, Some(&config.run_id), None)?;
        tx.execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'run.schedule_linked')",
            [&config.run_id],
        )?;
        Ok(())
    }
}
pub(crate) fn dispatch_preflight(db: &Connection) -> rusqlite::Result<()> {
    let n:u8=db.query_row("SELECT count(*) FROM sqlite_schema WHERE (type='table' AND name IN('local_schedule_activations','local_schedule_occurrences'))
       OR (type='index' AND name IN('local_schedule_occurrence_owner','local_schedule_linked_events')) OR (type='view' AND name IN('local_schedule_in_flight','local_schedule_manual_priority'))
       OR (type='trigger' AND name IN('guard_local_schedule_activation','keep_local_schedule_activation','advance_local_schedule_watermark',
            'validate_local_occurrence','store_local_occurrence_watermark','immutable_local_occurrence','retain_local_occurrence','fence_retired_schedule_runs'))",[],|r|r.get(0))?;
    let broken:bool=db.query_row("SELECT EXISTS(
        SELECT 1 FROM local_schedule_activations a LEFT JOIN local_schedule_consents c USING(grant_id)
        WHERE c.grant_id IS NULL OR a.activated_at<c.created_at OR a.activated_at>=c.expires_at
        OR a.watermark<>coalesce((SELECT max(o.scheduled_unix) FROM local_schedule_occurrences o WHERE o.activation_id=a.activation_id),a.activated_at)
        UNION ALL SELECT 1 FROM local_schedule_occurrences o LEFT JOIN local_schedule_activations a USING(activation_id)
        LEFT JOIN local_schedule_consents c ON c.grant_id=a.grant_id WHERE c.owner IS NULL OR c.owner<>o.owner OR c.schedule_id<>o.schedule_id
        OR (o.run_id IS NOT NULL AND (o.run_id<>('auto-'||o.occurrence_id) OR NOT EXISTS(SELECT 1 FROM runs WHERE run_id=o.run_id AND owner=o.owner)
             OR NOT EXISTS(SELECT 1 FROM events WHERE run_id=o.run_id AND kind='run.schedule_linked')))
        UNION ALL SELECT 1 FROM events e WHERE e.kind='run.schedule_linked' AND NOT EXISTS(SELECT 1 FROM local_schedule_occurrences o WHERE o.run_id=e.run_id)
        UNION ALL SELECT 1 FROM events WHERE kind='run.schedule_linked' GROUP BY run_id HAVING count(*)<>1
        UNION ALL SELECT 1 FROM local_schedule_in_flight GROUP BY owner HAVING count(*)>1)",[],|r|r.get(0))?;
    if n != 14 || broken {
        return Err(rusqlite::Error::InvalidQuery);
    }
    let mut statement=db.prepare("SELECT owner,schedule_id,scheduled_utc,scheduled_unix,occurrence_id FROM local_schedule_occurrences")?;
    let mut rows = statement.query([])?;
    while let Some(row) = rows.next()? {
        let owner: String = row.get(0)?;
        let schedule: String = row.get(1)?;
        let utc: String = row.get(2)?;
        let seconds: i64 = row.get(3)?;
        let id: String = row.get(4)?;
        if jiff::Timestamp::from_second(seconds)
            .ok()
            .map(|t| t.to_string())
            .as_deref()
            != Some(utc.as_str())
            || calendar::occurrence_id(&owner, &schedule, &utc)
                .ok()
                .as_deref()
                != Some(id.as_str())
        {
            return Err(rusqlite::Error::InvalidQuery);
        }
    }
    Ok(())
}

struct Binding {
    rule: CalendarRule,
    input: String,
    model: String,
    pin: SkillPin,
    skill_revision: i64,
    expires: i64,
    minutes: i64,
}
fn binding(
    db: &Connection,
    owner: &str,
    schedule: &str,
    grant: &str,
    access: &WorkspaceGrant,
    model: &LocalModelIdentity,
    now: i64,
) -> Result<Binding, EngineError> {
    if access.owner() != owner || access.is_revoked() {
        return Err(EngineError::Forbidden);
    }
    let model_key = model.connection_id().map_err(|_| EngineError::Invalid)?;
    let row=db.query_row("SELECT c.rule,i.instruction,c.input_digest,c.model_version,s.version,s.digest,s.revision,c.expires_at,c.run_minutes
       FROM local_active_schedule_grants h JOIN local_schedule_consents c USING(grant_id) JOIN local_schedule_inputs i USING(grant_id)
       JOIN available_skill_versions s ON s.owner=c.owner AND s.package_id='orange.text-summary' AND s.digest=c.skill_digest AND s.revision=c.skill_revision AND s.enabled
       WHERE h.owner=? AND h.schedule_id=? AND h.grant_id=? AND c.expires_at>? AND c.resource=? AND c.environment=? AND c.policy=? AND c.model_version IN(?,?)",
        params![owner,schedule,grant,now,access.resource_identity(),access.environment(),access.policy(),model.alias,model_key],|r|
        Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get(3)?,r.get(4)?,r.get(5)?,r.get(6)?,r.get(7)?,r.get(8)?))).optional()?.ok_or(EngineError::Forbidden)?;
    let (rule, input, saved, model, version, digest, skill_revision, expires, minutes) = row;
    if hash("local.schedule.input.v1", &input)? != saved {
        return Err(EngineError::RecoveryRequired);
    }
    Ok(Binding {
        rule: serde_json::from_str(&rule).map_err(|_| EngineError::Invalid)?,
        input,
        model,
        pin: SkillPin {
            id: "orange.text-summary".into(),
            version,
            digest,
        },
        skill_revision,
        expires,
        minutes,
    })
}

fn manual_active(db: &Connection, owner: &str) -> rusqlite::Result<bool> {
    db.query_row(
        "SELECT EXISTS(SELECT 1 FROM local_schedule_manual_priority WHERE owner=?)",
        [owner],
        |r| r.get(0),
    )
}
fn close_idle_deadlines(db: &Connection, owner: &str, now: i64) -> Result<(), EngineError> {
    // A known unstarted ready Run can close. Dispatched/unknown work keeps its slot for reconciliation.
    let condition="SELECT rr.run_id FROM runtime_runs rr JOIN local_schedule_occurrences o ON o.run_id=rr.run_id
        WHERE o.owner=?1 AND rr.phase='ready' AND json_extract(rr.config,'$.deadline_unix')<=?2
        AND NOT EXISTS(SELECT 1 FROM runtime_invocations i WHERE i.run_id=rr.run_id AND i.state IN('dispatched','unknown'))";
    db.execute(&format!("INSERT INTO events(run_id,kind) SELECT run_id,'run.schedule_deadline' FROM ({condition})"),params![owner,now])?;
    db.execute(&format!("UPDATE runtime_runs SET phase='limited',failure='deadline' WHERE run_id IN ({condition})"),params![owner,now])?;
    Ok(())
}
pub(crate) fn latest(
    db: &Connection,
    owner: &str,
    schedule: &str,
    activation: &str,
) -> Result<Option<OccurrenceReceipt>, EngineError> {
    let tx = db.unchecked_transaction()?;
    let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version < 41 {
        return Err(JournalError::UnsupportedVersion.into());
    }
    let owned:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM local_schedule_activations a JOIN local_schedule_consents c USING(grant_id)
            WHERE a.activation_id=? AND c.owner=? AND c.schedule_id=?)",params![activation,owner,schedule],|r|r.get(0))?;
    if !owned {
        return Err(EngineError::Forbidden);
    }
    let row=tx.query_row("SELECT occurrence_id,scheduled_utc,run_id,skip_reason FROM local_schedule_occurrences WHERE owner=? AND schedule_id=? AND activation_id=? ORDER BY scheduled_unix DESC LIMIT 1",
            params![owner,schedule,activation],|r|Ok(OccurrenceReceipt{occurrence_id:r.get(0)?,scheduled_utc:r.get(1)?,run_id:r.get(2)?,skip_reason:r.get(3)?})).optional()?;
    tx.commit()?;
    Ok(row)
}
impl Journal {
    /// Called only after the local owner chooses automatic execution on this observed model connection.
    pub fn activate_local_summary(
        &mut self,
        owner: &str,
        schedule: &str,
        grant: &str,
        activation: &str,
        access: &WorkspaceGrant,
        model: &LocalModelIdentity,
    ) -> Result<ActivationReceipt, EngineError> {
        if !uuid4(activation) {
            return Err(EngineError::Invalid);
        }
        let key = model.connection_id().map_err(|_| EngineError::Invalid)?;
        let now = self.observe_schedule_time()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        binding(&tx, owner, schedule, grant, access, model, now)?;
        let existing:Option<(String,String,i64)>=tx.query_row("SELECT grant_id,model_key,activated_at FROM local_schedule_activations WHERE activation_id=?",
            [activation],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
        let applied = if let Some((old, old_key, t)) = existing {
            if old != grant || old_key != key {
                return Err(JournalError::Conflict.into());
            }
            t
        } else {
            if tx.execute("INSERT INTO local_schedule_activations(activation_id,grant_id,model_key,activated_at,watermark) VALUES(?,?,?,?,?) ON CONFLICT(grant_id) DO NOTHING",
                      params![activation,grant,key,now,now])?!=1{return Err(JournalError::Conflict.into());}
            now
        };
        tx.commit()?;
        Ok(ActivationReceipt {
            schedule_id: schedule.into(),
            grant_id: grant.into(),
            activation_id: activation.into(),
            model_connection_id: key,
            activated_unix: applied.to_string(),
        })
    }

    pub fn tick_local_summary(
        &mut self,
        owner: &str,
        schedule: &str,
        grant: &str,
        activation: &str,
        access: &WorkspaceGrant,
        model: &LocalModelIdentity,
    ) -> Result<ScheduleTick, EngineError> {
        let key = model.connection_id().map_err(|_| EngineError::Invalid)?;
        let now = self.observe_schedule_time()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let b = binding(&tx, owner, schedule, grant, access, model, now)?;
        let watermark:i64=tx.query_row("SELECT watermark FROM local_schedule_activations WHERE activation_id=? AND grant_id=? AND model_key=?",
            params![activation,grant,key],|r|r.get(0)).optional()?.ok_or(EngineError::Forbidden)?;
        close_idle_deadlines(&tx, owner, now)?;
        let flight:Option<(String,String,String,bool)>=tx.query_row("SELECT a.activation_id,r.run_id,r.phase,x.active FROM local_schedule_in_flight a JOIN runtime_runs r USING(run_id) JOIN runs x USING(run_id)
            WHERE a.owner=?", [owner],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))).optional()?;
        let manual = manual_active(&tx, owner)?;
        let mut result = ScheduleTick {
            occurrence: None,
            runnable_run_id: None,
            reconciliation_required: false,
        };
        if let Some((original, run, phase, active)) = &flight {
            if original == activation && phase == "ready" && *active && !manual {
                result.runnable_run_id = Some(run.clone());
            }
            result.reconciliation_required = !active
                || matches!(
                    phase.as_str(),
                    "model_pending" | "recovery_required" | "tools_pending"
                );
        }
        let stamp = |t| {
            jiff::Timestamp::from_second(t)
                .map(|v| v.to_string())
                .map_err(|_| EngineError::Invalid)
        };
        let due = calendar::preview(&PreviewCalendar {
            rule: b.rule,
            as_of_utc: stamp(now)?,
            processed_through_utc: Some(stamp(watermark)?),
            effect: PreviewEffect::ReadOnly,
            limit: 1,
        })
        .map_err(|_| EngineError::Invalid)?
        .catch_up;
        let Some(slot) = due else {
            tx.commit()?;
            return Ok(result);
        };
        let scheduled = slot
            .scheduled_utc
            .parse::<jiff::Timestamp>()
            .map_err(|_| EngineError::Invalid)?
            .as_second();
        let occurrence = calendar::occurrence_id(owner, schedule, &slot.scheduled_utc)
            .map_err(|_| EngineError::Invalid)?;
        let claim = ScheduleAdmission {
            activation_id: activation.into(),
            occurrence_id: occurrence,
            owner: owner.into(),
            schedule: schedule.into(),
            utc: slot.scheduled_utc,
            instant: scheduled,
            claimed: now,
        };
        if manual || flight.is_some() {
            let reason = if manual {
                "manual_priority"
            } else {
                "auto_in_flight"
            };
            result.occurrence = Some(claim.record(&tx, None, Some(reason))?);
            tx.commit()?;
            return Ok(result);
        }
        tx.commit()?;
        let run = format!("auto-{}", claim.occurrence_id);
        let config = RunConfig {
            owner: owner.into(),
            run_id: run.clone(),
            model_version: b.model,
            environment: access.environment().into(),
            policy: access.policy().into(),
            max_steps: 1,
            max_invocations: 1,
            max_output_tokens: 256,
            deadline_unix: b.expires.min(now + b.minutes * 60),
        };
        self.start_scheduled_summary(&config, access, &claim, b.input, &b.pin, b.skill_revision)?;
        result.occurrence = Some(OccurrenceReceipt {
            occurrence_id: claim.occurrence_id,
            scheduled_utc: claim.utc,
            run_id: Some(run.clone()),
            skip_reason: None,
        });
        result.runnable_run_id = Some(run);
        Ok(result)
    }

    pub(crate) fn check_schedule_dispatch(
        &mut self,
        owner: &str,
        run: &str,
        access: &WorkspaceGrant,
        key: Option<&str>,
    ) -> Result<(), EngineError> {
        let registered:Option<String>=self.connection.query_row("SELECT a.model_key FROM local_schedule_occurrences o JOIN local_schedule_activations a USING(activation_id)
                WHERE o.run_id=? AND o.owner=?",params![run,owner],|r|r.get(0)).optional()?;
        if registered.as_deref() != key {
            return Err(EngineError::Forbidden);
        }
        if key.is_none() {
            return Ok(());
        }
        let now = self.observe_schedule_time()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        close_idle_deadlines(&tx, owner, now)?;
        tx.commit()?;
        let live:bool=self.connection.query_row("SELECT EXISTS(SELECT 1 FROM local_schedule_occurrences o JOIN local_schedule_activations a USING(activation_id)
            JOIN local_active_schedule_grants h ON h.grant_id=a.grant_id JOIN local_schedule_consents c ON c.grant_id=h.grant_id JOIN runtime_runs rr ON rr.run_id=o.run_id
            WHERE rr.phase='ready' AND json_extract(rr.config,'$.deadline_unix')>? AND o.run_id=? AND h.owner=? AND c.resource=? AND c.environment=? AND c.policy=? AND h.expires_at>?)",
            params![now,run,owner,access.resource_identity(),access.environment(),access.policy(),now],|r|r.get(0))?;
        if !live || access.is_revoked() || access.owner() != owner {
            return Err(EngineError::Forbidden);
        }
        if manual_active(&self.connection, owner)? {
            return Err(JournalError::Busy.into());
        }
        Ok(())
    }
    pub fn latest_local_occurrence(
        &self,
        owner: &str,
        schedule: &str,
        activation: &str,
    ) -> Result<Option<OccurrenceReceipt>, EngineError> {
        latest(&self.connection, owner, schedule, activation)
    }
    pub async fn advance_local_summary<G: ModelGateway>(
        &mut self,
        owner: &str,
        target: ActivatedRun<'_>,
        access: &WorkspaceGrant,
        model: &LocalModelIdentity,
        gateway: &G,
        cancel: watch::Receiver<bool>,
    ) -> Result<RunView, EngineError> {
        let key = model.connection_id().map_err(|_| EngineError::Invalid)?;
        let now = self.observe_schedule_time()?;
        let (schedule,grant):(String,String)=self.connection.query_row("SELECT o.schedule_id,a.grant_id FROM local_schedule_occurrences o JOIN local_schedule_activations a USING(activation_id)
             WHERE o.owner=? AND o.run_id=? AND a.activation_id=? AND a.model_key=?",params![owner,target.run_id,target.activation_id,key],|r|Ok((r.get(0)?,r.get(1)?)))
             .optional()?.ok_or(EngineError::Forbidden)?;
        binding(
            &self.connection,
            owner,
            &schedule,
            &grant,
            access,
            model,
            now,
        )?;
        self.advance_scheduled_summary(owner, target.run_id, access, &key, gateway, cancel)
            .await
    }
}
