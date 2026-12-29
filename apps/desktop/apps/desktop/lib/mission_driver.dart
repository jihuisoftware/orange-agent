import 'dart:async';

import 'package:flutter/widgets.dart';

import 'src/rust/api/collaboration.dart';
import 'src/rust/api/host.dart'
    show BridgeError, controlHostDispatch, watchHostActivity;

String missionMessage(Object e) => switch (e) {
  BridgeError(code: 'MISSION_TARGET_REQUIRED') => '请先选择执行模型，再批准这份协作计划。',
  BridgeError(code: 'STUDIO_CHANGED' || 'STUDIO_LOCKED') =>
    '原会话或项目授权已变化，请返回工作台核对。',
  BridgeError(code: 'TEXT_LOCAL_ONLY') => '此计划含仅本机内容或疑似凭据，不能选择设备。',
  BridgeError(code: 'MISSION_REVISION_INPUT') => '请修改该步的指令，最多 600 个 UTF-8 字节。',
  BridgeError(code: 'MISSION_REVISION_GRAPH') => '步骤或用量已变化，不能恢复旧版。请对照原文。',
  BridgeError(code: 'MISSION_MERGE_RULE') => '合并后不再满足定稿的文字、引用或长度要求。请重新选择。',
  BridgeError(code: 'MISSION_MERGE_AMBIGUOUS') =>
    '定稿有重复字段、选值含控制字符或分歧过多。请回到原文核对。',
  BridgeError(code: 'MISSION_PRIVATE') => '本步含仅本机标记或疑似凭据，已阻止发送。请改用本机处理。',
  BridgeError(code: 'MISSION_DEVICE_CHANGED' || 'OWNED_CHANGED') =>
    '原配对或设备模型已变更，请核对设备。不会改用其他模型。',
  BridgeError(code: 'MISSION_DEVICE_UNKNOWN' || 'OWNED_UNCONFIRMED') =>
    '设备结果未确认，只可查询原任务。',
  BridgeError(code: 'MISSION_POOL_CAPACITY') =>
    '空闲资源不足。可连接本机模型和一台自有 9B，或两台自有 9B。也可选择单个模型。',
  BridgeError(code: 'MISSION_DEVICE_LIMIT') =>
    '请核对执行窗口、剩余额度或本步输入。设备请求最多 3000 字节。',
  BridgeError(code: 'MISSION_DEVICE_REVIEW') => '请先预览本步的设备请求。',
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

/// Rust owns deadlines, dispatch and fairness. The client observes snapshots
/// and only explicitly initiated step commands run through advance().
class MissionDriver extends ChangeNotifier with WidgetsBindingObserver {
  MissionDriver(this.handle);
  final String handle;
  bool _watching = false;
  String? _nativeRevision;
  Future<void> _commands = Future<void>.value();
  bool _disposed = false,
      _foreground = true,
      _focused = true,
      _observing = false,
      _waiting = false;
  int _generation = 0;
  String? running, _pause, error;
  String? _stopping;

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
    unawaited(_command(_foreground ? 'missions_on' : 'missions_off'));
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
      unawaited(_command('missions_off'));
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
      unawaited(_command('missions_on'));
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

    if (_observing) WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> refresh({bool retry = false}) async {
    if (!foreground) return;
    if (retry) {
      _blocked.clear();
      error = null;
    }
    if (!_watching && _observing) unawaited(_watch());
    await _command(retry ? 'retry_ready' : 'refresh');
    if (busy || !foreground) return;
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
    } catch (e) {
      if (!foreground || n != _generation) return;
      if (visible) error = missionMessage(e);
    }
    notifyListeners();
  }

  Future<void> _command(String action, {String? id, String? revision}) {
    _commands = _commands.then((_) async {
      if (_disposed) return;
      try {
        await controlHostDispatch(
          handle: handle,
          action: action,
          id: id,
          revision: revision,
        );
      } catch (e) {
        if (visible) {
          error = missionMessage(e);
          if (action == 'pause_at_boundary') _pause = null;
          notifyListeners();
        }
      }
    });
    return _commands;
  }

  Future<void> _watch() async {
    _watching = true;
    var cursor = '0';
    try {
      while (!_disposed) {
        final next = await watchHostActivity(
          handle: handle,
          after: cursor,
          waitMs: cursor == '0' ? 0 : 15000,
        );
        if (_disposed) return;
        cursor = next.sequence;
        if (cursor == '0') {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        if (!foreground) continue;
        if (!_waiting) {
          final changed =
              running != next.runningId ||
              _nativeRevision != next.runningRevision;
          running = next.runningId;
          _nativeRevision = next.runningRevision;
          if (running == null) _pause = null;
          if (changed) notifyListeners();
        }
        for (final event in next.events.where(
          (e) => e.kind == 'mission_settled',
        )) {
          if (!foreground) break;
          final held = next.blocked
              .where((h) => h.id == event.id && h.revision == event.revision)
              .firstOrNull;
          if (held != null) {
            final why = missionMessage(
              BridgeError(code: held.code, correlationId: ''),
            );
            _blocked[event.id] = (revision: event.revision, reason: why);
            if (visible) error = why;
            notifyListeners();
            continue;
          }
          _blocked.remove(event.id);
          try {
            final value = await loadMissionRevision(
              handle: handle,
              id: event.id,
              revision: event.revision,
            );
            if (foreground && !_waiting && _stopping != value.id) {
              _announce(value);
            }
          } on BridgeError catch (e) {
            // A newer actor turn or a user deletion supersedes this event.
            if (e.code != 'MISSION_CHANGED') rethrow;
          }
        }
        if (next.reset) {
          for (final held in next.blocked) {
            _blocked[held.id] = (
              revision: held.revision,
              reason: missionMessage(
                BridgeError(code: held.code, correlationId: ''),
              ),
            );
          }
        }
        if (visible &&
            (next.reset ||
                next.events.any((e) => e.kind == 'mission_settled'))) {
          await browse();
        }
      }
    } catch (e) {
      if (visible) {
        error = missionMessage(e);
        notifyListeners();
      }
    } finally {
      _watching = false;
    }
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
    final revision = _nativeRevision;
    if (!_waiting && revision != null) {
      unawaited(_command('pause_at_boundary', id: id, revision: revision));
    }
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

    _generation++;
    _view++;
    running = id;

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
