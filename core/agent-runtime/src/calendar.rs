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
pub fn occurrence_id(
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
pub fn validate_rule(rule: &CalendarRule) -> Result<(), InvalidCalendar> {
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

/// Project future identifiers from a calendar and namespace. This function has no access to grants or stored schedules.
pub fn forecast(
    request: orange_protocol::schedule_drafts::ForecastCalendar,
) -> Result<orange_protocol::schedule_drafts::ForecastSlots, InvalidCalendar> {
    use orange_protocol::schedule_drafts::{ForecastOccurrence, ForecastSlots};
    let preview = preview(&PreviewCalendar {
        rule: request.rule,
        as_of_utc: request.as_of_utc.clone(),
        processed_through_utc: None,
        effect: PreviewEffect::ReadOnly,
        limit: request.limit,
    })?;
    let mut upcoming = Vec::with_capacity(preview.upcoming.len());
    for slot in preview.upcoming {
        let id = occurrence_id(&request.owner_id, &request.schedule_id, &slot.scheduled_utc)?;
        upcoming.push(ForecastOccurrence {
            occurrence_id: id,
            slot,
        });
    }
    Ok(ForecastSlots {
        owner_id: request.owner_id,
        schedule_id: request.schedule_id,
        as_of_utc: request.as_of_utc,
        time_zone: preview.time_zone,
        tzdb_version: preview.tzdb_version,
        upcoming,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use orange_protocol::schedule_drafts::ForecastCalendar;

    #[test]
    fn pinned_local_calendar_matches_reviewed_transition_and_catchup_vectors() {
        let fixtures: serde_json::Value = serde_json::from_str(include_str!(
            "../../../server/contracts/fixtures/calendar-interop.v1.json"
        ))
        .expect("fixture: from str");
        for case in fixtures["cases"].as_array().expect("fixture: as array") {
            let input: PreviewCalendar =
                serde_json::from_value(case["preview"].clone()).expect("fixture: from value");
            let result = preview(&input).expect("fixture: preview");
            assert_eq!(result.tzdb_version, fixtures["tzdb_version"]);
            assert_eq!(result.time_zone, case["expected_zone"]);
            assert_eq!(
                serde_json::to_value(&result.upcoming[0]).expect("fixture: to value"),
                case["first"]
            );
            assert_eq!(
                serde_json::to_value(result.catch_up.map(|x| x.scheduled_utc))
                    .expect("fixture: to value"),
                case["catch_up_utc"]
            );
        }
    }
    #[test]
    fn local_coordinates_require_a_valid_namespace_and_never_convey_a_run_handle() {
        let schema: serde_json::Value = serde_json::from_str(include_str!(
            "../../../server/contracts/json-schema/local-calendar.v1.json"
        ))
        .expect("fixture: from str");
        let mut result_schema = schema.clone();
        result_schema["$ref"] = "#/$defs/ForecastSlots".into();
        let validator = jsonschema::validator_for(&result_schema).expect("fixture: validator for");
        let input = serde_json::json!({"owner_id":"owner-a","schedule_id":"00000000-0000-4000-8000-000000000001",
            "rule":{"time_zone":"america/new_york","weekdays":[1,2,3,4,5,6,7],"first_minute":90,"last_minute":90,"every_minutes":15},
            "as_of_utc":"2025-11-02T05:00:00Z","limit":2});
        let result = forecast(serde_json::from_value(input.clone()).expect("fixture: from value"))
            .expect("fixture: forecast");
        assert_eq!(
            result.upcoming[0].occurrence_id,
            "bf7293efc0f1e89bdb6797e0640b85fd2643a4eb047ae77bc4327a27ee65482d"
        );
        let mut wire = serde_json::to_value(result).expect("fixture: to value");
        assert!(validator.is_valid(&wire));
        wire["run_id"] = "not-issued".into();
        assert!(!validator.is_valid(&wire));
        let mut invalid: ForecastCalendar =
            serde_json::from_value(input).expect("fixture: from value");
        invalid.schedule_id = "not-a-uuid".into();
        assert!(forecast(invalid).is_err());
    }
}
