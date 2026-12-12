use serde::{Deserialize, Deserializer, de::Error};

pub(crate) fn valid_id(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"_.:-".contains(&c))
}
fn decimal(s: &str) -> bool {
    s == "0"
        || (!s.is_empty()
            && s.len() <= 19
            && !s.starts_with('0')
            && s.bytes().all(|c| c.is_ascii_digit()))
}
fn check<E: Error>(s: String, accept: impl FnOnce(&str) -> bool) -> Result<String, E> {
    if accept(&s) {
        Ok(s)
    } else {
        Err(E::custom("value outside account wire contract"))
    }
}
pub(super) fn id<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    check(String::deserialize(d)?, valid_id)
}
pub(super) fn money<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    check(String::deserialize(d)?, |s| {
        decimal(s) && s.parse::<i64>().is_ok()
    })
}
pub(super) fn count<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    check(String::deserialize(d)?, decimal)
}
pub(super) fn timestamp<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    check(String::deserialize(d)?, |s| {
        decimal(s) && s.parse::<i64>().is_ok()
    })
}
pub(super) fn income_state<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    check(String::deserialize(d)?, |s| {
        matches!(s, "pending" | "review" | "available")
    })
}
pub(super) fn status<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    check(String::deserialize(d)?, |s| {
        matches!(s, "active" | "closing" | "closed")
    })
}
pub(super) fn optional_id<'de, D: Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    Option::<String>::deserialize(d)?
        .map(|s| check(s, valid_id))
        .transpose()
}
pub(super) fn optional_reason<'de, D: Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    Option::<String>::deserialize(d)?
        .map(|s| check(s, |v| v == "cancelled"))
        .transpose()
}

pub(crate) fn valid_token(token: &str) -> bool {
    let mut parts = token.split('.');
    let (Some("oa1" | "oe1"), Some(id), Some(secret), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return false;
    };
    let hex = |c: u8| c.is_ascii_digit() || (b'a'..=b'f').contains(&c);
    let bytes = id.as_bytes();
    bytes.len() == 36
        && bytes[14] == b'4'
        && b"89ab".contains(&bytes[19])
        && bytes.iter().enumerate().all(|(i, &c)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                c == b'-'
            } else {
                hex(c)
            }
        })
        && secret.len() == 64
        && secret.bytes().all(hex)
}
