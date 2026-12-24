import 'dart:async';

import 'package:flutter/widgets.dart';

import 'src/rust/api/collaboration.dart';
import 'src/rust/api/host.dart' show BridgeError;

String missionMessage(Object e) => switch (e) {
  BridgeError(code: 'MISSION_ENGINE_CHANGED') =>
    '原引擎版本与批准的计划不一致。请核对原记录，未改用其他引擎。',
  BridgeError(code: 'CODEX_UNAVAILABLE') => '未找到已核验的本机 Codex。请恢复原引擎后再继续。',
  BridgeError(code: 'RESOURCE_DISK_LOW') => '磁盘空间不足，尚未开始执行。请在“存储与备份”中核对可用空间。',
  BridgeError(code: 'RESOURCE_STORAGE') => '无法核对本机存储，已停止本次操作。',
  BridgeError(code: 'MISSION_CHANGED') => '记录已改变，已停止本次操作。请重新核对进度。',
  BridgeError(code: 'MISSION_BUDGET') => '总输出预算不足。请提高预算或减少每步上限，已批准的预算不能追加。',
  BridgeError(code: 'MISSION_CONTRADICTION') =>
    '必须保留的原文含有禁用文字。请复制计划并修改规则，再单独批准。',
  BridgeError(code: 'MISSION_REPLAN_LIMIT') => '已达到步骤、依赖或纠正次数上限，无法增加复核步骤。',
  BridgeError(code: 'MISSION_DEPENDENCY') => '只能引用前面已有的产出。请检查重复依赖和循环。',
  BridgeError(code: 'MISSION_ORPHAN') => '有步骤没有接入最终产出，请让定稿步骤直接或间接引用每个分支。',
  BridgeError(code: 'MISSION_CONFLICT') => '不同步骤不能写入同一产出，请更换名称。',
  BridgeError(code: 'MISSION_LIMIT') => '本机最多保留 32 个协作目标，请先删除不需要的记录。',
  BridgeError(code: 'MISSION_INVALID') =>
    '请核对目标、指令、检查条件和角色。至少需要两种角色，最后一步必须定稿并填写必含文字。',
  BridgeError(code: 'MISSION_EARLY') => '尚未到达开始时间。',
  BridgeError(code: 'MISSION_BUSY' || 'HOST_BUSY') => '本机执行槽正在使用，请稍后再试。',
  BridgeError(code: 'CHAT_MODEL_CHANGED') => '模型与批准时不同。请切回原模型，再核对目标。',
  BridgeError(
    code: 'MODEL_CAPABILITY_UNAVAILABLE' ||
        'MODEL_NOT_CONFIGURED' ||
        'TXT_MODEL_UNAVAILABLE' ||
        'MODEL_SERVICE_UNAVAILABLE',
  ) =>
    '请先启动本机通用模型，再核对原目标的调度状态。',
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
      _focused = true,
      _observing = false,
      _waiting = false;
  int _generation = 0;
  String? running, _pause, error;
  String? _stopping;
  String? _last;
  final Map<String, ({String revision, String reason})> _blocked = {};
  int _view = 0;
  int _snapshot = 0;
  int get snapshot => _snapshot;
  String? blockedReason(String id, String revision) {
    final entry = _blocked[id];
    return entry?.revision == revision ? entry?.reason : null;
  }

  // A read must never alter a pending timer, unblock a failed attempt,
  // or offer a step for dispatch. The scheduler owns its own snapshot.
  Future<void> browse() async {
    if (!visible) return;
    final n = ++_view;
    try {
      final current = await listMissions(handle: handle);
      if (!visible || n != _view) return;
      rows = current;
      _snapshot++;
      notifyListeners();
    } catch (_) {
      if (!visible || n != _view) return;
      rows = const [];
      _snapshot++;
      notifyListeners();
      rethrow;
    }
  }

  List<MissionSummary> rows = const [];
  Mission? _update;
  Mission? get update => _update;
  bool get busy => _waiting || running != null || _stopping != null;
  bool get foreground => _foreground && !_disposed;

  bool get visible => foreground && _focused;

  void start() {
    if (_disposed || _observing) return;
    _observing = true;
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = _runnable(state);
    _focused = state == null || state == AppLifecycleState.resumed;
    unawaited(refresh());
  }

  // A desktop losing focus or being minimized is still running. Only
  // previously authorized automatic steps are eligible for _schedule.
  bool _runnable(AppLifecycleState? state) =>
      state != AppLifecycleState.paused && state != AppLifecycleState.detached;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasRunnable = foreground;
    final focused = state == AppLifecycleState.resumed;
    if (_foreground == _runnable(state) && _focused == focused) return;
    _focused = focused;
    _foreground = _runnable(state);
    if (!_foreground) {
      _generation++;
      _timer?.cancel();
    }
    if (!visible) {
      _view++;
      rows = const [];
      _snapshot++;
      _update = null;
      error = null;
    }
    notifyListeners();
    if (foreground && !wasRunnable) {
      unawaited(refresh());
    } else if (visible) {
      // Restoring focus must not reschedule or retry an approved step.
      unawaited(
        browse().catchError((Object e) {
          if (visible) {
            error = missionMessage(e);
            notifyListeners();
          }
        }),
      );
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
    final view = ++_view;
    try {
      final all = await listMissions(handle: handle);
      if (!foreground || n != _generation) return;
      if (visible && view == _view) {
        rows = all;
        _snapshot++;
      }
      _blocked.removeWhere(
        (id, item) =>
            !all.any((s) => s.id == id && s.revision == item.revision),
      );
      if (_blocked.isEmpty) error = null;
      _schedule(all);
    } catch (e) {
      if (!foreground || n != _generation) return;
      if (visible) error = missionMessage(e);
    }
    notifyListeners();
  }

  void _schedule(List<MissionSummary> scheduled) {
    _timer?.cancel();
    if (!foreground || busy) return;
    final candidates =
        scheduled
            .where(
              (r) =>
                  r.state == 'active' &&
                  r.automatic &&
                  _blocked[r.id]?.revision != r.revision,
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
        () => _schedule(scheduled),
      );
      return;
    }
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (foreground && !busy) {
        unawaited(advance(due.id, due.revision, automatic: true));
      }
    });
  }

  bool stopping(String id) => _stopping == id;
  Future<void> stopNow(String id, String revision) async {
    if (!foreground || running != id || _stopping != null) return;
    _stopping = id;
    notifyListeners();
    try {
      final value = await controlMission(
        handle: handle,
        id: id,
        revision: revision,
        action: 'cancel',
      );
      if (foreground && value.id == id) _announce(value);
    } catch (e) {
      if (visible) error = missionMessage(e);
    } finally {
      _stopping = null;
      if (foreground) {
        notifyListeners();
        await refresh();
      }
    }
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
    _view++;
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
      if (_stopping == id) return;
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
      // Browsing never retries. Only an active, matching revision can be
      // scheduled again. Rust rejects unresolved invocation intents.
      _blocked[id] = (revision: revision, reason: missionMessage(e));
      if (visible) error = missionMessage(e);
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
