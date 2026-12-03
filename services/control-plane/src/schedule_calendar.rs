//! Enumerate wall-clock slots from the bundled database, independent of the OS zone and clock.
use jiff::{
    Timestamp,
    tz::{AmbiguousOffset, TimeZone},
};
use orange_protocol::schedule_calendar::{
    CalendarPreview, CalendarRule, CalendarSlot, PreviewCalendar, PreviewEffect,
};

#[derive(Debug, thiserror::Error)]
#[error("invalid calendar preview")]
pub struct InvalidCalendar;

fn instant(raw: &str) -> Result<Timestamp, InvalidCalendar> {
    let stamp: Timestamp = raw.parse().map_err(|_| InvalidCalendar)?;
    if raw.len() != 20 || !raw.ends_with('Z') || stamp.to_string() != raw {
        return Err(InvalidCalendar);
    }
    Ok(stamp)
}

/// Calendar-trigger identity uses canonical UTC. Revisions and local labels affect the preview, never its identity.
pub(crate) fn occurrence_id(
    owner: &str,
    schedule: &str,
    scheduled_utc: &str,
) -> Result<String, InvalidCalendar> {
    let id = uuid::Uuid::parse_str(schedule).map_err(|_| InvalidCalendar)?;
    if !orange_protocol::valid_id(owner)
        || id.get_version_num() != 4
        || id.get_variant() != uuid::Variant::RFC4122
        || id.to_string() != schedule
    {
        return Err(InvalidCalendar);
    }
    instant(scheduled_utc)?;
    orange_protocol::request_digest(
        "schedule.calendar-occurrence.v1",
        &(owner, schedule, scheduled_utc),
    )
    .map_err(|_| InvalidCalendar)
}

fn weekdays(rule: &CalendarRule) -> Result<[bool; 7], InvalidCalendar> {
    if rule.weekdays.is_empty()
        || rule.weekdays.len() > 7
        || rule.first_minute > rule.last_minute
        || rule.last_minute >= 1440
        || !(15..=1440).contains(&rule.every_minutes)
    {
        return Err(InvalidCalendar);
    }
    let mut days = [false; 7];
    for &day in &rule.weekdays {
        if !(1..=7).contains(&day) || std::mem::replace(&mut days[usize::from(day - 1)], true) {
            return Err(InvalidCalendar);
        }
    }
    let span = rule.last_minute - rule.first_minute;
    let occupied = span / rule.every_minutes * rule.every_minutes;
    if 1440 - occupied < 15 && (0..7).any(|i| days[i] && days[(i + 1) % 7]) {
        return Err(InvalidCalendar);
    }
    Ok(days)
}

fn resolve_rule(
    rule: &CalendarRule,
) -> Result<([bool; 7], &'static str, TimeZone), InvalidCalendar> {
    let days = weekdays(rule)?;
    if rule.time_zone.is_empty() || rule.time_zone.len() > 128 {
        return Err(InvalidCalendar);
    }
    let (name, bytes) = jiff_tzdb::get(&rule.time_zone).ok_or(InvalidCalendar)?;
    let zone = TimeZone::tzif(name, bytes).map_err(|_| InvalidCalendar)?;
    Ok((days, name, zone))
}
pub(crate) fn validate_rule(rule: &CalendarRule) -> Result<(), InvalidCalendar> {
    resolve_rule(rule).map(|_| ())
}

pub fn preview(req: &PreviewCalendar) -> Result<CalendarPreview, InvalidCalendar> {
    let rule = &req.rule;
    if !(1..=16).contains(&req.limit) {
        return Err(InvalidCalendar);
    }
    let (days, name, zone) = resolve_rule(rule)?;
    let as_of = instant(&req.as_of_utc)?;
    let prior = req
        .processed_through_utc
        .as_deref()
        .map(instant)
        .transpose()?;
    let horizon = prior.map_or(as_of, |p| p.max(as_of));
    let mut day = horizon.to_zoned(zone.clone()).date();
    // Look back only far enough for the one-hour catch-up and actual spacing across an offset change.
    for _ in 0..2 {
        day = day.yesterday().map_err(|_| InvalidCalendar)?;
    }
    let mut result = CalendarPreview {
        time_zone: name.to_owned(),
        tzdb_version: jiff_tzdb::VERSION.ok_or(InvalidCalendar)?.to_owned(),
        catch_up: None,
        upcoming: Vec::with_capacity(usize::from(req.limit)),
    };
    let mut last = None;
    // Sixteen weekly slots plus a skipped civil day fit in this bounded scan.
    for _ in 0..128 {
        if days[(day.weekday().to_monday_one_offset() - 1) as usize] {
            for minute in
                (rule.first_minute..=rule.last_minute).step_by(usize::from(rule.every_minutes))
            {
                let local = day.at((minute / 60) as i8, (minute % 60) as i8, 0, 0);
                let wall = zone.to_ambiguous_zoned(local);
                let fold = match wall.offset() {
                    AmbiguousOffset::Gap { .. } => continue,
                    AmbiguousOffset::Fold { .. } => true,
                    AmbiguousOffset::Unambiguous { .. } => false,
                };
                let resolved = wall.earlier().map_err(|_| InvalidCalendar)?;
                let stamp = resolved.timestamp();
                let seconds = stamp.as_second();
                if last.is_some_and(|previous| seconds - previous < 900) {
                    continue;
                }
                last = Some(seconds);
                let upcoming = stamp > horizon;
                let catch_up = req.effect == PreviewEffect::ReadOnly
                    && prior.is_some_and(|p| p < stamp)
                    && stamp <= as_of
                    && as_of.as_second() - seconds <= 3600;
                if !upcoming && !catch_up {
                    continue;
                }
                let slot = CalendarSlot {
                    scheduled_utc: stamp.to_string(),
                    local_time: local.to_string(),
                    utc_offset_seconds: resolved.offset().seconds(),
                    first_of_fold: fold,
                };
                if upcoming {
                    result.upcoming.push(slot);
                    if result.upcoming.len() == usize::from(req.limit) {
                        return Ok(result);
                    }
                } else {
                    result.catch_up = Some(slot);
                }
            }
        }
        day = day.tomorrow().map_err(|_| InvalidCalendar)?;
    }
    Err(InvalidCalendar)
}

#[cfg(test)]
mod tests {
    use super::*;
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
            .unwrap()
            .upcoming[0]
            .scheduled_utc
            .clone();
        assert_eq!(stamp, "2025-11-02T05:30:00Z");
        let id = occurrence_id("owner-a", schedule, &stamp).unwrap();
        assert_eq!(
            id,
            "bf7293efc0f1e89bdb6797e0640b85fd2643a4eb047ae77bc4327a27ee65482d"
        );
        assert_ne!(occurrence_id("owner-b", schedule, &stamp).unwrap(), id);
        assert_ne!(
            occurrence_id("owner-a", "00000000-0000-4000-8000-000000000002", &stamp).unwrap(),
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
