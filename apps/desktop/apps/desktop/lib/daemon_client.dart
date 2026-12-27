// An explicit client connection never opens the daemon's SQLite profile.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'studio_routing.dart';
import 'daemon_receipts.dart';
import 'personal_task.dart';
import 'personal_identity.dart' show PersonalExcerpt;

import 'src/rust/api/host.dart';
import 'owned_model.dart';

typedef DaemonCall = Future<String> Function(
  String profile,
  String? instance,
  String command,
);

Future<String> _request(String profile, String? instance, String command) =>
    agentdRequest(profile: profile, instance: instance, commandJson: command);

class DaemonClient extends StatefulWidget {
  const DaemonClient({
    super.key,
    required this.profile,
    this.call = _request,
    this.receiptDirectory,
    this.standalone = true,
    this.workbench,
    this.prepareDraft = false,
  });
  final bool standalone;
  // One explicit workbench handoff. Reconnection is always read-only.
  final bool prepareDraft;
  final PersonalExcerpt? Function(bool includeSelection)? workbench;
  final String profile;
  final Future<String> Function()? receiptDirectory;
  final DaemonCall call;
  @override
  State<DaemonClient> createState() => _Client();
}

class _Client extends State<DaemonClient> with WidgetsBindingObserver {
  static const menu = MethodChannel('orange_agent/background');
  final draft = TextEditingController();
  final scroll = ScrollController();
  int epoch = 0;
  Timer? reconnect, expiry;
  Timer? sourceTimer;
  PersonalExcerpt? imported;
  int limit = 256;
  static const delays = [1, 2, 4, 8, 15, 30];
  int attempts = 0;
  String localState = 'absent';
  String? modelInstance;
  DaemonReceipts? receipts;
  bool receiptFailure = false;
  ({String? instance, String? ticket, String? job, String? marker})? pending;
  bool checking = false;
  String? answerJob;
  bool busy = false,
      paused = false,
      visible = true,
      owned = false,
      codex = false;
  String? instance, notice, answer, target;
  Map? review;
  bool get renewing => review?['renewal'] == true;
  bool expired(Map job) =>
      job['phase'] == 'paused' && job['issue'] == 'APPROVAL_EXPIRED';
  void clearReview() {
    expiry?.cancel();
    review = null;
  }

  void present(Map row, {required bool renewal}) {
    clearReview();
    final seconds = renewal
        ? (int.tryParse(row['expires_unix'] as String) ?? 0) -
              DateTime.now().millisecondsSinceEpoch ~/ 1000
        : row['valid_seconds'] as int? ?? 90;
    if (seconds <= 0 || seconds > 90) throw StateError('expired');
    final value = {...row, 'renewal': renewal};
    review = value;
    expiry = Timer(Duration(seconds: seconds), () {
      if (!mounted || !identical(review, value)) return;
      setState(() {
        clearReview();
        if (!busy) notice = '预览已过期。请重新核对，未自动提交。';
      });
    });
  }

  List<Map> jobs = [], models = [];
  bool current(int n) => mounted && n == epoch;

  void forgetSource() {
    sourceTimer?.cancel();
    if (imported == null) return;
    imported = null;
    draft.clear();
    if (!renewing) clearReview();
  }

  Future<bool> verifySource(PersonalExcerpt source, int n) async {
    try {
      return current(n) &&
          source.current() &&
          await source.verify() &&
          current(n) &&
          source.current() &&
          !ModelNeed.requiresLocal(source.text);
    } catch (_) {
      return false;
    }
  }

  Future<void> importSource(bool history) async {
    if (!mounted ||
        busy ||
        receiptFailure ||
        !visible ||
        instance == null ||
        review != null ||
        pending != null ||
        draft.text.isNotEmpty ||
        imported != null ||
        widget.standalone) {
      return;
    }
    final source = widget.workbench?.call(history);
    if (source == null ||
        source.text.trim().isEmpty ||
        (history ? source.count < 1 : source.count != 0)) {
      setState(
        () => notice = history ? '请先在工作台手动勾选可引用的本机会话轮次。' : '工作台中没有可用的草稿。',
      );
      return;
    }
    if (utf8.encode(source.text.trim()).length > 3000 ||
        ModelNeed.requiresLocal(source.text)) {
      setState(() => notice = '内容超过 3000 字节，或含仅本机标记或疑似凭据。请在原工作台处理。');
      return;
    }
    final n = epoch;
    setState(() {
      busy = true;
      notice = null;
    });
    final ok = await verifySource(source, n);
    if (!current(n)) return;
    setState(() {
      busy = false;
      if (!ok || !source.current() || draft.text.isNotEmpty) {
        notice = '来源或授权已变化，请回到工作台核对。';
        return;
      }
      imported = source;
      draft.text = source.text;
      sourceTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (!mounted || busy || imported == null || source.current()) return;
        setState(() {
          forgetSource();
          notice = '工作台来源已变化，已清除带入的文本。';
        });
      });
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.standalone) {
      menu.setMethodCallHandler((call) async {
        if (call.method == 'prepareQuit') {
          return draft.text.isEmpty && pending == null && !busy;
        }
        if (call.method == 'hidden' || call.method == 'visible') return true;
        return false;
      });
    }
    unawaited(connect(prepareDraft: widget.prepareDraft && !widget.standalone));
  }

  @override
  void didUpdateWidget(covariant DaemonClient oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.profile != oldWidget.profile ||
        widget.receiptDirectory != oldWidget.receiptDirectory) {
      ++epoch;
      reconnect?.cancel();
      pending = null;
      receipts = null;
      forgetSource();
      draft.clear();
      limit = 256;
      codex = false;
      clearReview();
      models = [];
      jobs = [];
      answer = null;
      instance = null;
      unawaited(connect());
    }
  }

  @override
  void dispose() {
    reconnect?.cancel();
    expiry?.cancel();
    sourceTimer?.cancel();
    ++epoch;
    WidgetsBinding.instance.removeObserver(this);
    if (widget.standalone) menu.setMethodCallHandler(null);
    scroll.dispose();
    draft.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.resumed) {
      if (visible) return;
      visible = true;
      unawaited(connect());
    } else {
      reconnect?.cancel();
      ++epoch;
      setState(() {
        visible = false;
        forgetSource();
        clearReview();
        answer = null;
        instance = null;
        target = null;
        models = [];
        jobs = [];
        busy = false;
      });
    }
  }

  Future<Map> request(Map<String, Object?> command, int n) async {
    final id = instance;
    final data = jsonDecode(
      await widget.call(widget.profile, id, jsonEncode(command)),
    );
    if (!current(n) ||
        data is! Map ||
        data['version'] != 1 ||
        data['instance'] is! String ||
        id != null && data['instance'] != id ||
        data['error'] != null) {
      throw StateError('unconfirmed');
    }
    return data;
  }

  void modelSnapshot(Map? local) {
    // A short probe may overlap a status snapshot without replacing the model.
    if (local?['state'] == 'changing') return;
    final previous = modelInstance;
    localState = local?['state'] as String? ?? 'absent';
    modelInstance = local?['instance_id'] as String?;
    if (previous != null &&
        previous != modelInstance &&
        target?.startsWith('local-') == true) {
      target = null;
      models = [];
      if (!renewing) clearReview();
    }
    if (renewing &&
        previous != modelInstance &&
        (review?['target'] as String?)?.startsWith('local-') == true) {
      clearReview();
    }
  }

  void snapshot(Map s) {
    modelSnapshot(s['local'] as Map?);
    jobs = (s['jobs'] as List).cast<Map>();
    if (!jobs.any((j) => j['id'] == answerJob && j['phase'] == 'done')) {
      answer = null;
      answerJob = null;
    }
    paused = s['suspended'] == true;
    owned = s['owned'] == true;
    if (renewing && !jobs.any((j) => j['id'] == review?['job'] && expired(j))) {
      clearReview();
    }
    // Across daemon incarnations, only the reserved id is compared locally.
    // Never present the old confirmation token to a replacement process.
    if (!busy) matchReservation();
  }

  void restoreMarker() {
    if (pending != null) return;
    final tag = receipts?.pending();
    if (tag != null) {
      pending = (instance: null, ticket: null, job: null, marker: tag);
    }
  }

  bool matchReservation() {
    final record = pending;
    if (record == null) return false;
    for (final row in jobs) {
      final id = row['id'];
      if (id is! String || id.isEmpty) continue;
      if (record.job != null
          ? id == record.job
          : record.marker != null &&
                receipts?.matches(record.marker!, id) == true) {
        found(id);
        return true;
      }
    }
    return false;
  }

  void settle({required bool clearDraft}) {
    final tag = pending?.marker;
    if (tag != null) {
      try {
        receipts!.clear(tag);
      } catch (_) {
        receiptFailure = true;
        clearReview();
        return;
      }
    }
    pending = null;
    if (clearDraft) {
      forgetSource();
      draft.clear();
    }
    clearReview();
    try {
      restoreMarker();
    } catch (_) {
      receiptFailure = true;
    }
  }

  void found(String job) {
    // A restored marker never owns a new draft in this process.
    settle(clearDraft: pending?.ticket != null);
    notice = '已找回原任务 $job，没有重复提交。';
  }

  // Only read back a receipt after a lost acknowledgement. A ticket is
  // scoped to the original service incarnation and is never submitted twice.
  Future<void> reconcile(int n) async {
    final record = pending;
    if (record == null || checking || !current(n)) return;
    if (matchReservation()) {
      setState(() {});
      return;
    }
    if (record.ticket == null || record.instance != instance) return;
    setState(() => checking = true);
    try {
      final frame = await request({
        'op': 'receipt',
        'ticket': record.ticket,
      }, n);
      if (!current(n) || record != pending) return;
      final job = frame['value']['job'];
      if (job is String &&
          job.isNotEmpty &&
          (record.job == null || record.job == job)) {
        setState(() => found(job));
      }
    } catch (_) {
      // The approval remains locked if lookup is inconclusive.
    } finally {
      if (current(n)) setState(() => checking = false);
    }
  }

  Future<void> connect({
    bool automatic = false,
    bool prepareDraft = false,
  }) async {
    if (!mounted || !visible) return;
    reconnect?.cancel();
    if (!automatic) attempts = 0;
    final n = ++epoch;
    setState(() {
      instance = null;
      forgetSource();
      clearReview();
      localState = 'absent';
      modelInstance = null;
      answerJob = null;
      answer = null;
      checking = false;
      busy = false;
      notice = '正在连接本机后台…';
      target = null;
      models = [];
      jobs = [];
      receiptFailure = false;
    });
    try {
      if (widget.receiptDirectory case final directory?) {
        try {
          final root = await directory();
          if (!current(n)) return;
          receipts = DaemonReceipts(root, widget.profile);
          restoreMarker();
        } catch (_) {
          if (!current(n)) return;
          receiptFailure = true;
        }
      }
      var reply = await request({'op': 'status'}, n);
      if (!current(n)) return;
      setState(() {
        instance = reply['instance'] as String;
        notice = null;
        snapshot(reply['value'] as Map);
      });
      if (pending != null) {
        await reconcile(n);
      } else if (prepareDraft && !receiptFailure && notice == null) {
        await importSource(false);
      }
      while (current(n)) {
        final seq = int.parse(reply['value']['sequence'] as String);
        reply = await request({
          'op': 'changes',
          'after': seq,
          'wait_ms': 12000,
        }, n);
        if (current(n)) {
          attempts = 0;
          setState(() => snapshot(reply['value'] as Map));
        }
      }
    } catch (_) {
      if (current(n)) {
        setState(() {
          ++epoch;
          forgetSource();
          instance = null;
          clearReview();
          answer = null;
          models = [];
          jobs = [];
          busy = false;
          target = null;
          checking = false;
          if (attempts < delays.length) {
            final seconds = delays[attempts++];
            notice = '连接中断，$seconds 秒后重连。不会重发任务。';
            final saved = epoch;
            reconnect = Timer(Duration(seconds: seconds), () {
              if (current(saved) && visible) {
                unawaited(connect(automatic: true));
              }
            });
          } else {
            notice = '暂时无法连接，请确认后台已启动后手动重连。';
          }
        });
      }
    }
  }

  Future<void> act(Map<String, Object?> cmd) async {
    if (!mounted || !visible || busy || instance == null) return;
    if (cmd['op'] == 'preview' &&
        target?.startsWith('local-') != true &&
        ModelNeed.requiresLocal(draft.text)) {
      setState(() => notice = ModelNeed.privateNotice);
      return;
    }
    if ((pending != null || receiptFailure) &&
        const {
          'confirm',
          'preview',
          'preview_renewal',
          'approve_renewal',
        }.contains(cmd['op'])) {
      return;
    }
    if (cmd['op'] == 'confirm' || cmd['op'] == 'approve_renewal') {
      if (review == null ||
          cmd['ticket'] != review!['ticket'] ||
          renewing != (cmd['op'] == 'approve_renewal') ||
          (renewing && cmd['job'] != review!['job'])) {
        return;
      }
    }
    final n = epoch;
    setState(() {
      busy = true;
      notice = null;
      answer = null;
    });
    try {
      final source = imported;
      if (source != null &&
          (cmd['op'] == 'preview' || cmd['op'] == 'confirm')) {
        final valid = await verifySource(source, n);
        if (!current(n)) return;
        if (!valid ||
            imported != source ||
            !source.current() ||
            source.text != draft.text ||
            (cmd['op'] == 'preview' ? cmd['text'] : review?['text']) !=
                source.text.trim()) {
          forgetSource();
          notice = '来源或权限已变化，已清除带入的文本。本次未提交。';
          return;
        }
      }
      if (cmd['op'] == 'confirm') {
        if (review == null ||
            cmd['ticket'] != review!['ticket'] ||
            review!['target'] != target ||
            review!['text'] != draft.text.trim()) {
          return;
        }
        final job = review!['job'] as String?;
        String? tag;
        if (widget.receiptDirectory != null) {
          try {
            tag = receipts!.reserve(job!);
          } catch (_) {
            clearReview();
            receiptFailure = true;
            notice = '无法保存核对标记或已有提交待核对。本次未提交，请重新连接。';
            return;
          }
        }
        pending = (
          instance: instance!,
          ticket: cmd['ticket'] as String,
          job: job,
          marker: tag,
        );
      }
      final response = await request(cmd, n);
      if (!current(n)) return;
      final v = response['value'];
      switch (cmd['op']) {
        case 'wake_model':
        case 'release_model':
          modelSnapshot(v as Map);
          models = [];
          target = null;
          clearReview();
          notice = localState == 'ready' ? '本机模型已启动。' : '空闲模型已释放。';
        case 'models':
          models = (v as List).cast<Map>();
          target = null;
          if (models.isEmpty) notice = '后台未连接可用模型。';
        case 'preview':
          if (v['target'] != target ||
              v['text'] != draft.text.trim() ||
              v['limit'] != limit ||
              v['codex'] != codex ||
              (widget.receiptDirectory != null && v['job'] == null) ||
              (v['job'] != null &&
                  (v['job'] is! String || (v['job'] as String).isEmpty)) ||
              v['ticket'] is! String) {
            throw StateError('stale preview');
          }
          present(v as Map, renewal: false);
        case 'preview_renewal':
          final original = jobs
              .where((j) => j['id'] == cmd['job'] && expired(j))
              .firstOrNull;
          if (original == null ||
              v['job'] != original['id'] ||
              v['codex'] != original['codex'] ||
              v['priority'] != original['priority'] ||
              v['text'] is! String ||
              (v['text'] as String).trim().isEmpty ||
              v['name'] is! String ||
              v['ticket'] is! String ||
              v['target'] is! String ||
              !const {64, 128, 256, 512}.contains(v['limit']) ||
              (original['device'] == true
                  ? !owned ||
                        !v['target'].startsWith('peer-') ||
                        ModelNeed.requiresLocal(v['text'])
                  : !v['target'].startsWith('local-'))) {
            throw StateError('stale renewal');
          }
          present(v as Map, renewal: true);
        case 'approve_renewal':
          if (v['job'] != cmd['job']) throw StateError('wrong receipt');
          clearReview();
          notice = paused ? '原任务已重新排队，全局调度仍暂停。' : '原任务已重新排队。';
        case 'check_device':
          if (v['job'] != cmd['job']) throw StateError('wrong job');
          notice = switch (v['phase']) {
            'done' => '已核对原设备回执，可查看回答。',
            'failed' || 'cancelled' => '原任务已结束，未重新提交。',
            _ => '原设备尚未确认结果。稍后可再次查询。',
          };
        case 'discard':
          clearReview();
        case 'confirm':
          if (v['job'] is! String ||
              (pending?.job != null && pending!.job != v['job'])) {
            throw StateError('missing receipt');
          }
          settle(clearDraft: true);
          notice = '已加入后台队列。关闭客户端不会取消已提交的请求。';
        case 'answer':
          if (v['job'] != cmd['job'] || v['answer'] is! String) {
            throw StateError('wrong receipt');
          }
          answerJob = cmd['job'] as String;
          answer = v['answer'] as String;
      }
    } catch (_) {
      if (current(n)) {
        clearReview();
        if (cmd['op'] == 'confirm') {
          await reconcile(n);
        } else if (cmd['op'] == 'approve_renewal') {
          notice = '无法确认重新排队结果。请核对原编号，未重发。';
        } else if (cmd['op'] == 'check_device') {
          notice = '未能从原设备确认结果。请检查连接和授权，不会重发任务。';
        } else if (cmd['op'] == 'preview_renewal') {
          notice = '请确认原模型、配对和引擎仍可用，且任务尚未派发。';
        } else if (cmd['op'] == 'release_model') {
          notice = '模型正在使用或状态已变更，未确认释放。';
        } else {
          notice = '无法核对请求，请检查后台状态和授权。';
        }
      }
    } finally {
      if (current(n)) {
        setState(() => busy = false);
        if (scroll.hasClients &&
            (review != null || answer != null || notice != null)) {
          scroll.jumpTo(0);
        }
      }
    }
  }

  String modelName(String name) {
    final digest = name.split(' · ').last;
    final label = ownedModelLabel(digest);
    return label == '未识别的模型'
        ? name
        : '$label · ${name.substring(0, name.length - digest.length)}${digest.substring(0, 8)}';
  }

  PersonalTask task(Map job) => PersonalTask.daemon(
    profile: widget.profile,
    id: job['id'] as String,
    phase: job['phase'] as String,
    issue: job['issue'] as String?,
  );

  Future<void> leave() async {
    if (busy) return;
    if (draft.text.isNotEmpty || pending != null) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('断开独立服务？'),
          content: Text(
            pending?.marker == null
                ? '草稿和本次核对提示会清除，已接收的任务仍会继续。'
                : '草稿会清除。下次连接同一资料目录时会核对原任务，已接收的任务仍会继续。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('返回'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('断开连接'),
            ),
          ],
        ),
      );
      if (discard != true || !mounted) return;
    }
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: widget.standalone,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && !widget.standalone) unawaited(leave());
    },
    child: Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leading: widget.standalone
            ? null
            : BackButton(onPressed: busy ? null : leave),
        title: const Text('独立后台'),
        actions: [
          IconButton(
            tooltip: '重新连接',
            onPressed: busy ? null : connect,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: !visible
          ? const SizedBox.shrink()
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: ListView(
                  controller: scroll,
                  padding: const EdgeInsets.all(22),
                  children: [
                    Text(
                      instance == null
                          ? '仅连接本机独立服务'
                          : '已连接 · ${jobs.where((j) => j["phase"] == "running").length} 执行中 · ${jobs.where((j) => j["phase"] == "queued").length} 排队中',
                    ),
                    const Text('退出窗口后，已提交任务继续执行。'),
                    if (imported != null && target == null)
                      const Text('已带入工作台草稿。请选择执行位置，核对正文后再批准。'),
                    if (notice != null) Text(notice!),
                    if (receiptFailure)
                      const Text('无法核对客户端资料目录，已暂停新提交。请检查后重新连接。'),
                    if (busy) const LinearProgressIndicator(),
                    if (instance != null) ...[
                      if (pending != null && !busy) ...[
                        const Text('上次提交结果待核对，请先查看原任务。不会自动重发。'),
                        if (pending!.job case final id?)
                          SelectableText('原任务编号 $id')
                        else if (pending!.marker != null)
                          const Text('上次关闭前未收到回执。正在用本机标记比对任务列表，暂未找到不代表提交失败。'),
                        Wrap(
                          children: [
                            if (pending!.instance == instance)
                              TextButton(
                                onPressed: checking
                                    ? null
                                    : () => reconcile(epoch),
                                child: const Text('核对原提交'),
                              ),
                            TextButton(
                              onPressed: checking || receiptFailure
                                  ? null
                                  : () => setState(() {
                                      settle(clearDraft: true);
                                      if (!receiptFailure) {
                                        notice = '已清除此处草稿，原任务如已接收仍会继续。';
                                      }
                                    }),
                              child: const Text('清除草稿并结束核对'),
                            ),
                          ],
                        ),
                      ],
                      if (localState == 'unconfirmed')
                        const Text('模型状态待核对，请先检查服务。不会自动重启模型。'),
                      Wrap(
                        spacing: 8,
                        children: [
                          if (localState == 'idle')
                            TextButton(
                              onPressed: busy
                                  ? null
                                  : () => act({'op': 'wake_model'}),
                              child: const Text('启动本机模型'),
                            )
                          else if (const {
                            'ready',
                            'attached',
                          }.contains(localState))
                            TextButton(
                              onPressed: busy || review != null
                                  ? null
                                  : () => act({
                                      'op': 'models',
                                      'include_owned': false,
                                    }),
                              child: const Text('本机模型'),
                            ),
                          if (localState == 'ready' && modelInstance != null)
                            TextButton(
                              onPressed: busy || review != null
                                  ? null
                                  : () => act({
                                      'op': 'release_model',
                                      'instance_id': modelInstance,
                                    }),
                              child: const Text('释放空闲模型'),
                            ),
                          if (owned)
                            TextButton(
                              onPressed: busy || review != null
                                  ? null
                                  : () => act({
                                      'op': 'models',
                                      'include_owned': true,
                                    }),
                              child: const Text('查看已配对设备'),
                            ),
                          TextButton(
                            onPressed: busy
                                ? null
                                : () => act({
                                    'op': paused ? 'resume' : 'suspend',
                                  }),
                            child: Text(paused ? '恢复调度' : '暂停领取新任务'),
                          ),
                        ],
                      ),
                      if (models.isNotEmpty)
                        DropdownButton<String>(
                          isExpanded: true,
                          value: target,
                          hint: const Text('选择执行位置'),
                          items: [
                            for (final m in models)
                              DropdownMenuItem(
                                value: m['target'] as String,
                                enabled: m['available'] == true,
                                child: Text(
                                  '${modelName(m["name"] as String)}${m["available"] == true ? "" : " · 不可用"}',
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: busy || review != null
                              ? null
                              : (v) => setState(() => target = v),
                        ),
                      if (target != null &&
                          review == null &&
                          pending == null &&
                          !receiptFailure) ...[
                        if (widget.workbench != null &&
                            draft.text.isEmpty &&
                            !widget.standalone)
                          Wrap(
                            spacing: 8,
                            children: [
                              TextButton.icon(
                                key: const ValueKey('daemon-workbench-draft'),
                                icon: const Icon(Icons.input),
                                onPressed: busy
                                    ? null
                                    : () => importSource(false),
                                label: const Text('带入工作台草稿'),
                              ),
                              TextButton(
                                key: const ValueKey('daemon-workbench-excerpt'),
                                onPressed: busy
                                    ? null
                                    : () => importSource(true),
                                child: const Text('带入草稿和手动勾选的问答'),
                              ),
                            ],
                          ),
                        if (imported case final source?) ...[
                          Text(
                            source.count == 0
                                ? '仅带入草稿，未附加历史。'
                                : '附加了手动勾选的 ${source.count} 轮本机问答。',
                          ),
                          const Text('核对时会把下方全文交给所选本机后台。批准后会单独保存，不随工作台草稿删除。'),
                          TextButton(
                            onPressed: busy
                                ? null
                                : () => setState(forgetSource),
                            child: const Text('移除带入内容'),
                          ),
                        ],
                        TextField(
                          controller: draft,
                          enabled: !busy,
                          readOnly: imported != null,
                          minLines: 2,
                          maxLines: 5,
                          decoration: InputDecoration(
                            labelText: imported == null
                                ? '单次文本任务，不附带历史或项目文件'
                                : '已选工作台文本 · 只读',
                          ),
                          onChanged: (_) => setState(() {}),
                        ),
                        DropdownButton<int>(
                          key: const ValueKey('daemon-output-limit'),
                          value: limit,
                          items: [
                            for (final count in [64, 128, 256, 512])
                              DropdownMenuItem(
                                value: count,
                                child: Text('最多输出 $count tokens'),
                              ),
                          ],
                          onChanged: busy
                              ? null
                              : (v) {
                                  if (v != null) setState(() => limit = v);
                                },
                        ),
                        if (const bool.fromEnvironment('ORANGE_CODEX_PREVIEW'))
                          SwitchListTile(
                            value: codex,
                            title: const Text('本轮使用 Codex'),
                            onChanged: busy
                                ? null
                                : (v) => setState(() => codex = v),
                          ),
                        FilledButton(
                          onPressed: busy || draft.text.trim().isEmpty
                              ? null
                              : () => act({
                                  'op': 'preview',
                                  'text': draft.text.trim(),
                                  'target': target,
                                  'codex': codex,
                                  'limit': limit,
                                }),
                          child: const Text('核对目标与正文'),
                        ),
                      ],
                      if (review case final r?) ...[
                        if (renewing) ...[
                          SelectableText('重新核对原任务 ${r["job"]}'),
                          Text(
                            '仅批准未派发的原任务。保留${r["priority"] == true ? "优先" : "普通"}顺序，调度暂停状态不变。',
                          ),
                        ],
                        Text(
                          '${modelName(r["name"] as String)} · ${r["codex"] == true ? "Codex" : "Orange"} · 最多 ${r["limit"]} tokens',
                        ),
                        SelectableText(r['text'] as String),
                        if (widget.receiptDirectory != null && !renewing)
                          const Text(
                            '批准后客户端暂存任务编号的摘要，收到回执即清除。可在重开后核对，不保存正文或授权票据。',
                          ),
                        if (imported != null && !renewing)
                          const Text('批准后独立后台将保存此副本。原工作台输入保留，不会在工作台重复执行。'),
                        Text(
                          (r['target'] as String).startsWith('peer-')
                              ? '批准后 15 分钟内，最多向这台自有设备发送一次上方文本。'
                              : '批准后 15 分钟内，最多在本机启动一次推理。',
                        ),
                        Wrap(
                          children: [
                            TextButton(
                              onPressed: busy
                                  ? null
                                  : () => act({
                                      'op': 'discard',
                                      'ticket': r['ticket'],
                                    }),
                              child: const Text('返回修改'),
                            ),
                            FilledButton(
                              onPressed: busy
                                  ? null
                                  : () => act({
                                      'op': r['renewal'] == true
                                          ? 'approve_renewal'
                                          : 'confirm',
                                      if (r['renewal'] == true) 'job': r['job'],
                                      'ticket': r['ticket'],
                                    }),
                              child: Text(renewing ? '批准原任务重新排队' : '仅批准这次后台执行'),
                            ),
                          ],
                        ),
                      ],
                      const Divider(),
                      if (answer != null) SelectableText(answer!),
                      if (jobs.isEmpty) const Text('暂无后台任务'),
                      for (final j in jobs)
                        ListTile(
                          title: Text(
                            '${task(j).stage.label} · ${j["device"] == true ? ownedModelLabel(j["model"] as String) : "本机"}',
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${task(j).label} · ${j["codex"] == true ? "Codex" : "Orange"} · ${j["id"]}',
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (expired(j)) ...[
                                const Text('授权已失效，未派发。请重新核对原内容和当前路径。'),
                                TextButton(
                                  key: ValueKey('daemon-renew-${j["id"]}'),
                                  onPressed:
                                      busy ||
                                          pending != null ||
                                          review != null ||
                                          (!owned && j['device'] == true)
                                      ? null
                                      : () => act({
                                          'op': 'preview_renewal',
                                          'job': j['id'],
                                        }),
                                  child: const Text('核对原任务'),
                                ),
                              ] else if (const {
                                'paused',
                                'queued',
                              }.contains(j['phase']))
                                Wrap(
                                  children: [
                                    for (final action in [
                                      if (j['phase'] == 'queued')
                                        ('pause', '暂停')
                                      else
                                        ('resume', '继续'),
                                      if (j['priority'] == true)
                                        ('normal', '恢复顺序')
                                      else
                                        ('prioritize', '优先执行'),
                                    ])
                                      TextButton(
                                        onPressed: busy
                                            ? null
                                            : () => act({
                                                'op': 'control',
                                                'job': j['id'],
                                                'action': action.$1,
                                              }),
                                        child: Text(action.$2),
                                      ),
                                  ],
                                ),
                              if (j['phase'] == 'unknown') ...[
                                const Text('未确认结果，不能自动重试。'),
                                if (j['device'] == true && owned)
                                  TextButton(
                                    key: ValueKey('daemon-query-${j["id"]}'),
                                    onPressed: busy || review != null
                                        ? null
                                        : () => act({
                                            'op': 'check_device',
                                            'job': j['id'],
                                          }),
                                    child: const Text('向原设备查询回执'),
                                  )
                                else if (j['device'] == true)
                                  const Text('后台未启用自有设备连接。'),
                              ],
                            ],
                          ),
                          trailing: j['phase'] == 'done'
                              ? TextButton(
                                  onPressed: busy
                                      ? null
                                      : () => act({
                                          'op': 'answer',
                                          'job': j['id'],
                                        }),
                                  child: const Text('查看回答'),
                                )
                              : const {
                                  'running',
                                  'queued',
                                  'paused',
                                }.contains(j['phase'])
                              ? TextButton(
                                  onPressed: busy
                                      ? null
                                      : () => act({
                                          'op': 'control',
                                          'action': 'cancel',
                                          'job': j['id'],
                                        }),
                                  child: const Text('请求取消'),
                                )
                              : null,
                        ),
                    ],
                  ],
                ),
              ),
            ),
    ),
  );
}
