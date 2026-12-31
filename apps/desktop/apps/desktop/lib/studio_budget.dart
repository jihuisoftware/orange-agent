/// Conservative UTF-8 allowance. Rust still checks the actual request.
/// The studio journal and the personal device wire both cap input at 3000.
abstract final class StudioBudget {
  static const wireLimit = 3000;
  static const limits = [64, 128, 256, 512, 1024, 2048, 4096, 8192];

  static const httpsLimits = [
    ...limits,
    16384,
    32768,
    65536,
    98304,
    131072,
    262144,
    393216,
  ];
  static List<int> httpsChoices(int cap) =>
      {...httpsLimits.where((n) => n <= cap), cap}.toList();

  // An advertised ceiling is not a sensible spend target for every turn.
  static int automaticHttps(int cap) {
    if (cap >= 131072) return 16384;
    if (cap >= 16384) return 8192;
    return cap.clamp(64, 4096);
  }

  static int privateContext(int limit) => switch (limit) {
    <= 512 => 4096,
    <= 2048 => 6144,
    <= 4096 => 8192,
    _ => 12288,
  };
  static const maxTurns = 8;
  static const pairedContext = 4096;
  // chat::request reserves 256 and frames both system and user messages.
  // Allow 128 for the default system text. Each history pair adds 64
  // separately, so this reserve is independent of the number of turns.
  static const overhead = 256 + 2 * 32 + 128;

  static int input(int? context, int output) {
    if (!limits.contains(output)) return 0;
    if (context == null) return wireLimit;
    return (context - overhead - output).clamp(0, wireLimit);
  }
}
