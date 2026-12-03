use super::*;
use crate::api::schedules::*;
use orange_agent_runtime::schedules::{ActivatedRun, SummaryConsent};
use orange_protocol::{Money, local_model::LocalModelIdentity, schedule_calendar::CalendarRule};
use tokio::sync::watch;

fn access(
    host: &Host,
    selection: &ScheduleWorkspace,
) -> Result<workspace::WorkspaceGrant, BridgeError> {
    if host.access_tokens.get(&selection.workspace_id) != Some(&selection.session_token) {
        return Err(failure("WORKSPACE_SESSION_ACCESS_REQUIRED"));
    }
    let w = host
        .journal
        .workspace(LOCAL_OWNER, &selection.workspace_id)
        .map_err(workspace_error)?;
    if !w.active || w.version != selection.permission_version {
        return Err(failure("WORKSPACE_PERMISSION_CHANGED"));
    }
    host.grants
        .get(&selection.workspace_id)
        .filter(|g| !g.is_revoked())
        .cloned()
        .ok_or_else(|| failure("WORKSPACE_SESSION_ACCESS_REQUIRED"))
}
fn model(host: &Host) -> Result<(LocalModelIdentity, String), BridgeError> {
    if !host.service.as_ref().is_some_and(|s| s.ready()) {
        return Err(failure("MODEL_SERVICE_UNAVAILABLE"));
    }
    let m = host
        .model
        .as_ref()
        .ok_or_else(|| failure("MODEL_NOT_CONFIGURED"))?;
    let identity = m
        .identity
        .as_ref()
        .ok_or_else(|| failure("PRIVATE_MODEL_SERVICE_REQUIRED"))?;
    let id = identity
        .connection_id()
        .map_err(|_| failure("INVALID_MODEL_SERVICE"))?;
    if id != m.view.model_id {
        return Err(failure("MODEL_CONTEXT_CHANGED"));
    }
    Ok((identity.clone(), id))
}

fn inventory_rows(
    h: &Host,
    workspace: &ScheduleWorkspace,
    grant: &workspace::WorkspaceGrant,
) -> Result<Vec<LocalSummaryRow>, BridgeError> {
    let rows = h
        .journal
        .local_schedule_inventory(LOCAL_OWNER, &workspace.workspace_id, grant)
        .map_err(runs::engine_error)?;
    Ok(rows
        .into_iter()
        .map(|r| LocalSummaryRow {
            schedule_id: r.schedule_id,
            grant_id: r.grant_id,
            activation_id: r.activation_id,
            time_zone: r.rule.time_zone,
            weekdays: r.rule.weekdays,
            first_minute: r.rule.first_minute,
            last_minute: r.rule.last_minute,
            interval_minutes: r.rule.every_minutes,
            expires_unix: r.expires_unix,
            model_id: r.model_version,
        })
        .collect())
}
pub(crate) async fn list(
    handle: String,
    workspace: ScheduleWorkspace,
) -> Result<Vec<LocalSummaryRow>, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        inventory_rows(h, &workspace, &access(h, &workspace)?)
    })
    .await
}
pub(crate) async fn list_with_receipts(
    handle: String,
    workspace: ScheduleWorkspace,
) -> Result<Vec<LocalSummaryEntry>, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        let grant = access(h, &workspace)?;
        let rows = inventory_rows(h, &workspace, &grant)?;
        let mut entries = Vec::with_capacity(rows.len());
        for summary in rows {
            let latest = if let Some(id) = &summary.activation_id {
                h.journal
                    .latest_local_occurrence(LOCAL_OWNER, &summary.schedule_id, id)
                    .map_err(runs::engine_error)?
                    .map(|o| LocalSummaryReceipt {
                        occurrence_id: o.occurrence_id,
                        scheduled_utc: o.scheduled_utc,
                        run_id: o.run_id,
                        skip_reason: o.skip_reason,
                    })
            } else {
                None
            };
            entries.push(LocalSummaryEntry { summary, latest });
        }
        if grant.is_revoked() {
            return Err(failure("WORKSPACE_SESSION_ACCESS_REQUIRED"));
        }
        Ok(entries)
    })
    .await
}
pub(crate) async fn grant(
    handle: String,
    workspace: ScheduleWorkspace,
    request: DailySummaryRequest,
) -> Result<(), BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        let access = access(h, &workspace)?;
        let (_, model) = model(h)?;
        if model != request.model_id {
            return Err(failure("MODEL_CONTEXT_CHANGED"));
        }
        let skill = h
            .journal
            .skills(LOCAL_OWNER)
            .map_err(runs::engine_error)?
            .into_iter()
            .find(|s| {
                s.enabled
                    && s.pin.id == "orange.text-summary"
                    && s.pin.digest == request.template_digest
                    && s.revision.to_string() == request.template_revision
                    && s.tools.is_empty()
            })
            .ok_or_else(|| failure("SKILL_SELECTION_CHANGED"))?;
        let req = SummaryConsent {
            workspace_id: workspace.workspace_id,
            workspace_revision: workspace.permission_version,
            previous_grant_id: None,
            schedule_id: request.schedule_id,
            grant_id: request.grant_id,
            template: skill.pin,
            template_revision: skill.revision,
            model_version: model.clone(),
            rule: CalendarRule {
                time_zone: request.time_zone,
                weekdays: (1..=7).collect(),
                first_minute: request.minute_of_day,
                last_minute: request.minute_of_day,
                every_minutes: 15,
            },
            instruction: request.instruction,
            ttl_days: 30,
            run_minutes: 10,
            per_run_limit: Money(Credits::ZERO),
            daily_limit: Money(Credits::ZERO),
        };
        let receipt = h
            .journal
            .grant_summary_schedule(LOCAL_OWNER, &req, &access, &model)
            .map_err(runs::engine_error)?;
        if !receipt.current || receipt.state != "granted" {
            return Err(failure("SCHEDULE_CONSENT_CHANGED"));
        }
        Ok(())
    })
    .await
}
pub(crate) async fn activate(
    handle: String,
    workspace: ScheduleWorkspace,
    schedule: String,
    grant: String,
    activation: String,
) -> Result<(), BridgeError> {
    crate::actor::call(handle.clone(), move |registry, _| {
        let h = registry.current(&handle)?;
        let access = access(h, &workspace)?;
        let (model, _) = model(h)?;
        h.journal
            .activate_local_summary(LOCAL_OWNER, &schedule, &grant, &activation, &access, &model)
            .map_err(runs::engine_error)?;
        Ok(())
    })
    .await
}
pub(crate) async fn withdraw(
    handle: String,
    schedule: String,
    grant: String,
) -> Result<String, BridgeError> {
    let permit = crate::actor::schedule_permit(&handle, &schedule, &grant, true)?;
    crate::actor::call(handle.clone(), move |registry, _| {
        let _held = permit;
        Ok(registry
            .current(&handle)?
            .journal
            .withdraw_schedule_consent(LOCAL_OWNER, &schedule, &grant)
            .map_err(runs::engine_error)?
            .state)
    })
    .await
}
pub(crate) async fn tick(
    handle: String,
    workspace: ScheduleWorkspace,
    schedule: String,
    grant: String,
    activation: String,
) -> Result<LocalSummaryTick, BridgeError> {
    let mut permit = crate::actor::schedule_permit(&handle, &schedule, &grant, false)?;
    crate::actor::call(handle.clone(), move |registry, rt| {
        if *permit.cancel.borrow() {
            return Err(failure("SCHEDULE_CONSENT_CHANGED"));
        }
        let h = registry.current(&handle)?;
        let access = access(h, &workspace)?;
        let (identity, _) = model(h)?;
        let admitted = h
            .journal
            .tick_local_summary(
                LOCAL_OWNER,
                &schedule,
                &grant,
                &activation,
                &access,
                &identity,
            )
            .map_err(runs::engine_error)?;
        let mut result = LocalSummaryTick {
            scheduled_utc: admitted
                .occurrence
                .as_ref()
                .map(|r| r.scheduled_utc.clone()),
            run_id: admitted.runnable_run_id.clone(),
            phase: None,
            skip_reason: admitted.occurrence.and_then(|o| o.skip_reason),
            reconciliation_required: admitted.reconciliation_required,
        };
        if let Some(run) = admitted.runnable_run_id {
            let (_, _, run_grant, mut run_cancel) = registry.run_context(&handle, &run)?;
            let h = registry.current(&handle)?;
            let gateway = runs::GatewayRef(
                h.model
                    .as_ref()
                    .ok_or_else(|| failure("MODEL_NOT_CONFIGURED"))?
                    .gateway
                    .as_ref(),
            );
            let (stop, rx) = watch::channel(*run_cancel.borrow() || *permit.cancel.borrow());
            let completed = rt
                .block_on(async {
                    let work = h.journal.advance_local_summary(
                        LOCAL_OWNER,
                        ActivatedRun {
                            activation_id: &activation,
                            run_id: &run,
                        },
                        &run_grant,
                        &identity,
                        &gateway,
                        rx,
                    );
                    tokio::pin!(work);
                    tokio::select! {
                        biased;
                        _=run_cancel.changed()=>{stop.send_replace(true);work.await},
                        _=permit.cancel.changed()=>{stop.send_replace(true);work.await},
                        outcome=&mut work=>outcome,
                    }
                })
                .map_err(runs::engine_error)?;
            use orange_agent_runtime::engine::Phase;
            if matches!(
                completed.phase,
                Phase::Completed | Phase::Cancelled | Phase::Limited | Phase::Failed
            ) {
                // The journal retains the result. A future inspection reacquires live access.
                h.run_grants.remove(&run);
                registry
                    .signals
                    .lock()
                    .map_err(|_| failure("HOST_INTERNAL"))?
                    .runs
                    .remove(&run);
            }
            result.phase = Some(
                serde_json::to_value(completed.phase)
                    .ok()
                    .and_then(|s| s.as_str().map(str::to_owned))
                    .ok_or_else(|| failure("RUN_INVALID_STATE"))?,
            );
        }
        Ok(result)
    })
    .await
}
