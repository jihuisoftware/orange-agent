// A foreground-only plan for a single already opened public page. No
// credentials, browser history, delivery permissions or timer survive closing.
import 'reader.dart';

final class PageWatch {
  PageWatch({
    required this.source,
    required this.minutes,
    required this.maximum,
    required this.keyword,
    required this.start,
  }) {
    final url = source.url;
    if (url == null ||
        !permittedPage(url) ||
        !const {5, 15}.contains(minutes) ||
        !const {1, 3}.contains(maximum) ||
        !safeKeyword(keyword) ||
        (maximum == 1 && keyword.isNotEmpty)) {
      throw const FormatException('请核对公开网址和复查条件。');
    }
  }
  static bool safeKeyword(String keyword) =>
      keyword.length <= 120 &&
      !keyword.contains(
        RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029\u202a-\u202e\u2066-\u2069]'),
      );
  final ReadingPage source;
  final DateTime start;
  final int minutes, maximum;
  final String keyword;
  final _elapsed = Stopwatch()..start();
  int _count = 0;
  bool _stopped = false;
  bool _running = false;

  int get count => _count;
  bool get running => _running;
  Duration get _offset => Duration(minutes: minutes * (_count + 1));
  DateTime get due => start.add(_offset);
  String get label => due.toLocal().toIso8601String().substring(11, 16);
  String get condition => keyword.isEmpty ? '任意正文增减' : '含「$keyword」的段落增减';

  bool begin(DateTime now) {
    const grace = Duration(seconds: 30);
    if (_stopped ||
        _running ||
        _count >= maximum ||
        now.isBefore(due) ||
        now.difference(due) > grace ||
        _elapsed.elapsed > _offset + grace) {
      stop();
      return false;
    }
    // Spend this slot before opening the connection. Failure ends the plan.
    _running = true;
    ++_count;
    return true;
  }

  bool finish(PageComparison diff) {
    if (_stopped ||
        !_running ||
        !identical(source, diff.source) ||
        diff.keyword != keyword) {
      throw const FormatException('复查条件失效。');
    }
    _running = false;
    if (_count >= maximum || diff.hit) stop();
    return !_stopped;
  }

  void stop() {
    _elapsed.stop();
    _stopped = true;
    _running = false;
  }
}

final class PageComparison {
  PageComparison(this.source, this.latest, this.keyword)
    : delta = ReadingDelta(source, latest);
  final ReadingPage source, latest;
  final ReadingDelta delta;
  final String keyword;
  late final _needle = keyword.toLowerCase();
  bool _matches(String text) => text.toLowerCase().contains(_needle);
  late final additions = delta.added
      .map((i) => latest.blocks[i])
      .where(_matches)
      .toList(growable: false);
  late final removals = delta.removed.where(_matches).toList(growable: false);
  bool get hit => additions.isNotEmpty || removals.isNotEmpty;
}
