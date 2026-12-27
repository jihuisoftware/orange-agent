//! Identifies the one additional text-only GGUF reviewed for personal
//! sandbox orders. A model tag alone never selects a meter or a Worker.
pub const VERSION: &str = "qwen35-9b-q4km-text-v1";
pub const SHA256: &str = "02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d";
pub const BYTES: u64 = 5_629_109_120;
pub const CONTEXT: u32 = 4096;
pub const MINIMUM_FREE_MIB: u32 = 10_500;

pub fn matches(version: &str, sha: &str, context: u32) -> bool {
    version == VERSION && sha == SHA256 && context == CONTEXT
}

/// This version fixes the template policy on both sides of the meter.
/// Any future change to that policy requires a different version.
pub fn valid_profile(version: &str, sha: &str, bytes: u64, context: u32) -> bool {
    version != VERSION || (matches(version, sha, context) && bytes == BYTES)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn market_profile_cannot_alias_another_file_or_context() {
        assert!(valid_profile(VERSION, SHA256, BYTES, CONTEXT));
        assert!(!valid_profile(VERSION, SHA256, BYTES - 1, CONTEXT));
        assert!(!valid_profile(VERSION, &"0".repeat(64), BYTES, CONTEXT));
        assert!(!valid_profile(VERSION, SHA256, BYTES, CONTEXT * 2));
        assert!(!matches("orange-private-qwen35-9b", SHA256, CONTEXT));
    }
}
