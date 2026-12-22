use stringmetrics::{LevWeights,tokenizers};
#[test]
fn non_ascii() {
    assert_eq!(stringmetrics::levenshtein("", "橙"), 1);
    assert_eq!(stringmetrics::levenshtein("🙂", "a"), 1);
}
#[test]
fn bounded() {
    assert_eq!(stringmetrics::levenshtein_limit("橙", "", 4), 1);
}
#[test]
fn possible() {
    assert_eq!(stringmetrics::try_levenshtein("本", "", 2), Some(1));
}
#[test]
fn weighted() {
    assert_eq!(stringmetrics::levenshtein_weight("文", "", 30, &LevWeights::new(2,3,4)), 3);
}
#[test]
fn weighted_bounded() {
    assert_eq!(stringmetrics::try_levenshtein_weight("", "語", 8, &LevWeights::new(2,3,4)), Some(2));
}
#[test]
fn wrapped_words() {
    assert_eq!(tokenizers::split_whitespace_remove_punc("(-orange-) ['字'] t-shirt! can't !'-").collect::<Vec<_>>(), ["orange", "字", "t-shirt", "can't"]);
}
