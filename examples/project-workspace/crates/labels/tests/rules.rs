use labels::normalize_label;
#[test]
fn behavior() {
    assert_eq!(normalize_label(" ABC "), "abc");
    assert_eq!(normalize_label("服务 A "), "服务 a");
}
#[test]
fn boundary() {
    assert_eq!(itoa::Buffer::new().format(17), "17");
}
