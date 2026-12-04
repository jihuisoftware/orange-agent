//! Recorded outcome and collective cleanup progress. A receipt has no dispatch or device-reuse authority.
use super::*;

#[derive(Debug, Serialize)]
pub struct MemberReceipt {
    pub rank: u8,
    pub device_id: String,
    pub original_grant_id: String,
    pub original_generation: String,
    pub confirmed_in_last_round: bool,
}
#[derive(Debug, Serialize)]
pub struct GroupHistory {
    pub group_id: String,
    pub approved_profile: String,
    pub requirements_sha256: String,
    pub original_epoch: String,
    pub recorded_state: String,
    pub cleanup_rounds: String,
    pub latest_round_epoch: Option<String>,
    pub cleanup_progress: String,
    pub latest_round: Option<String>,
    pub members: Vec<MemberReceipt>,
}
#[derive(Debug, Serialize)]
pub struct GroupReceipt {
    pub version: u8,
    pub request_id: String,
    pub recorded_outcome: String,
    pub journal_epoch: String,
    pub group: Option<GroupHistory>,
}

type StoredGroup = (String, String, String, i64, String, u8, Option<String>);
fn read(
    db: &Connection,
    request: &str,
    supervisor: Option<&str>,
) -> Result<Option<GroupReceipt>, BrokerError> {
    if !valid_id(request) {
        return Err(BrokerError::Invalid);
    }
    let tx = db.unchecked_transaction()?;
    let epoch: i64 = tx.query_row("SELECT epoch FROM broker_meta WHERE singleton=1", [], |r| {
        r.get(0)
    })?;
    let row:Option<(String,String)>=tx.query_row("SELECT supervisor,result FROM broker_commands WHERE request_id=?1 AND kind='group.reserve' AND (?2 IS NULL OR supervisor=?2)",params![request,supervisor],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
    let Some((actor, raw)) = row else {
        return Ok(None);
    };
    let saved: GroupAcquire = decode(&raw)?;
    let group: Option<StoredGroup> = tx
        .query_row(
            "SELECT group_id,profile_id,digest,epoch,state,members,probe_round
        FROM gpu_group_reservations WHERE request_id=? AND supervisor=?",
            params![request, actor],
            |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                ))
            },
        )
        .optional()?;
    let (result, history) = match (saved, group) {
        (GroupAcquire::Busy, None) => ("busy", None),
        (GroupAcquire::RecoveryRequired, None) => ("recovery_required", None),
        (
            GroupAcquire::Reserved { reservation: r },
            Some((id, profile, digest, original, state, count, round)),
        ) => {
            if id != r.group_id
                || profile != r.profile_id
                || digest != r.requirements_sha256
                || original != r.broker_epoch
                || usize::from(count) != r.members.len()
                || !matches!(count, 2 | 4)
            {
                return Err(BrokerError::RecoveryRequired);
            }
            let rounds: i64 = tx.query_row(
                "SELECT count(DISTINCT round_id) FROM gpu_group_probe_challenges WHERE group_id=?",
                [&id],
                |r| r.get(0),
            )?;
            let mut stmt=tx.prepare("SELECT m.rank,m.device_id,m.grant_id,g.generation,g.epoch,g.supervisor,g.profile_id,g.mode,
                EXISTS(SELECT 1 FROM gpu_group_probe_receipts p WHERE p.group_id=m.group_id AND p.device_id=m.device_id AND p.round_id=?)
                FROM gpu_group_members m JOIN grants g ON g.grant_id=m.grant_id AND g.device_id=m.device_id WHERE m.group_id=? ORDER BY m.rank")?;
            let mut rows = stmt.query(params![round, id])?;
            let mut members = Vec::new();
            while let Some(row) = rows.next()? {
                let rank: u8 = row.get(0)?;
                let device: String = row.get(1)?;
                let grant: String = row.get(2)?;
                let generation: i64 = row.get(3)?;
                let expected = r
                    .members
                    .get(usize::from(rank))
                    .ok_or(BrokerError::RecoveryRequired)?;
                if usize::from(rank) != members.len()
                    || expected.device_id != device
                    || expected.grant_id != grant
                    || expected.slot_generation != generation
                    || expected.broker_epoch != original
                    || expected.supervisor_instance != actor
                    || expected.profile_id != profile
                    || expected.mode != Holder::Local
                    || row.get::<_, i64>(4)? != original
                    || row.get::<_, String>(5)? != actor
                    || row.get::<_, String>(6)? != profile
                    || row.get::<_, String>(7)? != "local"
                {
                    return Err(BrokerError::RecoveryRequired);
                }
                members.push(MemberReceipt {
                    rank,
                    device_id: device,
                    original_grant_id: grant,
                    original_generation: generation.to_string(),
                    confirmed_in_last_round: row.get(8)?,
                });
            }
            if members.len() != usize::from(count)
                || (state == "released" && !members.iter().all(|m| m.confirmed_in_last_round))
            {
                return Err(BrokerError::RecoveryRequired);
            }
            if !matches!(
                state.as_str(),
                "reserved" | "draining" | "quarantined" | "released"
            ) {
                return Err(BrokerError::RecoveryRequired);
            }
            let round_epoch = if let Some(round_id) = &round {
                let (n,low,high):(i64,Option<i64>,Option<i64>)=tx.query_row("SELECT count(*),min(epoch),max(epoch) FROM gpu_group_probe_challenges WHERE group_id=? AND round_id=?",
                    params![id,round_id],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?)))?;
                if n != i64::from(count) || low != high || low.is_none() {
                    return Err(BrokerError::RecoveryRequired);
                }
                low
            } else {
                None
            };
            let progress = match round_epoch {
                None => "none",
                Some(old) if old != epoch && state != "released" => "superseded_by_epoch",
                Some(_) if members.iter().all(|m| m.confirmed_in_last_round) => "complete",
                Some(_) => "partial",
            };
            (
                "reserved",
                Some(GroupHistory {
                    group_id: id,
                    approved_profile: profile,
                    requirements_sha256: digest,
                    original_epoch: original.to_string(),
                    recorded_state: state,
                    cleanup_rounds: rounds.to_string(),
                    latest_round_epoch: round_epoch.map(|v| v.to_string()),
                    cleanup_progress: progress.into(),
                    latest_round: round,
                    members,
                }),
            )
        }
        _ => return Err(BrokerError::RecoveryRequired),
    };
    tx.commit()?;
    Ok(Some(GroupReceipt {
        version: 1,
        request_id: request.into(),
        recorded_outcome: result.into(),
        journal_epoch: epoch.to_string(),
        group: history,
    }))
}
impl Broker {
    pub fn gpu_group_receipt(
        &self,
        supervisor: &Supervisor,
        request: &str,
    ) -> Result<Option<GroupReceipt>, BrokerError> {
        self.authenticate(supervisor)?;
        read(&self.connection, request, Some(&supervisor.instance))
    }
}

#[cfg(unix)]
pub struct ClosedGroupReader {
    db: Connection,
    _lock: storage::JournalLock,
}
#[cfg(unix)]
impl ClosedGroupReader {
    pub fn open(path: &Path) -> Result<Self, BrokerError> {
        let (db, lock) = storage::open_closed_readonly(path)?;
        let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version != 3 {
            return Err(BrokerError::StoragePolicy);
        }
        let owner: String =
            db.query_row("SELECT owner FROM broker_meta WHERE singleton=1", [], |r| {
                r.get(0)
            })?;
        if owner != format!("unix-uid-{}", rustix::process::geteuid().as_raw()) {
            return Err(BrokerError::Unauthorized);
        }
        Ok(Self { db, _lock: lock })
    }
    pub fn gpu_group_receipt(&self, request: &str) -> Result<Option<GroupReceipt>, BrokerError> {
        read(&self.db, request, None)
    }
}
