import 'dart:async';

import 'package:flutter/widgets.dart';

import 'src/rust/api/collaboration.dart';
import 'src/rust/api/host.dart' show BridgeError;

String missionMessage(Object e) => switch (e) {
  BridgeError(code: 'RESOURCE_DISK_LOW') => '磁盘空间不足，尚未开始执行。请在“存储与备份”中核对可用空间。',
  BridgeError(code: 'RESOURCE_STORAGE') => '无法核对本机存储，已停止本次操作。',
  BridgeError(code: 'MISSION_CHANGED') => '记录已改变，已停止本次操作。请重新核对进度。',
  BridgeError(code: 'MISSION_BUDGET') => '总输出预算不足。请提高预算或减少每步上限，已批准的预算不能追加。',
  BridgeError(code: 'MISSION_DEPENDENCY') => '只能引用前面已有的产出。请检查重复依赖和循环。',
  BridgeError(code: 'MISSION_ORPHAN') => '有步骤没有接入最终产出，请让定稿步骤直接或间接引用每个分支。',
  BridgeError(code: 'MISSION_CONFLICT') => '不同步骤不能写入同一产出，请更换名称。',
  BridgeError(code: 'MISSION_LIMIT') => '本机最多保留 32 个协作目标，请先删除不需要的记录。',
  BridgeError(code: 'MISSION_INVALID') =>
    '请核对目标、指令、检查条件和角色。至少需要两种角色，最后一步必须定稿并填写必含文字。',
  BridgeError(code: 'MISSION_EARLY') => '尚未到达开始时间。',
  BridgeError(code: 'MISSION_BUSY' || 'HOST_BUSY') => '本机执行槽正在使用，请稍后再试。',
  BridgeError(code: 'CHAT_MODEL_CHANGED') => '模型与批准时不同。请切回原模型，再刷新目标。',
  BridgeError(
    code: 'MODEL_CAPABILITY_UNAVAILABLE' ||
        'MODEL_NOT_CONFIGURED' ||
        'TXT_MODEL_UNAVAILABLE' ||
        'MODEL_SERVICE_UNAVAILABLE',
  ) =>
    '请先启动本机通用模型，再刷新目标。',
  _ => '无法核对本机记录。请刷新进度，不要重复提交。',
};

/// The host owns the persist-before-dispatch transaction. This foreground pump
/// only offers due revisions and retains no task outputs after notification.
class MissionDriver extends ChangeNotifier with WidgetsBindingObserver {
  MissionDriver(this.handle);
  final String handle;
  Timer? _timer;
  bool _disposed = false,
      _foreground = true,
      _observing = false,
      _waiting = false;
  int _generation = 0;
  String? running, _pause, error;
  String? _last;
  final Map<String, String> _blocked = {};
  List<MissionSummary> rows = const [];
  Mission? _update;
  Mission? get update => _update;
  bool get busy => _waiting || running != null;
  bool get foreground => _foreground && !_disposed;

  void start() {
    if (_disposed || _observing) return;
    _observing = true;
    WidgetsBinding.instance.addObserver(this);
    _foreground =
        (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
        AppLifecycleState.resumed;
    unawaited(refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) {
      _generation++;
      _timer?.cancel();
      rows = const [];
      _update = null;
      error = null;
      notifyListeners();
    } else {
      unawaited(refresh());
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _timer?.cancel();
    if (_observing) WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> refresh({bool retry = false}) async {
    if (!foreground) return;
    if (retry) {
      _blocked.clear();
      error = null;
    }
    if (busy) return;
    _timer?.cancel();
    final n = ++_generation;
    try {
      final all = await listMissions(handle: handle);
      if (!foreground || n != _generation) return;
      rows = all;
      _blocked.removeWhere(
        (id, rev) => !rows.any((s) => s.id == id && s.revision == rev),
      );
      if (_blocked.isEmpty) error = null;
      _schedule();
    } catch (e) {
      if (!foreground || n != _generation) return;
      error = missionMessage(e);
    }
    notifyListeners();
  }

  void _schedule() {
    _timer?.cancel();
    if (!foreground || busy) return;
    final candidates =
        rows
            .where(
              (r) =>
                  r.state == 'active' &&
                  r.automatic &&
                  _blocked[r.id] != r.revision,
            )
            .toList()
          ..sort((a, b) {
            if (a.id == b.id) return 0;
            if (a.id == _last) return 1;
            if (b.id == _last) return -1;
            return int.parse(a.startUnix).compareTo(int.parse(b.startUnix));
          });
    if (candidates.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final due = candidates
        .where((r) => int.parse(r.startUnix) * 1000 <= now)
        .firstOrNull;
    if (due == null) {
      final start = candidates
          .map((r) => int.parse(r.startUnix))
          .reduce((a, b) => a < b ? a : b);
      _timer = Timer(
        Duration(milliseconds: (start * 1000 - now).clamp(100, 60000)),
        _schedule,
      );
      return;
    }
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (foreground && !busy) {
        unawaited(advance(due.id, due.revision, automatic: true));
      }
    });
  }

  void pauseAfterStep(String id) {
    if (running != id) return;
    _pause = id;
    notifyListeners();
  }

  bool pausing(String id) => _pause == id;
  void _announce(Mission m) {
    if (!foreground) return;
    _update = m;
    notifyListeners();
    _update = null;
  }

  Future<void> advance(
    String id,
    String revision, {
    required bool automatic,
  }) async {
    if (!foreground || busy) return;
    _timer?.cancel();
    _generation++;
    running = id;
    _last = id;
    _waiting = true;
    notifyListeners();
    try {
      var value = await advanceMission(
        handle: handle,
        id: id,
        revision: revision,
        automatic: automatic,
      );
      if (_pause == id && value.state == 'active') {
        value = await controlMission(
          handle: handle,
          id: id,
          revision: value.revision,
          action: 'pause',
        );
      }
      _announce(value);
      _blocked.remove(id);
    } catch (e) {
      // Never feed an uncertain call to the timer again. A fresh user refresh
      // can offer only an active row; Rust refuses an unconfirmed intent.
      _blocked[id] = revision;
      if (foreground) error = missionMessage(e);
    } finally {
      _waiting = false;
      running = null;
      _pause = null;
      if (foreground) {
        notifyListeners();
        await refresh();
      }
    }
  }
}
