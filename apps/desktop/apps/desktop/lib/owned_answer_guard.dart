import 'dart:async';

import 'src/rust/api/owned_node.dart' show OwnedTask;

/// Keeps an answer visible only while the original read authority is live.
/// The callback can only read the same receipt. No submission or failover.
class OwnedAnswerGuard {
  OwnedAnswerGuard({required this.read, required this.onHidden});

  final Future<OwnedTask> Function(String peer, String id) read;
  final void Function(String reason) onHidden;
  final _pending = <(String, String), Future<bool>>{};
  OwnedTask? _shown;
  OwnedTask? get value => _shown;
  Timer? _expiry, _next, _timeout;
  int _generation = 0;

  static const notice = '显示期间每 5 秒向原设备复核，最多两分钟。断线或授权变化时收起回答。';
  static const changed = '无法确认原回答或访问权限，已收起内容。';
  static const elapsed = '显示时间已到，已收起回答。';

  void clear() {
    _generation++;
    _shown = null;
    _expiry?.cancel();
    _next?.cancel();
    _timeout?.cancel();
  }

  // Receipt reads increment the native revision. A manual action waits for
  // the original read to settle, then the caller rechecks its UI session.
  Future<bool> settle(OwnedTask row) =>
      _pending[(row.peer, row.id)]?.timeout(
        const Duration(seconds: 5),
        onTimeout: () => false,
      ) ??
      Future.value(true);

  void show(OwnedTask receipt, {Future<bool> Function()? allowed}) {
    clear();
    final until = int.tryParse(receipt.expiresUnix ?? '');
    final now = DateTime.now().millisecondsSinceEpoch;
    if (receipt.phase != 'completed' ||
        receipt.result?.trim().isNotEmpty != true ||
        until == null ||
        until <= now ~/ 1000 ||
        until > 8640000000000) {
      throw const FormatException('Invalid or expired answer');
    }
    _shown = receipt;
    final generation = _generation;
    final remaining = (until * 1000 - now).clamp(0, 120000);
    _expiry = Timer(
      Duration(milliseconds: remaining),
      () => _hide(generation, elapsed),
    );
    _schedule(generation, allowed);
  }

  void _hide(int generation, String reason) {
    if (generation != _generation) return;
    clear();
    onHidden(reason);
  }

  void _schedule(int generation, Future<bool> Function()? allowed) {
    _next = Timer(const Duration(seconds: 5), () async {
      if (generation != _generation || _shown == null) return;
      final key = (_shown!.peer, _shown!.id);
      final check = _pending.putIfAbsent(
        key,
        () => _verify(generation, key, allowed),
      );
      _timeout = Timer(
        const Duration(seconds: 5),
        () => _hide(generation, changed),
      );
      final valid = await check;
      if (identical(_pending[key], check)) _pending.remove(key);
      if (generation != _generation) return;
      _timeout?.cancel();
      if (!valid) {
        _hide(generation, changed);
        return;
      }
      _schedule(generation, allowed);
    });
  }

  Future<bool> _verify(
    int generation,
    (String, String) key,
    Future<bool> Function()? allowed,
  ) async {
    try {
      if (allowed != null && !await allowed()) return false;
      if (generation != _generation) return false;
      final previous = _shown;
      final current = await read(key.$1, key.$2);
      if (allowed != null && !await allowed()) return false;
      return previous != null && previous == current;
    } catch (_) {
      return false;
    }
  }
}
