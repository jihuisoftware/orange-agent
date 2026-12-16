import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'chat_gateway.dart';
import 'studio_context.dart';
import 'src/rust/api/host.dart' show BridgeError, HostWorkspaceRef;
import 'src/rust/api/studio.dart';

/// All operations are local. A generation change fences late UI responses.
class StudioController extends ChangeNotifier {
  StudioController(this.gateway);
  final ChatGateway gateway;
  String get handle => gateway.handle;
  List<StudioProject> projects = const [];
  List<SessionHead> sessions = const [];
  StudioSession? room;
  String projectId = 'personal', query = '';
  StudioProject? get project =>
      projects.where((p) => p.id == projectId).firstOrNull;
  bool archived = false,
      busy = false,
      hidden = false,
      sending = false,
      stopping = false;
  String? notice, request;
  String preview = '', pendingQuestion = '';
  int _streamEpoch = 0;

  void _clearStream() {
    ++_streamEpoch;
    preview = '';
    pendingQuestion = '';
  }

  Future<void> _follow(int ticket, String id) async {
    final stream = ++_streamEpoch;
    bool active() =>
        live(ticket) &&
        stream == _streamEpoch &&
        request == id &&
        sending &&
        !stopping;
    while (active()) {
      try {
        final next = await studioPreview(handle: handle, requestId: id);
        if (!active()) return;
        if (next != null &&
            next.length > preview.length &&
            next.startsWith(preview)) {
          preview = next;
          notifyListeners();
        } else if (next == null && preview.isNotEmpty) {
          preview = '';
          notifyListeners();
          return;
        }
      } catch (_) {
        if (active()) {
          preview = '';
          notifyListeners();
        }
        // Preview loss never cancels or resubmits the in-flight turn.
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 42));
    }
  }

  int _epoch = 0, _search = 0;
  bool _alive = true;
  bool live(int n) => _alive && !hidden && n == _epoch;
  int get generation => _epoch;
  String describe(Object e) => switch (e) {
    BridgeError(code: 'RESOURCE_DISK_LOW') => '磁盘空间不足，尚未开始执行。请在“存储与备份”中核对可用空间。',
    BridgeError(code: 'RESOURCE_STORAGE') => '无法核对本机存储，已停止本次操作。',
    BridgeError(code: 'STUDIO_LIMIT') => '已达到保存上限。请删除不再需要的记录，或新建会话继续。',
    BridgeError(
      code: 'STUDIO_LOCKED' ||
          'WORKSPACE_SESSION_ACCESS_REQUIRED' ||
          'WORKSPACE_PERMISSION_CHANGED',
    ) =>
      '请先在工作区重新授权原目录。',
    BridgeError(code: 'STUDIO_CHANGED') => '记录已变更。请重新打开后核对。',
    BridgeError(code: 'STUDIO_INVALID') => '请核对标题或输入内容的长度。',
    BridgeError(code: 'CHAT_MODEL_CHANGED') => '本机模型与会话记录不同，请切回原模型或另开会话。',
    BridgeError(code: 'MODEL_CAPABILITY_UNAVAILABLE') =>
      '当前模型不支持这项操作。代码模型可用于纯文本会话和本机 TXT 问答。',
    BridgeError(code: 'CHAT_LIMIT') => '上下文过长，请缩短问题。',
    BridgeError(
      code: 'MODEL_NOT_CONFIGURED' ||
          'MODEL_SERVICE_UNAVAILABLE' ||
          'MODEL_NOT_INSTALLED',
    ) =>
      '请先在模型页启动本机模型。',
    BridgeError(code: 'STUDIO_STORAGE') => '本机存储不可用，请先核对磁盘空间。',
    _ => '操作未确认，请重新打开会话核对。没有自动重发。',
  };

  Future<void> _index(int ticket) async {
    final all = await studioProjects(handle: handle);
    if (!live(ticket)) return;
    projects = all;
    if (project == null) {
      projectId = 'personal';
      room = null;
    }
    if (project?.locked == true) {
      sessions = const [];
      room = null;
      return;
    }
    final found = await studioSessions(
      handle: handle,
      projectId: projectId,
      query: query,
      archived: archived,
    );
    if (live(ticket)) sessions = found;
  }

  Future<void> _run(Future<void> Function(int ticket) action) async {
    if (!_alive || busy || hidden) return;
    busy = true;
    final n = ++_epoch;
    ++_search;
    notice = null;
    notifyListeners();
    try {
      await action(n);
      if (live(n)) await _index(n);
    } catch (e) {
      if (!live(n)) return;
      if (request case final id?) {
        unawaited(_cancel(id));
      }
      _clearStream();
      notice = describe(e);
      final id = room?.head.id;
      room = null;
      sessions = const [];
      projects = const [];
      try {
        await _index(n);
        if (!live(n) || id == null || project?.locked == true) return;
        final current = await openStudioSession(handle: handle, id: id);
        if (live(n) && current.head.projectId == projectId) room = current;
      } catch (_) {
        if (live(n)) room = null;
      }
    } finally {
      if (live(n)) {
        _clearStream();
        request = null;
        busy = false;
        sending = false;
        stopping = false;
        notifyListeners();
      }
    }
  }

  void suspend() {
    _clearStream();
    ++_epoch;
    ++_search;
    final id = request;
    if (id != null) unawaited(_cancel(id));
    hidden = true;
    busy = false;
    sending = false;
    stopping = false;
    room = null;
    request = null;
    sessions = const [];
    projects = const [];
    query = '';
    notice = null;
    archived = false;
  }

  Future<void> _cancel(String id) async {
    try {
      await gateway.cancelLocal(id);
    } catch (_) {
      // The original request may already have completed. Only a fresh read may reveal it.
    }
  }

  void stop() {
    if (!sending || stopping) return;
    stopping = true;
    _clearStream();
    if (request case final id?) unawaited(_cancel(id));
    notifyListeners();
  }

  @override
  void dispose() {
    _alive = false;
    suspend();
    super.dispose();
  }

  Future<void> refresh() {
    hidden = false;
    return _run((_) async {});
  }

  void _reset(String project) {
    room = null;
    sessions = const [];
    query = '';
    archived = false;
    projectId = project;
  }

  Future<void> choose(String project) => _run((_) async => _reset(project));
  Future<void> addProject(String name, HostWorkspaceRef? scope) =>
      _run((n) async {
        final id = await createStudioProject(
          handle: handle,
          title: name,
          workspace: scope,
        );
        if (live(n)) _reset(id);
      });
  Future<void> editProject(
    StudioProject p,
    String action, [
    String value = '',
  ]) => _run((n) async {
    await changeStudioProject(
      handle: handle,
      id: p.id,
      revision: p.revision,
      action: action,
      value: value,
    );
    if (live(n) && action == 'delete' && p.id == projectId) _reset('personal');
  });
  Future<void> search(String text) async {
    if (!_alive || hidden || busy || project?.locked == true) return;
    final id = ++_search, n = _epoch;
    query = text;
    try {
      final rows = await studioSessions(
        handle: handle,
        projectId: projectId,
        query: text,
        archived: archived,
      );
      if (live(n) && id == _search) {
        sessions = rows;
        notice = null;
        notifyListeners();
      }
    } catch (e) {
      if (live(n) && id == _search) {
        sessions = const [];
        room = null;
        notice = describe(e);
        notifyListeners();
      }
    }
  }

  Future<void> archiveFilter(bool value) => _run((_) async {
    archived = value;
    sessions = const [];
  });
  Future<void> open(String id) => _run((n) async {
    final value = await openStudioSession(handle: handle, id: id);
    if (live(n) && value.head.projectId == projectId) room = value;
  });
  Future<void> newSession() => _run((n) async {
    final value = await createStudioSession(
      handle: handle,
      projectId: projectId,
    );
    if (live(n)) {
      _reset(projectId);
      room = value;
    }
  });
  Future<void> change(SessionHead item, String action, [String value = '']) =>
      _run((n) async {
        await changeStudioSession(
          handle: handle,
          id: item.id,
          revision: item.revision,
          action: action,
          value: value,
        );
        if (!live(n) || room?.head.id != item.id) return;
        if (action == 'delete' || action == 'archive' || action == 'restore') {
          room = null;
          return;
        }
        final current = await openStudioSession(handle: handle, id: item.id);
        if (live(n)) room = current;
      });
  Future<void> branch(int turns) => _run((n) async {
    final item = room!.head;
    final value = await forkStudioSession(
      handle: handle,
      id: item.id,
      revision: item.revision,
      turns: turns,
    );
    if (live(n)) {
      _reset(projectId);
      room = value;
    }
  });
  Future<void> compose(
    String text, {
    required bool send,
    TurnChoices? choices,
    String? expectedModel,
  }) => _run((n) async {
    if (utf8.encode(text).length > 3000 ||
        text.contains('\u0000') ||
        (send && text.trim().isEmpty)) {
      notice = '问题最多 3000 个 UTF-8 字节。';
      return;
    }
    if (room?.head.archived == true || room?.head.unconfirmed == true) return;
    final plan = (choices ?? TurnChoices()).plan(room?.turns ?? const [], text);
    if (send && !plan.valid) {
      notice = '问题和历史超出预算，请减少引用或缩短问题。';
      return;
    }
    final model = send ? await gateway.localModel() : null;
    if (!live(n)) return;
    if (model != null &&
        ((expectedModel != null && expectedModel != model.modelId) ||
            (room?.modelId != null && room!.modelId != model.modelId))) {
      notice = '本机模型已变化，请切回原模型或另开会话。';
      return;
    }
    final value =
        room ?? await createStudioSession(handle: handle, projectId: projectId);
    if (!live(n)) return;
    room = value;
    final head = value.head;
    if (!send) {
      await changeStudioSession(
        handle: handle,
        id: head.id,
        revision: head.revision,
        action: 'draft',
        value: text,
      );
      if (!live(n)) return;
      final saved = await openStudioSession(handle: handle, id: head.id);
      if (live(n)) {
        room = saved;
        notice = '草稿已保存到本机。';
      }
      return;
    }
    sending = true;
    pendingQuestion = text.trim();
    notifyListeners();
    final id = await gateway.prepareLocal();
    if (!live(n) || stopping) {
      await _cancel(id);
      return;
    }
    request = id;
    unawaited(_follow(n, id));
    final reply = await sendStudioTurn(
      handle: handle,
      id: head.id,
      revision: head.revision,
      requestId: id,
      modelId: model!.modelId,
      question: text.trim(),
      selection: plan.selection,
    );
    if (live(n)) {
      _clearStream();
      room = reply;
      query = '';
      archived = false;
    }
  });
}
