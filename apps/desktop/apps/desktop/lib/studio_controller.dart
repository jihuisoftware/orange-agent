import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'external_models.dart';
import 'chat_gateway.dart';
import 'owned_path.dart';
import 'personal_inference.dart';
import 'studio_context.dart';
import 'studio_budget.dart';
import 'src/rust/api/host.dart' show BridgeError, HostWorkspaceRef;
import 'src/rust/api/studio.dart';
import 'studio_routing.dart' show ModelNeed;
import 'src/rust/api/owned_node.dart';

/// Changing models never submits work. A generation change fences late UI responses.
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
            InferenceStream.prefix(preview, next) == next) {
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
      await Future<void>.delayed(
        Duration(milliseconds: externalTurn ? 95 : 42),
      );
    }
  }

  int _epoch = 0, _search = 0;
  bool _alive = true;
  bool live(int n) => _alive && !hidden && n == _epoch;
  int get generation => _epoch;
  String describe(Object e) => switch (e) {
    BridgeError(code: 'OWNED_DENIED' || 'OWNED_CHANGED') =>
      '设备授权已变化，请在自有设备中核对配对。',
    BridgeError(code: 'OWNED_NOT_FOUND') => '原设备上没有该任务记录。未自动重发。',
    BridgeError(code: 'OWNED_UNCONFIRMED') => '未能确认设备响应。请查询原任务，未自动重发。',
    BridgeError(code: 'NETWORK_OFFLINE') => '网络暂时不可用。恢复后可查询原任务，未自动重发。',
    BridgeError(code: 'STUDIO_ROUTE_CHANGED') => '设备或网络路径已变化，未派发。请重新核对目标和路径。',
    BridgeError(code: 'NETWORK_AUTH_CHANGED' || 'NETWORK_LINK_PENDING') =>
      '设备授权已变更或正在撤销。请先核对网络登记。',
    BridgeError(code: 'OWNED_INVALID') => '请检查设备模型、问题长度和上下文。',
    BridgeError(code: 'STUDIO_NODE_UPGRADE') =>
      '此连接尚未支持长回答。请更新自有设备节点或在本轮上下文中选择 512 tokens。',
    BridgeError(code: 'STUDIO_PARTIAL_HISTORY') =>
      '未完成的回答不能作为普通历史引用，请使用「继续生成」。',
    BridgeError(code: 'STUDIO_GPU_MEMORY') => '设备显存不足，未发送。请降低输出上限或释放显存。',
    BridgeError(code: 'STUDIO_DEVICE_BUSY') => '设备或显卡正在忙，未发送。请稍后再试。',
    BridgeError(code: 'STUDIO_GPU_PROBE') => '未能核对显卡状态，未发送。请检查 Ubuntu 驱动。',
    BridgeError(code: 'STUDIO_DEVICE_PAUSED') => '设备已暂停接收，未发送。请在 Ubuntu 恢复接收。',
    BridgeError(code: 'STUDIO_DEVICE_QUARANTINED') => '设备正在核对上一次资源回收，未发送。',
    BridgeError(
      code: 'STUDIO_DEVICE_OFFLINE' ||
          'OWNED_CHECK_CONNECT' ||
          'OWNED_CHECK_TIMEOUT',
    ) =>
      '设备暂时无法连接，未发送。请核对网络和节点服务。',
    BridgeError(code: 'STUDIO_MODEL_MISSING') => '该模型不可用，未发送。请重新选择模型。',
    BridgeError(code: 'RESOURCE_DISK_LOW') => '磁盘空间不足，尚未开始执行。请在“存储与备份”中核对可用空间。',
    BridgeError(code: 'RESOURCE_STORAGE') => '无法核对本机存储，已停止本次操作。',
    BridgeError(code: 'AGENT_TASK_PENDING') => '项目助手还有未确认的步骤，请先在原任务中核对。',
    BridgeError(code: 'STUDIO_JOB_BUSY') => '此会话仍有后台任务，请先在后台任务中核对。',
    BridgeError(code: 'STUDIO_SERVICE_PENDING') =>
      '独立后台已接收或正在核对这份输入，请打开原后台任务查看。未重复发送。',
    BridgeError(code: 'STUDIO_QUEUE_FULL') => '队列已满，请先完成或取消部分任务。',
    BridgeError(code: 'STUDIO_LIMIT') => '已达到保存上限。请删除不再需要的记录，或新建会话继续。',
    BridgeError(
      code: 'STUDIO_LOCKED' ||
          'WORKSPACE_SESSION_ACCESS_REQUIRED' ||
          'WORKSPACE_PERMISSION_CHANGED',
    ) =>
      '请先在工作区重新授权原目录。',
    BridgeError(code: 'STUDIO_DEVICE_UNAVAILABLE') => '原设备已不可用，请手动选择其他模型。',
    BridgeError(code: 'STUDIO_CHANGED') => '记录已变更。请重新打开后核对。',
    BridgeError(code: 'STUDIO_INVALID') => '请核对标题或输入内容的长度。',
    BridgeError(code: 'CHAT_MODEL_CHANGED') => '本机模型与会话记录不同，请切回原模型或另开会话。',
    BridgeError(code: 'MODEL_CAPABILITY_UNAVAILABLE') =>
      '当前模型不支持这项操作。代码模型可用于纯文本会话和本机 TXT 问答。',
    BridgeError(code: 'TEXT_LOCAL_ONLY') => ModelNeed.privateNotice,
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

  bool savingEditor = false;
  int editorWrites = 0;

  Future<bool> checkpoint(String text, StudioPreferences preferences) async {
    if (busy ||
        hidden ||
        !_alive ||
        room?.head.archived == true ||
        room?.head.unconfirmed == true ||
        project?.locked != false) {
      return false;
    }
    final cap = preferences.localProfile.startsWith('https:')
        ? StudioBudget.maxExternalBytes
        : StudioBudget.wireLimit;
    if (utf8.encode(text).length > cap || text.contains('\u0000')) {
      notice = '草稿未保存。请缩短到 $cap 个 UTF-8 字节以内。';
      notifyListeners();
      return false;
    }
    if (room == null && text.isEmpty) return true;
    final n = ++_epoch;
    ++_search;
    busy = true;
    savingEditor = true;
    notifyListeners();
    try {
      final saved = await checkpointStudioEditor(
        handle: handle,
        projectId: projectId,
        id: room?.head.id,
        revision: room?.head.revision,
        draft: text,
        preferences: preferences,
      );
      if (!live(n)) return false;
      room = saved;
      editorWrites++;
      notice = null;
      await _index(n);
      return live(n) &&
          room?.head.id == saved.head.id &&
          project?.locked == false;
    } catch (e) {
      if (live(n)) {
        notice = '未能保存草稿。${describe(e)}';
        if (e is BridgeError && e.code == 'STUDIO_LOCKED') {
          room = null;
          sessions = const [];
          projects = const [];
        }
      }
      return false;
    } finally {
      if (live(n)) {
        savingEditor = false;
        busy = false;
        notifyListeners();
      }
    }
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
        externalTurn = false;
        deviceTurn = false;
        waitingForGpu = false;
        reconnectingDevice = false;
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
    savingEditor = false;
    externalTurn = false;
    deviceTurn = false;
    waitingForGpu = false;
    reconnectingDevice = false;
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
      if (externalTurn) {
        await gateway.stopService(id);
      } else {
        await gateway.cancelLocal(id);
      }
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
  Future<void> setPreferred(StudioProject project, OwnedDevice? device) => _run(
    (_) => setStudioPreferredDevice(
      handle: handle,
      projectId: project.id,
      revision: project.revision,
      device: device,
    ),
  );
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
  Future<void> open(String id, {SessionHead? expected}) => _run((n) async {
    final value = await openStudioSession(handle: handle, id: id);
    if (!live(n) || value.head.projectId != projectId) return;
    if (expected != null && value.head != expected) {
      notice = '会话已变化，请重新核对。';
      return;
    }
    if (expected != null) archived = false;
    room = value;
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
  void dismissNotice() {
    if (busy || notice == null) return;
    notice = null;
    notifyListeners();
  }

  Future<void> sendExternal(
    Future<bool> Function(StudioSession, bool Function(), void Function(String))
    submit,
  ) => _run((n) async {
    final original = room;
    if (original == null ||
        original.head.unconfirmed ||
        original.head.archived ||
        project?.locked != false) {
      return;
    }
    externalTurn = true;
    sending = true;
    pendingQuestion = original.draft.trim();
    notifyListeners();
    try {
      await submit(
        original,
        () => live(n) && !stopping && room?.head == original.head,
        (id) {
          if (live(n)) {
            request = id;
            unawaited(_follow(n, id));
          }
        },
      );
    } catch (e) {
      if (live(n) &&
          !stopping &&
          !(e is BridgeError && e.code == 'ROUTE_OUTPUT_LIMIT')) {
        notice = providerError(e);
      }
    }
    if (!live(n)) return;
    final fresh = await openStudioSession(handle: handle, id: original.head.id);
    if (live(n)) {
      room = fresh;
    }
  });

  bool externalTurn = false;
  bool deviceTurn = false;
  bool waitingForGpu = false;
  bool reconnectingDevice = false;

  Future<void> sendToDevice(
    OwnedDevice device,
    String text,
    TurnChoices choices, {
    required OwnedPath path,
    StudioLookupScope? lookup,
    Future<bool> Function(OwnedReview)? approveLookup,
    void Function(StudioLookupResult)? onLookup,
  }) => _run((n) async {
    if (room?.head.unconfirmed == true || room?.head.archived == true) return;
    final plan = lookup == null
        ? choices.plan(room?.turns ?? const [], text, remote: true)
        : (TurnChoices()
                ..outputLimit = 256
                ..manual = <int>{})
              .plan(const [], text);
    if (lookup != null &&
        (approveLookup == null ||
            onLookup == null ||
            projectId != lookup.project)) {
      return;
    }
    if (!plan.valid || text.trim().isEmpty) {
      notice = '请减少引用或缩短问题。';
      return;
    }
    // Local registration only. Stop before any remote preflight when the
    // displayed choice has already expired, changed, or been withdrawn.
    final current = OwnedPath.fromLink(
      device.peer,
      await readOwnedLink(handle: handle, peer: device.peer),
    );
    if (!live(n)) return;
    if (current == null ||
        current.review != path.review ||
        current.label != path.label) {
      notice = '设备网络路径已变化，未发送。请重新选择模型并核对路径。';
      return;
    }
    final fresh = room == null;
    final value =
        room ?? await createStudioSession(handle: handle, projectId: projectId);
    if (!live(n)) return;
    final head = value.head;
    OwnedReview? preview;
    var dispatched = false;
    try {
      final input = SessionInput(value, text, plan.selection);
      final result = lookup != null
          ? await reviewStudioLookup(
              handle: handle,
              id: head.id,
              revision: head.revision,
              peer: device.peer,
              modelSha256: device.modelSha256,
              question: text.trim(),
              roots: lookup,
            )
          : await PairedTurn(input, device).run(handle);
      preview = result;
      if (!live(n)) return;
      if (!path.accepts(result)) {
        notice = '设备网络路径已变化，未发送。请重新选择模型并核对路径。';
        return;
      }
      if (device.state != 'ready' ||
          result.peer != device.peer ||
          result.device != device.device ||
          device.endpoint != result.endpoint ||
          result.backend != device.backend ||
          result.modelSha256 != device.modelSha256 ||
          result.outputLimit != plan.selection.outputLimit ||
          result.question == null) {
        notice = '配对或模型已变化，请重新选择设备。';
        return;
      }
      // The send gesture authorizes exactly the visible destination, question
      // and selected turns. Never use a later editor or model selection.
      if (lookup != null) {
        if (!result.question!.endsWith('\n${text.trim()}') ||
            !await approveLookup!(result) ||
            !live(n) ||
            projectId != lookup.project) {
          return;
        }
      } else if (result.question != input.payload) {
        notice = '待发送内容有变化，未发送。';
        return;
      }
      room = value;
      deviceTurn = true;
      sending = true;
      pendingQuestion = text.trim();
      notifyListeners();
      dispatched = true;
      final saved = await submitStudioDeviceV2(
        handle: handle,
        id: head.id,
        reviewId: result.reviewId,
        digest: result.digest,
        networkReview: path.review,
      );
      if (!live(n)) return;
      room = saved;
      await _receive(n);
      final completed = room;
      if (lookup != null &&
          live(n) &&
          !stopping &&
          notice == null &&
          completed != null &&
          completed.head.id == head.id &&
          !completed.head.unconfirmed &&
          completed.turns.length == value.turns.length + 1) {
        try {
          final action = await runStudioLookup(
            handle: handle,
            id: head.id,
            revision: completed.head.revision,
            task: result.reviewId,
            roots: lookup,
          );
          if (live(n) && !stopping) onLookup!(action);
        } on BridgeError catch (e) {
          if (live(n)) {
            notice = e.code == 'STUDIO_TOOL_INVALID'
                ? '设备回答不符合只读工具格式，未执行。'
                : '无法完成本机查找。请检查目录与授权，设备请求不会重发。';
          }
        }
      }
    } finally {
      if (!dispatched) {
        if (preview != null) {
          await discardOwnedReview(handle: handle, reviewId: preview.reviewId);
        }
        if (fresh && live(n)) {
          await changeStudioSession(
            handle: handle,
            id: head.id,
            revision: head.revision,
            action: 'delete',
            value: '',
          );
        }
      }
    }
  });

  Future<void> resumeDevice() => _run((n) async {
    if (room?.pendingPeer == null) return;
    deviceTurn = true;
    sending = true;
    pendingQuestion = room!.draft;
    notifyListeners();
    await _receive(n);
  });

  Future<void> _receive(int n) async {
    final elapsed = Stopwatch()..start();
    var cancelSent = false;
    var failures = 0;
    while (live(n) && room?.pendingPeer != null) {
      final head = room!.head;
      final cancel = stopping && !cancelSent;
      if (cancel) cancelSent = true;
      StudioDeviceProgress progress;
      try {
        progress = await syncStudioDevice(
          handle: handle,
          id: head.id,
          revision: head.revision,
          cancel: cancel,
        );
      } on BridgeError catch (e) {
        if (!live(n)) return;
        // The native pending row pins the original task, approval and peer.
        // Retry reads only. Never reissue a submission or a sent cancel.
        if ((e.code != 'OWNED_UNCONFIRMED' && e.code != 'NETWORK_OFFLINE') ||
            ++failures > 2 ||
            elapsed.elapsed >= const Duration(minutes: 11)) {
          rethrow;
        }
        reconnectingDevice = true;
        waitingForGpu = false;
        notifyListeners();
        await Future<void>.delayed(Duration(seconds: failures));
        continue;
      }
      if (!live(n)) return;
      failures = 0;
      reconnectingDevice = false;
      room = progress.session;
      waitingForGpu = progress.phase == 'waiting_gpu';
      if (progress.phase == 'completed') {
        query = '';
        archived = false;
        return;
      }
      if (!{
        'waiting_gpu',
        'running',
        'cancelling',
        'cancel_pending',
      }.contains(progress.phase)) {
        notice = switch (progress.phase) {
          'cancelled' => null,
          'failed_output_limit' =>
            room!.turns.isNotEmpty &&
                    room!.turns.last.usage?.selection.protocol.startsWith(
                          'partial:',
                        ) ==
                        true &&
                    room!.draft.isEmpty
                ? null
                : '未收到正文，请调高输出上限后重试。',
          'failed_input_limit' => '请缩短问题或减少引用。',
          'failed_timeout' => '设备回答超时，请稍后重试。',
          'failed_incomplete' => '回答中断，请稍后重试。',
          'failed_startup' => '设备无法启动模型，请在原设备检查权重和推理组件。',
          'failed_backend' => '模型没有返回有效文本，请核对原设备的模型服务。',
          'failed' => '设备执行失败，请检查设备。',
          'expired' => '等待超时或回答已过期。',
          'deleted' => '原结果已删除。',
          _ => '结果未确认，请查询原任务，不会自动重发。',
        };
        return;
      }
      if (elapsed.elapsed > const Duration(minutes: 11)) {
        notice = '已停止等待。稍后可查询原任务。';
        return;
      }
      if (progress.phase == 'cancelling') stopping = true;
      final delta = progress.preview;
      if (!stopping && delta != null) {
        preview = InferenceStream.prefix(preview, delta);
      }
      notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 180));
    }
  }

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
        plan.bytes >
            StudioBudget.input(
              model.contextTokens,
              plan.selection.outputLimit,
            )) {
      notice = '本机模型容量不足，请减少引用或降低输出上限。';
      return;
    }
    if (model != null &&
        ((expectedModel != null && expectedModel != model.modelId) ||
            (room?.modelId != null &&
                !room!.modelId!.startsWith('owned:') &&
                !room!.modelId!.startsWith('https:') &&
                room!.modelId != model.modelId))) {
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
    final reply = await LocalTurn(
      SessionInput(value, text, plan.selection),
      model!.modelId,
      id,
    ).run(handle);
    if (live(n)) {
      _clearStream();
      room = reply;
      query = '';
      archived = false;
    }
  });
}
