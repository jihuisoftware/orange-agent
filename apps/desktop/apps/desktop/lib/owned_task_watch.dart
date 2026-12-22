import 'dart:async';

import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/owned_node.dart' show OwnedTask;

/// Holds no access key or question. The only I/O capability is a receipt lookup.
class OwnedTaskWatch {
  OwnedTaskWatch({
    required this.read,
    required this.onReceipt,
    required this.onError,
  });
  final Future<OwnedTask> Function(String peer, String id) read;
  final void Function(OwnedTask) onReceipt;
  final void Function(Object, Duration?) onError;
  static const delays = [1, 2, 4, 8, 16];
  Timer? _timer;
  int _generation = 0;
  String? _id;
  String? get id => _id;

  void stop() {
    _generation++;
    _timer?.cancel();
    _timer = null;
    _id = null;
  }

  void start(OwnedTask task) {
    stop();
    _id = task.id;
    final generation = _generation;
    var failures = 0;
    var reads = 0;
    Future<void> query() async {
      if (generation != _generation) return;
      reads++;
      final OwnedTask result;
      try {
        result = await read(task.peer, task.id);
        if (generation != _generation) return;
        if (result.peer != task.peer ||
            result.id != task.id ||
            result.approval != task.approval) {
          throw const FormatException('Receipt identity changed');
        }
      } catch (error) {
        if (generation != _generation) return;
        if (error is BridgeError &&
            error.code == 'OWNED_UNCONFIRMED' &&
            failures < delays.length &&
            reads < 90) {
          final delay = Duration(seconds: delays[failures++]);
          _timer = Timer(delay, query);
          onError(error, delay);
        } else {
          stop();
          onError(error, null);
        }
        return;
      }
      failures = 0;
      if ((result.phase == 'running' ||
              result.phase == 'waiting_gpu' ||
              result.phase == 'cancelling') &&
          reads < 90) {
        _timer = Timer(const Duration(seconds: 2), query);
      } else {
        stop();
      }
      onReceipt(result);
    }

    unawaited(query());
  }
}
