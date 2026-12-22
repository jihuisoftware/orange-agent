//! Only the current engine may record residency. A restart may finish
//! cleanup for that exact grant, never claim a new start or create output.
use super::*;
use orange_protocol::gpu_cleanup::{GpuCleanupEvidence, GpuProfile, GpuRecovery};

#[derive(Clone, Debug)]
pub(crate) struct Residency {
    pub command: String,
    pub instance: String,
    pub scope: String,
    pub grant: Grant,
    pub pid: u32,
    pub total: u32,
    pub before: u32,
    pub lowest: u32,
}
impl Residency {
    pub(crate) fn memory(&self, after: u32) -> GpuRecovery {
        GpuRecovery {
            total_mib: self.total,
            before_mib: self.before,
            lowest_free_mib: self.lowest,
            after_mib: after,
            resident_pid: self.pid,
            remaining_processes: 0,
        }
    }
    pub(crate) fn matches(&self, e: &GpuCleanupEvidence) -> bool {
        let m = &e.recovery;
        e.process.instance_id == self.instance
            && m.before_mib == self.before
            && m.total_mib == self.total
            && m.resident_pid == self.pid
            && m.lowest_free_mib == self.lowest
            && serde_json::to_value(&e.grant).ok() == serde_json::to_value(&self.grant).ok()
    }
}
type Result<T> = std::result::Result<T, ExecutionJournalError>;
impl ExecutionJournal {
    pub(crate) fn observe_gpu(&mut self, observation: &Residency, p: &GpuProfile) -> Result<()> {
        let v = observation;
        let r = self
            .record(&v.command)?
            .ok_or(ExecutionJournalError::Stale)?;
        if !orange_protocol::valid_digest(&v.scope)
            || r.state != "running"
            || r.grant.as_ref() != Some(&v.grant)
            || v.grant.mode != Holder::Remote
            || v.grant.device_id != p.policy.uuid
            || p.digest().as_deref() != Some(&r.assignment.execution_profile_digest)
            || !p
                .policy
                .permits_residency(v.pid, v.total, v.before, v.lowest)
        {
            return Err(ExecutionJournalError::Invalid);
        }
        let written=self.connection.execute(
            "INSERT INTO gpu_residency(singleton,command_id,instance_id,grant_id,engine_scope,pid,total_mib,before_mib,lowest_free_mib)
             SELECT 1,command_id,instance_id,?1,?2,?3,?4,?5,?6 FROM cpu_runs WHERE
                command_id=?7 AND instance_id=?8 AND phase IN ('starting','generating') AND profile_digest=?9 AND cleanup_confirmed=0
             ON CONFLICT(singleton) DO UPDATE SET lowest_free_mib=excluded.lowest_free_mib
             WHERE command_id=excluded.command_id AND instance_id=excluded.instance_id AND grant_id=excluded.grant_id
              AND engine_scope=excluded.engine_scope AND pid=excluded.pid AND total_mib=excluded.total_mib
              AND before_mib=excluded.before_mib",
            params![v.grant.grant_id,v.scope,v.pid,v.total,v.before,v.lowest,v.command,v.instance,r.assignment.execution_profile_digest])?;
        if written != 1 {
            return Err(ExecutionJournalError::Stale);
        }
        Ok(())
    }

    pub(crate) fn pending_gpu(
        &self,
        p: &GpuProfile,
    ) -> Result<Option<(Residency, Option<GpuCleanupEvidence>)>> {
        let mut query = self.connection.prepare(
            "SELECT s.*,r.instance_id AS run_instance,r.profile_digest,r.request_digest,
            r.cleanup_confirmed,r.cleanup_digest,f.evidence FROM gpu_residency s
            JOIN cpu_runs r USING(command_id) LEFT JOIN cpu_cleanup_facts f USING(command_id)",
        )?;
        let mut rows = query.query([])?;
        let Some(row) = rows.next()? else {
            return Ok(None);
        };
        let command: String = row.get("command_id")?;
        let r = self.record(&command)?.ok_or(ExecutionJournalError::Stale)?;
        let grant = r.grant.clone().ok_or(ExecutionJournalError::Stale)?;
        let v = Residency {
            command,
            instance: row.get("instance_id")?,
            scope: row.get("engine_scope")?,
            pid: row.get("pid")?,
            total: row.get("total_mib")?,
            before: row.get("before_mib")?,
            lowest: row.get("lowest_free_mib")?,
            grant,
        };
        if v.grant.grant_id != row.get::<_, String>("grant_id")?
            || v.grant.mode != Holder::Remote
            || v.grant.device_id != p.policy.uuid
            || v.instance != row.get::<_, String>("run_instance")?
            || row.get::<_, String>("profile_digest")? != r.assignment.execution_profile_digest
            || row.get::<_, String>("request_digest")? != r.assignment.request_projection_digest
            || p.digest().as_deref() != Some(&r.assignment.execution_profile_digest)
            || !p
                .policy
                .permits_residency(v.pid, v.total, v.before, v.lowest)
        {
            return Err(ExecutionJournalError::Stale);
        }
        let bytes: Option<Vec<u8>> = row.get("evidence")?;
        if row.get::<_, bool>("cleanup_confirmed")? != bytes.is_some() {
            return Err(ExecutionJournalError::Format);
        }
        let fact = if let Some(bytes) = bytes {
            let e = GpuCleanupEvidence::parse(&bytes).ok_or(ExecutionJournalError::Format)?;
            if !v.matches(&e)
                || e.profile != *p
                || e.local_cleanup_digest != row.get::<_, String>("cleanup_digest")?
                || e.request(&r.ack()?, &r.assignment, "delivery_unknown")
                    .is_none()
            {
                return Err(ExecutionJournalError::Format);
            }
            Some(e)
        } else {
            None
        };
        Ok(Some((v, fact)))
    }

    pub(crate) fn finish_gpu(
        &mut self,
        command: &str,
        e: &GpuCleanupEvidence,
        outcome: &str,
        response: Option<&str>,
        error: Option<&str>,
    ) -> Result<()> {
        let (v, prior) = self
            .pending_gpu(&e.profile)?
            .ok_or(ExecutionJournalError::Stale)?;
        let r = self.record(command)?.ok_or(ExecutionJournalError::Stale)?;
        let recovery = r.state == "unknown";
        if v.command != command
            || !v.matches(e)
            || prior.is_some()
            || !matches!(
                outcome,
                "computed_unsubmitted" | "cancelled" | "failed" | "authority_lost"
            )
            || (response.is_some() != (outcome == "computed_unsubmitted"))
            || response.is_some_and(|x| !orange_protocol::valid_digest(x))
            || (recovery && outcome != "authority_lost")
            || (!recovery && r.state != "running")
            || e.request(&r.ack()?, &r.assignment, "delivery_unknown")
                .is_none()
        {
            return Err(ExecutionJournalError::Invalid);
        }
        let bytes = serde_json::to_vec(e).map_err(|_| ExecutionJournalError::Invalid)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let updated=tx.execute("UPDATE cpu_runs SET phase=?1,response_digest=?2,cleanup_digest=?3,cleanup_confirmed=1,error_code=?4
          WHERE command_id=?5 AND instance_id=?6 AND cleanup_confirmed=0 AND response_digest IS NULL AND cleanup_digest IS NULL
          AND ((?7 AND phase='cleanup_unknown') OR (NOT ?7 AND phase IN('starting','generating')))",
          params![outcome,response,e.local_cleanup_digest,error,command,v.instance,recovery])?;
        if updated != 1 {
            return Err(ExecutionJournalError::Stale);
        }
        tx.execute(
            "INSERT INTO cpu_cleanup_facts(command_id,model_instance_id,evidence) VALUES(?,?,?)",
            params![command, v.instance, bytes],
        )?;
        tx.commit()?;
        Ok(())
    }
    pub(crate) fn clear_gpu(&mut self, command: &str, grant: &Grant) -> Result<()> {
        if self.connection.execute(
            "DELETE FROM gpu_residency WHERE command_id=? AND grant_id=?",
            params![command, grant.grant_id],
        )? != 1
        {
            return Err(ExecutionJournalError::Stale);
        }
        Ok(())
    }
}
