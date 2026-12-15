use demo::{labels::normalize, word_count};

#[test]
fn normalized() {
    assert_eq!(normalize("  OrAnGe "), "orange");
    assert_eq!(normalize("  "), "");
}

#[test]
fn repeated_spaces() {
    assert_eq!(word_count(" alpha  beta "), 2);
    assert_eq!(word_count(""), 0);
}

#[test]
fn unicode() {
    assert_eq!(normalize("  ÄPFEL "), "äpfel");
    assert_eq!(word_count("莓\u{3000}橙"), 2);
}
