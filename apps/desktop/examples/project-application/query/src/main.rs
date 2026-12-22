fn main() {
    println!("{:?}", query::minutes("minutes=10"));
}

#[test]
fn parses_zero() {
    assert_eq!(query::minutes("minutes=0"), Some(0));
}
