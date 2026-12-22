use demo::{needs_review, normalize_label};

#[test]
fn clean_label() {
    assert_eq!(normalize_label("  ALPHA-9 "), "alpha-9");
    assert_eq!(normalize_label(" MiX Case "), "mix case");
    assert_eq!(normalize_label("服务 A "), "服务 a");
}
#[test]
fn missing_label() {
    assert!(needs_review("  "));
    assert!(needs_review("\t"));
    assert!(needs_review(""));
}
#[test]
fn existing_label() {
    assert!(!needs_review(" backup "));
    assert_eq!(normalize_label("existing"), "existing");
}
