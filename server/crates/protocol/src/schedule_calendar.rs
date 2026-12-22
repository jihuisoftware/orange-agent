//! Civil-time schedule preview. Dates in the wire response are resolved against a named IANA release.
use serde::{Deserialize, Serialize};

fn default_zone() -> String {
    "Asia/Shanghai".to_owned()
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CalendarRule {
    #[serde(default = "default_zone")]
    pub time_zone: String,
    /// ISO weekdays: Monday is 1, Sunday is 7.
    pub weekdays: Vec<u8>,
    /// Inclusive local window, in whole minutes from midnight.
    pub first_minute: u16,
    pub last_minute: u16,
    pub every_minutes: u16,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PreviewEffect {
    ReadOnly,
    MayWrite,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PreviewCalendar {
    pub rule: CalendarRule,
    pub as_of_utc: String,
    pub processed_through_utc: Option<String>,
    pub effect: PreviewEffect,
    pub limit: u8,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CalendarSlot {
    pub scheduled_utc: String,
    pub local_time: String,
    pub utc_offset_seconds: i32,
    pub first_of_fold: bool,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CalendarPreview {
    pub time_zone: String,
    pub tzdb_version: String,
    pub catch_up: Option<CalendarSlot>,
    pub upcoming: Vec<CalendarSlot>,
}
