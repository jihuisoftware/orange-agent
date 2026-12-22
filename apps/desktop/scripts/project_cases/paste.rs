use std::time::{Duration,UNIX_EPOCH};

#[test]
fn pasted_timestamp() {
    assert_eq!(humantime::parse_rfc3339_weak(" 1970-01-01 00:00:01\n"), Ok(UNIX_EPOCH + Duration::from_secs(1)));
    assert_eq!(humantime::parse_rfc3339_weak("\u{3000}1970-01-01T00:00:00Z\t"), Ok(UNIX_EPOCH));
}
#[test]
fn pasted_zero() {
    assert_eq!(humantime::parse_duration("\t0 \n"), Ok(Duration::ZERO));
    assert_eq!(humantime::parse_duration("\u{3000}0"), Ok(Duration::ZERO));
}
#[test]
fn strict_wire_format() {
    assert!(humantime::parse_rfc3339(" 1970-01-01T00:00:00Z").is_err());
    assert!(humantime::parse_rfc3339("1970-01-01T00:00:00Z\n").is_err());
}
#[test]
fn byte_offsets() {
    let raw = "  12wrong";
    let err = humantime::parse_duration(raw).unwrap_err();
    match err {
        humantime::DurationError::UnknownUnit { start, end, .. } => assert_eq!(&raw[start..end], "wrong"),
        _ => panic!("expected unknown unit"),
    }
    assert!(humantime::parse_duration(" 1 ").is_err());
}
