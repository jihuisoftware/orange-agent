//! Atomically reserve local GPU slots. Individual member grants never authorize a launch.
use super::*;
use crate::gpu_topology::requirements::Assessment;
use std::collections::BTreeSet;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ApprovedGpuGroup {
    pub profile_id: String,
    pub requirements_sha256: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct GroupReservation {
    pub group_id: String,
    pub profile_id: String,
    pub requirements_sha256: String,
    pub broker_epoch: i64,
    pub members: Vec<Grant>,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "result", rename_all = "snake_case", deny_unknown_fields)]
pub enum GroupAcquire {
    Reserved { reservation: GroupReservation },
    Busy,
    RecoveryRequired,
}

pub(super) fn validate_policies(
    config: &BrokerConfig,
    policies: &[ApprovedGpuGroup],
) -> Result<(), BrokerError> {
    let mut names = BTreeSet::new();
    if policies.len() > 64
        || policies.iter().any(|p| {
            !valid_digest(&p.requirements_sha256)
                || !names.insert(&p.profile_id)
                || !config
                    .approved_profiles
                    .iter()
                    .any(|known| known.id == p.profile_id)
        })
    {
        return Err(BrokerError::Invalid);
    }
    Ok(())
}
pub(super) fn restricted_profile(db: &Connection, profile: &str) -> Result<bool, BrokerError> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM gpu_group_profiles WHERE profile_id=?)",
        [profile],
        |r| r.get(0),
    )?)
}
pub(super) fn active_group(db: &Connection, device: &str) -> Result<Option<String>, BrokerError> {
    Ok(db
        .query_row(
            "SELECT group_id FROM gpu_group_holds WHERE device_id=?",
            [device],
            |r| r.get(0),
        )
        .optional()?)
}
pub(super) fn restore(db: &Connection, policies: &[ApprovedGpuGroup]) -> Result<(), BrokerError> {
    // An old single-slot allocation must be cleared before dedicating its profile to groups.
    for p in policies {
        let prior: Option<String> = db
            .query_row(
                "SELECT requirements_sha256 FROM gpu_group_profiles WHERE profile_id=?",
                [&p.profile_id],
                |r| r.get(0),
            )
            .optional()?;
        match prior {
            Some(old) if old != p.requirements_sha256 => return Err(BrokerError::Conflict),
            Some(_) => {}
            None => {
                let occupied:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM grants WHERE profile_id=? AND state NOT IN('released','revoked'))",[&p.profile_id],|r|r.get(0))?;
                if occupied {
                    return Err(BrokerError::RecoveryRequired);
                }
                db.execute(
                    "INSERT INTO gpu_group_profiles VALUES(?,?)",
                    params![p.profile_id, p.requirements_sha256],
                )?;
            }
        }
    }
    let damaged:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM gpu_group_reservations r WHERE r.members<>(SELECT count(*) FROM gpu_group_members m WHERE m.group_id=r.group_id))
        OR EXISTS(SELECT 1 FROM gpu_group_holds m LEFT JOIN slots s USING(device_id) WHERE s.grant_id IS NOT m.grant_id)",[],|r|r.get(0))?;
    if damaged {
        return Err(BrokerError::RecoveryRequired);
    }
    db.execute("UPDATE gpu_group_reservations SET state='quarantined' WHERE state IN ('reserved','draining')",[])?;
    Ok(())
}

impl Broker {
    pub fn reserve_local_gpu_group(
        &mut self,
        supervisor: &Supervisor,
        request_id: &str,
        profile_id: &str,
        observed: &Assessment,
    ) -> Result<GroupAcquire, BrokerError> {
        self.authenticate(supervisor)?;
        if !valid_id(request_id) {
            return Err(BrokerError::Invalid);
        }
        let fit = observed
            .local_reservation()
            .ok_or(BrokerError::ProfileRejected)?;
        if !self
            .group_policies
            .iter()
            .any(|p| p.profile_id == profile_id && p.requirements_sha256 == fit.digest)
            || !self.config.approved_profiles.iter().any(|p| {
                p.id == profile_id
                    && p.model_sha256 == fit.model
                    && p.execution_digest == fit.execution
            })
            || !fit
                .devices
                .iter()
                .all(|d| self.config.devices.iter().any(|device| device == d))
        {
            return Err(BrokerError::ProfileRejected);
        }
        let fingerprint = digest("broker.local.group.reserve.v1", &(profile_id, fit.digest))?;
        let now = self.ticks()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let prior: Option<(String, String, String, String)> = tx
            .query_row(
                "SELECT supervisor,kind,digest,result FROM broker_commands WHERE request_id=?",
                [request_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        if let Some((actor, kind, previous, record)) = prior {
            if actor != supervisor.instance || kind != "group.reserve" || previous != fingerprint {
                return Err(BrokerError::Conflict);
            }
            let value: GroupAcquire = decode(&record)?;
            if let GroupAcquire::Reserved { reservation } = &value {
                let usable:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM gpu_group_reservations WHERE group_id=? AND request_id=? AND state='reserved' AND supervisor=? AND epoch=? AND expires_ms>?)",
                    params![reservation.group_id,request_id,supervisor.instance,self.epoch,now],|r|r.get(0))?;
                if !usable {
                    return Err(BrokerError::Stale);
                }
                if reservation.profile_id != profile_id
                    || reservation.requirements_sha256 != fit.digest
                    || reservation.broker_epoch != self.epoch
                    || reservation.members.len() != fit.devices.len()
                {
                    return Err(BrokerError::RecoveryRequired);
                }
                for (rank, (g, device)) in reservation.members.iter().zip(&fit.devices).enumerate()
                {
                    if g.device_id != *device
                        || g.mode != Holder::Local
                        || g.supervisor_instance != supervisor.instance
                        || g.profile_id != profile_id
                        || g.broker_epoch != self.epoch
                    {
                        return Err(BrokerError::RecoveryRequired);
                    }
                    let matches:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM gpu_group_members m JOIN slots s USING(device_id)
                        JOIN grants g ON g.grant_id=m.grant_id WHERE m.group_id=? AND m.rank=? AND m.grant_id=? AND m.device_id=?
                          AND s.state='reserved_local' AND s.grant_id=m.grant_id AND s.generation=? AND s.epoch=? AND g.state='reserved')",
                        params![reservation.group_id,u8::try_from(rank).map_err(|_|BrokerError::Invalid)?,g.grant_id,device,g.slot_generation,self.epoch],|r|r.get(0))?;
                    if !matches {
                        return Err(BrokerError::RecoveryRequired);
                    }
                }
            } else if tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM gpu_group_reservations WHERE request_id=?)",
                [request_id],
                |r| r.get::<_, bool>(0),
            )? {
                return Err(BrokerError::RecoveryRequired);
            }
            if !observed.current_fit() {
                return Err(BrokerError::Stale);
            }
            return Ok(value);
        }
        let mut clean = Vec::with_capacity(fit.devices.len());
        let mut occupied = false;
        let mut recovery = false;
        for device in &fit.devices {
            let (state, epoch, generation, prior): (String, i64, i64, Option<String>) = tx
                .query_row(
                    "SELECT state,epoch,generation,grant_id FROM slots WHERE device_id=?",
                    [device],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )?;
            if state == "reconciling" || state == "quarantined" || epoch != self.epoch {
                recovery = true;
            } else if state != "idle" || prior.is_some() || active_group(&tx, device)?.is_some() {
                occupied = true;
            }
            clean.push((
                device,
                generation
                    .checked_add(1)
                    .ok_or(BrokerError::RecoveryRequired)?,
            ));
        }
        let outcome = if recovery {
            GroupAcquire::RecoveryRequired
        } else if occupied {
            GroupAcquire::Busy
        } else {
            let id = format!("group-{}", uuid::Uuid::new_v4());
            let expiry = now.checked_add(15000).ok_or(BrokerError::Invalid)?;
            tx.execute("INSERT INTO gpu_group_reservations(group_id,request_id,supervisor,epoch,profile_id,digest,members,expires_ms,state)
                VALUES(?,?,?,?,?,?,?,?,'reserved')",params![id,request_id,supervisor.instance,self.epoch,profile_id,fit.digest,u8::try_from(clean.len()).map_err(|_|BrokerError::Invalid)?,expiry])?;
            let mut members = Vec::new();
            for (rank, (device, generation)) in clean.into_iter().enumerate() {
                let grant = Grant {
                    grant_id: format!("grant-{}", uuid::Uuid::new_v4()),
                    device_id: (*device).into(),
                    broker_epoch: self.epoch,
                    slot_generation: generation,
                    supervisor_instance: supervisor.instance.clone(),
                    mode: Holder::Local,
                    profile_id: profile_id.into(),
                };
                persist_reservation(&tx, &grant, None, expiry)?;
                tx.execute("INSERT INTO gpu_group_members(group_id,rank,device_id,grant_id) VALUES(?,?,?,?)",params![id,u8::try_from(rank).map_err(|_|BrokerError::Invalid)?,grant.device_id,grant.grant_id])?;
                members.push(grant);
            }
            tx.execute("UPDATE broker_meta SET remote_allowed=0", [])?;
            tx.execute(
                "INSERT INTO broker_events(kind,details) VALUES('group.reserved',?)",
                [json(&id)?],
            )?;
            GroupAcquire::Reserved {
                reservation: GroupReservation {
                    group_id: id,
                    profile_id: profile_id.into(),
                    requirements_sha256: fit.digest.into(),
                    broker_epoch: self.epoch,
                    members,
                },
            }
        };
        tx.execute("INSERT INTO broker_commands(request_id,supervisor,kind,digest,result) VALUES(?,?,'group.reserve',?,?)",params![request_id,supervisor.instance,fingerprint,json(&outcome)?])?;
        if matches!(outcome, GroupAcquire::Reserved { .. }) && !observed.current_fit() {
            return Err(BrokerError::Stale);
        }
        tx.commit()?;
        Ok(outcome)
    }

    pub fn begin_local_group_drain(
        &mut self,
        supervisor: &Supervisor,
        group: &str,
    ) -> Result<(), BrokerError> {
        self.authenticate(supervisor)?;
        let permitted:bool=self.connection.query_row("SELECT EXISTS(SELECT 1 FROM gpu_group_reservations WHERE group_id=? AND supervisor=? AND epoch=? AND state IN('reserved','draining'))",
            params![group,supervisor.instance,self.epoch],|r|r.get(0))?;
        if !permitted {
            return Err(BrokerError::Stale);
        }
        self.drain_group(group, "local_group_drain")
    }
    pub(super) fn drain_group(&mut self, group: &str, reason: &str) -> Result<(), BrokerError> {
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if tx.execute("UPDATE gpu_group_reservations SET state='draining' WHERE group_id=? AND state='reserved'",[group])?==1{
            tx.execute("UPDATE slots SET state='draining',reason=? WHERE grant_id IN(SELECT grant_id FROM gpu_group_holds WHERE group_id=?)",params![reason,group])?;
            tx.execute("UPDATE grants SET state='draining' WHERE grant_id IN(SELECT grant_id FROM gpu_group_holds WHERE group_id=?)",[group])?;
            tx.execute("INSERT INTO broker_events(kind,details) VALUES('group.draining',?)",[json(&(group,reason))?])?;
        }
        tx.commit()?;
        Ok(())
    }
    /// A trusted OS probe must independently confirm every device in one round before any slot is reused.
    pub async fn reconcile_gpu_group<P: ResourceProbe>(
        &mut self,
        group: &str,
        probe: &P,
    ) -> Result<(), BrokerError> {
        let count:u8=self.connection.query_row("SELECT members FROM gpu_group_reservations WHERE group_id=? AND state IN('draining','quarantined')",[group],|r|r.get(0)).optional()?.ok_or(BrokerError::Stale)?;
        let devices = {
            let mut q = self.connection.prepare(
                "SELECT device_id FROM gpu_group_holds WHERE group_id=? ORDER BY device_id",
            )?;
            q.query_map([group], |r| r.get::<_, String>(0))?
                .collect::<Result<Vec<_>, _>>()?
        };
        if devices.len() != usize::from(count) || !matches!(count, 2 | 4) {
            return Err(BrokerError::RecoveryRequired);
        }
        let round = uuid::Uuid::new_v4().to_string();
        let mut challenges = Vec::new();
        for device in devices {
            let slot = self.slot(&device)?;
            if slot.broker_epoch != self.epoch || slot.grant.is_none() {
                return Err(BrokerError::Stale);
            }
            challenges.push(ProbeChallenge {
                device_id: device,
                broker_epoch: self.epoch,
                slot_generation: slot.slot_generation,
                prior_grant: slot.grant,
                nonce: uuid::Uuid::new_v4().to_string(),
            });
        }
        {
            let tx = self
                .connection
                .transaction_with_behavior(TransactionBehavior::Immediate)?;
            tx.execute("UPDATE gpu_group_reservations SET state='quarantined',probe_round=? WHERE group_id=?",params![round,group])?;
            for c in &challenges {
                tx.execute("INSERT INTO gpu_group_probe_challenges(round_id,group_id,device_id,epoch,generation,nonce) VALUES(?,?,?,?,?,?)",
                    params![round,group,c.device_id,c.broker_epoch,c.slot_generation,c.nonce])?;
            }
            tx.execute("UPDATE slots SET state='quarantined',reason='group_probe_pending' WHERE grant_id IN(SELECT grant_id FROM gpu_group_holds WHERE group_id=?)",[group])?;
            tx.execute("UPDATE grants SET state='quarantined' WHERE grant_id IN(SELECT grant_id FROM gpu_group_holds WHERE group_id=?)",[group])?;
            tx.execute(
                "INSERT INTO broker_events(kind,details) VALUES('group.probe_started',?)",
                [json(&(group, &round))?],
            )?;
            tx.commit()?;
        }
        for c in &challenges {
            let observed = checked_probe(probe, c).await?;
            self.connection.execute("INSERT INTO gpu_group_probe_receipts(round_id,group_id,device_id,epoch,generation,nonce,evidence_digest) VALUES(?,?,?,?,?,?,?)",
                params![round,group,c.device_id,c.broker_epoch,c.slot_generation,c.nonce,observed.evidence_digest])?;
        }
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if tx.execute("UPDATE gpu_group_reservations SET state='released' WHERE group_id=? AND state='quarantined' AND probe_round=?",params![group,round])?!=1{return Err(BrokerError::Stale)}
        for c in &challenges {
            let g = c.prior_grant.as_ref().ok_or(BrokerError::Stale)?;
            let generation = c
                .slot_generation
                .checked_add(1)
                .ok_or(BrokerError::RecoveryRequired)?;
            if tx.execute("UPDATE slots SET state='idle',grant_id=NULL,generation=?,reason=NULL WHERE device_id=? AND epoch=? AND generation=? AND grant_id=? AND state='quarantined'",
                params![generation,c.device_id,self.epoch,c.slot_generation,g.grant_id])?!=1{return Err(BrokerError::Stale)}
            tx.execute(
                "UPDATE grants SET state='released' WHERE grant_id=? AND state='quarantined'",
                [&g.grant_id],
            )?;
        }
        tx.execute(
            "INSERT INTO broker_events(kind,details) VALUES('group.released',?)",
            [json(&(group, round))?],
        )?;
        tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests;
