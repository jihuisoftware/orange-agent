fn cap_minutes(minutes: u64) -> u16 {
    minutes as u16
}

fn main() {
    let input = std::env::args().nth(1).unwrap_or_default();
    match query::minutes(&input) {
        Some(minutes) => println!("{}", cap_minutes(minutes)),
        None => std::process::exit(2),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn boundary() {
        assert_eq!(cap_minutes(65_536), u16::MAX);
        assert_eq!(cap_minutes(65_535), 65_535);
    }
}
