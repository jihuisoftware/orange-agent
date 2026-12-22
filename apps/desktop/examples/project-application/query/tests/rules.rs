#[test]
fn query_value() {
    assert_eq!(query::minutes("x=7&minutes=%31%32"), Some(12));
    assert_eq!(query::minutes("minutes=-1"), None);
}
