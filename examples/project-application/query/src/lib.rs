pub fn minutes(input: &str) -> Option<u64> {
    let mut values = form_urlencoded::parse(input.as_bytes())
        .filter_map(|(key, value)| (key == "minutes").then_some(value));
    let first = values.next()?;
    if values.next().is_some() {
        return None;
    }
    first.parse().ok()
}

#[cfg(test)]
mod tests {
    #[test]
    fn boundary() {
        assert_eq!(super::minutes("minutes=12&minutes=55"), None);
    }
}
