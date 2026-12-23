use super::*;
use crate::skills;
use serde_json::json;
struct Fixture {
    _state: tempfile::TempDir,
    _workspace: tempfile::TempDir,
    journal: Journal,
    access: WorkspaceGrant,
    request: SummaryConsent,
}
impl Fixture {
    fn new() -> Self {
        let state = crate::storage::private_temp();
        let workspace = tempfile::tempdir().expect("fixture: tempdir");
        let mut journal =
            Journal::open(&state.path().join("journal.sqlite")).expect("fixture: open");
        let w = journal
            .authorize_workspace("alice", "select", workspace.path(), "read-policy")
            .expect("fixture: authorize workspace");
        let access = journal
            .open_workspace("alice", &w.workspace_id)
            .expect("fixture: open workspace");
        let pin = skills::bundled()
            .expect("fixture: bundled")
            .into_iter()
            .find(|t| t.id == "orange.text-summary")
            .expect("fixture: find")
            .pin()
            .expect("fixture: pin");
        let rev = journal
            .set_skill_enabled("alice", &pin, 0, true)
            .expect("fixture: set skill enabled");
        let request=serde_json::from_value(json!({"schedule_id":uuid::Uuid::new_v4().to_string(),"grant_id":uuid::Uuid::new_v4().to_string(),"previous_grant_id":null,
             "workspace_id":w.workspace_id,"workspace_revision":w.version,"template":pin,"template_revision":rev.to_string(),"model_version":"local-summary",
             "rule":{"time_zone":"asia/tokyo","weekdays":[1,2,3,4,5,6,7],"first_minute":0,"last_minute":1439,"every_minutes":15},
             "instruction":"private local task","per_run_limit":"0","daily_limit":"0"})).expect("fixture: from value");
        Self {
            _state: state,
            _workspace: workspace,
            journal,
            access,
            request,
        }
    }
    fn grant(&mut self) -> Result<ConsentReceipt, EngineError> {
        self.journal
            .grant_summary_schedule("alice", &self.request, &self.access, "local-summary")
    }
    fn inputs(&self) -> i64 {
        self.journal
            .connection
            .query_row("SELECT count(*) FROM local_schedule_inputs", [], |r| {
                r.get(0)
            })
            .expect("fixture: query row")
    }
}
#[test]
fn exact_consent_replay_replacement_and_tombstone_never_restore_input_or_create_runs() {
    let mut f = Fixture::new();
    let first = f.grant().expect("fixture: grant");
    assert_eq!(first.expires_unix - first.authorized_unix, 30 * 86400);
    assert_eq!(first.state, "granted");
    assert_eq!(f.grant().expect("fixture: grant"), first);
    let page = f
        .journal
        .consent_forecast(
            "alice",
            &first.schedule_id,
            &first.grant_id,
            &f.access,
            "local-summary",
            3,
        )
        .expect("fixture: consent forecast");
    assert_eq!(page.upcoming.len(), 3);
    assert_eq!(page.time_zone, "Asia/Tokyo");
    assert!(
        !serde_json::to_string(&page)
            .expect("fixture: to string")
            .contains("private local task")
    );
    f.request.instruction = "other local task".into();
    assert!(f.grant().is_err());
    f.request.grant_id = uuid::Uuid::new_v4().to_string();
    assert!(f.grant().is_err());
    f.request.previous_grant_id = Some(first.grant_id.clone());
    let second = f.grant().expect("fixture: grant");
    assert_eq!(second.revision, 2);
    assert_eq!(f.inputs(), 1);
    assert!(f.journal.connection.query_row("SELECT EXISTS(SELECT 1 FROM local_schedule_inputs WHERE instruction='private local task')",[],|r|r.get::<_,bool>(0)).is_ok_and(|v|!v));
    let old = f
        .journal
        .withdraw_schedule_consent("alice", &first.schedule_id, &first.grant_id)
        .expect("fixture: withdraw schedule consent");
    assert!(!old.current);
    assert_eq!(old.state, "replaced");
    assert!(
        f.journal
            .schedule_consent("bob", &second.schedule_id, &second.grant_id)
            .is_err()
    );
    let stopped = f
        .journal
        .withdraw_schedule_consent("alice", &second.schedule_id, &second.grant_id)
        .expect("fixture: withdraw schedule consent");
    assert_eq!(stopped.state, "owner_withdrawn");
    assert_eq!(f.grant().expect("fixture: grant"), stopped);
    assert_eq!(f.inputs(), 0);
    assert!(
        f.journal
            .consent_forecast(
                "alice",
                &second.schedule_id,
                &second.grant_id,
                &f.access,
                "local-summary",
                3
            )
            .is_err()
    );
    let facts: (u32, u32) = f
        .journal
        .connection
        .query_row(
            "SELECT (SELECT count(*) FROM runs),(SELECT count(*) FROM operations)",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("fixture: query row");
    assert_eq!(facts, (0, 0));
}
#[test]
fn workspace_skill_model_and_expiry_are_live_authority_not_transferable_labels() {
    for reason in ["workspace_revoked", "skill_changed", "expired"] {
        let mut f = Fixture::new();
        let cp = f.grant().expect("fixture: grant");
        assert!(
            f.journal
                .consent_forecast(
                    "alice",
                    &cp.schedule_id,
                    &cp.grant_id,
                    &f.access,
                    "different-model",
                    1
                )
                .is_err()
        );
        match reason {
            "workspace_revoked" => {
                f.journal
                    .revoke_workspace(
                        "alice",
                        &f.request.workspace_id,
                        &f.request.workspace_revision,
                    )
                    .expect("fixture: revoke workspace");
            }
            "skill_changed" => {
                let rev = f
                    .journal
                    .set_skill_enabled(
                        "alice",
                        &f.request.template,
                        f.request.template_revision,
                        false,
                    )
                    .expect("fixture: set skill enabled");
                f.journal
                    .set_skill_enabled("alice", &f.request.template, rev, true)
                    .expect("fixture: set skill enabled");
            }
            _ => {
                f.journal
                    .connection
                    .execute("UPDATE local_schedule_clock SET seen=?", [cp.expires_unix])
                    .expect("fixture: execute");
            }
        }
        let status = f
            .journal
            .schedule_consent("alice", &cp.schedule_id, &cp.grant_id)
            .expect("fixture: schedule consent");
        assert_eq!(status.state, reason);
        assert_eq!(f.inputs(), 0);
        assert!(
            f.journal
                .consent_forecast(
                    "alice",
                    &cp.schedule_id,
                    &cp.grant_id,
                    &f.access,
                    "local-summary",
                    1
                )
                .is_err()
        );
    }
}
#[test]
fn twenty_active_consents_accept_a_replacement_but_refuse_new_authority_without_overallocation() {
    let mut f = Fixture::new();
    let first = f.grant().expect("fixture: grant");
    for _ in 1..20 {
        f.request.grant_id = uuid::Uuid::new_v4().to_string();
        f.request.schedule_id = uuid::Uuid::new_v4().to_string();
        f.grant().expect("fixture: grant");
    }
    f.request.grant_id = uuid::Uuid::new_v4().to_string();
    f.request.schedule_id = uuid::Uuid::new_v4().to_string();
    assert!(matches!(f.grant(), Err(EngineError::ScheduleCapacity)));
    assert_eq!(f.inputs(), 20);
    f.request.schedule_id = first.schedule_id;
    f.request.previous_grant_id = Some(first.grant_id);
    assert_eq!(f.grant().expect("fixture: grant").revision, 2);
    assert_eq!(f.inputs(), 20);
}
#[test]
fn unsupported_funding_duration_or_template_never_issue_a_consent() {
    let mut f = Fixture::new();
    f.request.ttl_days = 91;
    assert!(f.grant().is_err());
    f.request.ttl_days = 30;
    f.request.run_minutes = 61;
    assert!(f.grant().is_err());
    f.request.run_minutes = 10;
    f.request.per_run_limit = serde_json::from_str("\"1\"").expect("fixture: from str");
    assert!(f.grant().is_err());
    f.request.per_run_limit = serde_json::from_str("\"0\"").expect("fixture: from str");
    f.request.workspace_revision = "99".into();
    assert!(f.grant().is_err());
    f.request.workspace_revision = "1".into();
    f.request.template.digest = "0".repeat(64);
    assert!(f.grant().is_err());
    assert_eq!(f.inputs(), 0);
}

#[test]
fn corrupt_private_input_and_clock_rollback_do_not_reopen_or_regenerate_consent() {
    let mut f = Fixture::new();
    f.grant().expect("fixture: grant");
    assert!(
        f.journal
            .connection
            .execute("UPDATE local_schedule_clock SET seen=0", [])
            .is_err()
    );
    let db = f._state.path().join("journal.sqlite");
    drop(f.journal);
    let conn = Connection::open(&db).expect("fixture: open");
    let epoch: i64 = conn
        .query_row("SELECT epoch FROM runtime_host", [], |r| r.get(0))
        .expect("fixture: query row");
    let trigger: String = conn
        .query_row(
            "SELECT sql FROM sqlite_schema WHERE name='fixed_local_schedule_input'",
            [],
            |r| r.get(0),
        )
        .expect("fixture: query row");
    conn.execute_batch("DROP TRIGGER fixed_local_schedule_input; UPDATE local_schedule_inputs SET instruction='changed'").expect("fixture: execute batch");
    conn.execute_batch(&trigger)
        .expect("fixture: execute batch");
    drop(conn);
    assert!(matches!(
        Journal::open(&db),
        Err(JournalError::UnsupportedVersion)
    ));
    let conn = Connection::open(&db).expect("fixture: open");
    assert_eq!(
        conn.query_row("SELECT epoch FROM runtime_host", [], |r| r.get::<_, i64>(0))
            .expect("fixture: query row"),
        epoch
    );
}

#[test]
fn failed_replacement_restores_the_previous_private_input_and_validates_the_wire_contract() {
    let mut f = Fixture::new();
    let first = f.grant().expect("fixture: grant");
    let schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../server/contracts/json-schema/local-schedule-consent.v1.json"
    ))
    .expect("fixture: from str");
    for (name, wire) in [
        (
            "SummaryConsent",
            serde_json::to_value(&f.request).expect("fixture: to value"),
        ),
        (
            "ConsentReceipt",
            serde_json::to_value(&first).expect("fixture: to value"),
        ),
    ] {
        let mut check = schema.clone();
        check["$ref"] = format!("#/$defs/{name}").into();
        assert!(
            jsonschema::validator_for(&check)
                .expect("fixture: validator for")
                .is_valid(&wire)
        );
    }
    f.request.previous_grant_id = Some(first.grant_id.clone());
    f.request.grant_id = uuid::Uuid::new_v4().to_string();
    f.request.instruction = "new private input".into();
    f.journal.connection.execute_batch("CREATE TRIGGER fixture_abort_input BEFORE INSERT ON local_schedule_inputs BEGIN SELECT RAISE(ABORT,'test interruption'); END;").expect("fixture: execute batch");
    assert!(f.grant().is_err());
    assert_eq!(
        f.journal
            .schedule_consent("alice", &first.schedule_id, &first.grant_id)
            .expect("fixture: schedule consent"),
        first
    );
    assert_eq!(
        f.journal
            .connection
            .query_row("SELECT instruction FROM local_schedule_inputs", [], |r| {
                r.get::<_, String>(0)
            })
            .expect("fixture: query row"),
        "private local task"
    );
    f.journal
        .connection
        .execute_batch("DROP TRIGGER fixture_abort_input")
        .expect("fixture: execute batch");
    assert_eq!(f.grant().expect("fixture: grant").revision, 2);
    assert_eq!(f.inputs(), 1);
}

mod dispatch;
