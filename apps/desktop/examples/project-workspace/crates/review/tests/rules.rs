use review::needs_review;
#[test]
fn behavior() {
    assert!(needs_review("  "));
    assert!(needs_review("\t"));
}
#[test]
fn boundary() {
    assert!(!needs_review(" backup "));
    assert_eq!(labels::normalize_label("plain"), "plain");
}
