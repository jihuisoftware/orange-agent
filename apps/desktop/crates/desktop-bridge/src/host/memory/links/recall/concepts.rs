pub(super) use orange_agent_runtime::workspace::knowledge::concepts::Query;

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bilingual_meaning_and_focus_use_only_real_source_bytes() {
        use std::collections::BTreeSet;
        let query = Query::new("显存不足时如何回退");
        assert!(query.score("rollback to reduce vram") > query.score("vram"));
        assert_eq!(query.score("use a spreadsheet"), 0);
        assert_eq!(Query::new("repair").score("pairing"), 0);
        assert_eq!(Query::new("gpu").score("notgpu"), 0);
        assert_eq!(Query::new("unlisted").score("unlisted"), 0);
        let source = format!("{}Roll back now", "说明".repeat(90));
        let terms = query.anchors(&BTreeSet::new(), &source);
        let (offset, fragment) = super::super::window(&source, &terms, 120);
        assert!(fragment.contains("Roll back"));
        assert_eq!(&source[offset..offset + fragment.len()], fragment);
    }
}
