//! The User API and offline local host evaluate the identical bundled calendar implementation.
pub(crate) use orange_agent_runtime::calendar::{forecast, preview, validate_rule};

#[cfg(test)]
mod tests {
    use super::*;
    use orange_agent_runtime::calendar::occurrence_id;
    use orange_protocol::schedule_calendar::{CalendarRule, PreviewCalendar, PreviewEffect};
    fn request(zone: &str, minute: u16, now: &str) -> PreviewCalendar {
        PreviewCalendar {
            rule: CalendarRule {
                time_zone: zone.into(),
                weekdays: (1..=7).collect(),
                first_minute: minute,
                last_minute: minute,
                every_minutes: 15,
            },
            as_of_utc: now.into(),
            processed_through_utc: None,
            effect: PreviewEffect::ReadOnly,
            limit: 2,
        }
    }
    #[test]
    fn equivalent_utc_slot_has_one_owner_bound_identity() {
        let schedule = "00000000-0000-4000-8000-000000000001";
        let stamp = preview(&request("America/New_York", 90, "2025-11-02T05:00:00Z"))
            .expect("New York fallback fixture is valid")
            .upcoming[0]
            .scheduled_utc
            .clone();
        assert_eq!(stamp, "2025-11-02T05:30:00Z");
        let id =
            occurrence_id("owner-a", schedule, &stamp).expect("first owner occurrence is valid");
        assert_eq!(
            id,
            "bf7293efc0f1e89bdb6797e0640b85fd2643a4eb047ae77bc4327a27ee65482d"
        );
        assert_ne!(
            occurrence_id("owner-b", schedule, &stamp).expect("second owner occurrence is valid"),
            id
        );
        assert_ne!(
            occurrence_id("owner-a", "00000000-0000-4000-8000-000000000002", &stamp)
                .expect("canonical UTC occurrence is valid"),
            id
        );
        assert!(occurrence_id("owner-a", schedule, "2025-11-02T01:30:00-04:00").is_err());
    }
    #[test]
    fn gaps_are_skipped_and_fold_uses_only_earliest_instant() {
        let spring =
            preview(&request("America/New_York", 150, "2025-03-08T08:00:00Z")).expect("calendar");
        assert_eq!(spring.upcoming[0].scheduled_utc, "2025-03-10T06:30:00Z");
        let mut r = request("America/New_York", 90, "2025-11-02T05:00:00Z");
        let fall = preview(&r).expect("fall");
        assert_eq!(fall.upcoming[0].scheduled_utc, "2025-11-02T05:30:00Z");
        assert!(fall.upcoming[0].first_of_fold);
        r.as_of_utc = fall.upcoming[0].scheduled_utc.clone();
        assert_eq!(
            preview(&r).expect("next page").upcoming[0],
            fall.upcoming[1]
        );
        assert_eq!(fall.upcoming[1].scheduled_utc, "2025-11-03T06:30:00Z");
        let half = preview(&request("Australia/Lord_Howe", 135, "2025-10-04T00:00:00Z"))
            .expect("half-hour gap");
        assert_eq!(half.upcoming[0].local_time, "2025-10-06T02:15:00");
    }
    #[test]
    fn catch_up_only_latest_read_and_never_roll_back_claimed_cursor() {
        let mut r = request("Asia/Shanghai", 0, "2025-02-01T00:38:00Z");
        r.rule.last_minute = 1439;
        r.processed_through_utc = Some("2020-01-01T00:00:00Z".into());
        assert_eq!(
            preview(&r)
                .expect("recent")
                .catch_up
                .expect("one")
                .scheduled_utc,
            "2025-02-01T00:30:00Z"
        );
        r.effect = PreviewEffect::MayWrite;
        assert!(preview(&r).expect("writes").catch_up.is_none());
        r.processed_through_utc = Some("2025-02-01T01:00:00Z".into());
        r.effect = PreviewEffect::ReadOnly;
        let following = preview(&r).expect("backward clock");
        assert!(following.catch_up.is_none());
        assert_eq!(following.upcoming[0].scheduled_utc, "2025-02-01T01:15:00Z");
        r.rule.first_minute = 480;
        r.rule.last_minute = 480;
        r.as_of_utc = "2025-02-01T01:00:00Z".into();
        r.processed_through_utc = Some("2020-01-01T00:00:00Z".into());
        assert!(preview(&r).expect("boundary").catch_up.is_some());
        r.as_of_utc = "2025-02-01T01:00:01Z".into();
        assert!(preview(&r).expect("too late").catch_up.is_none());
    }
    #[test]
    fn bounded_rules_and_dates_are_checked() {
        let mut r = request("UTC", 0, "2025-02-01T00:00:00Z");
        r.rule.last_minute = 1439;
        r.rule.every_minutes = 17;
        assert!(preview(&r).is_err(), "less than 15 minutes across midnight");
        r.rule.weekdays = vec![1];
        r.limit = 16;
        assert_eq!(preview(&r).expect("nonadjacent days").upcoming.len(), 16);
        r.rule.weekdays = vec![1, 1];
        assert!(preview(&r).is_err());
        r.rule.weekdays = vec![1];
        r.rule.time_zone = "../localtime".into();
        assert!(preview(&r).is_err());
        r.rule.time_zone = "UTC".into();
        r.as_of_utc = "2025-02-01T00:00:00-05:00".into();
        assert!(preview(&r).is_err());
    }
}
