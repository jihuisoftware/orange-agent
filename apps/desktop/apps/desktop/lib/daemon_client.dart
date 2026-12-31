// An explicit client connection never opens the daemon's SQLite profile.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';

import 'studio_routing.dart';
import 'daemon_receipts.dart';
import 'daemon_models.dart';
import 'digest_panel.dart';
import 'daemon_missions.dart';
import 'daemon_health.dart';
import 'mission_export.dart';
import 'personal_task.dart';
import 'personal_identity.dart' show PersonalExcerpt;

import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart'
    show StudioServiceSource, StudioServiceLink, studioServiceRequestV2;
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
    this.studioHost,
    this.source,
    this.focus,
    this.toWorkspaceDraft,
  });
  final bool standalone;
  // One explicit workbench handoff. Reconnection is always read-only.
  final bool prepareDraft;
  final String? studioHost;
  final StudioServiceSource? Function(bool history)? source;
  final StudioServiceLink? focus;
  final bool Function(String text)? toWorkspaceDraft;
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
  StudioServiceSource? bound;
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
  bool missions = false;
  DaemonHealth? health;
  bool get renewing => review?['renewal'] == true;
  DispatchProgress progress(Map job) =>
      DispatchProgress(job['phase'] as String, job['issue'] as String?);
  bool expired(Map job) => progress(job).review;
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

  List<Map> jobs = [];
  List<DaemonModel> models = [];
  RoutePreference preference = RoutePreference.task;
  ModelNeed get need => DaemonModel.need(draft.text, limit);
  DaemonModel? get selected =>
      models.where((m) => m.target == target).firstOrNull;
  bool current(int n) => mounted && n == epoch;

  void forgetSource() {
    sourceTimer?.cancel();
    bound = null;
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
    final origin = widget.source?.call(history);
    if (widget.studioHost != null && origin == null) {
      setState(() => notice = '请先在工作台保存草稿并核对来源。');
      return;
    }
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
      bound = origin;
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
        widget.focus != oldWidget.focus ||
        widget.studioHost != oldWidget.studioHost ||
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
    final host = widget.studioHost;
    final focus = widget.focus;
    final isStatus = command['op'] == 'status' || command['op'] == 'changes';
    final source = command['op'] == 'preview' || command['op'] == 'confirm'
        ? bound
        : null;
    if (focus != null &&
        (host == null ||
            DaemonReceipts.scopeFor(widget.profile) != focus.scope)) {
      throw StateError('Original service profile required');
    }
    final raw = jsonEncode(command);
    final data = jsonDecode(
      host != null && (isStatus || source != null || focus != null)
          ? await studioServiceRequestV2(
              handle: host,
              profile: widget.profile,
              instance: id,
              commandJson: raw,
              source: source,
              focus: focus?.tag,
            )
          : await widget.call(widget.profile, id, raw),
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
    health = health?.withModel(localState);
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
    health = DaemonHealth.fromStatus(s);
    jobs = (s['jobs'] as List).cast<Map>();
    if (!jobs.any((j) => j['id'] == answerJob && j['phase'] == 'done')) {
      answer = null;
      answerJob = null;
    }
    paused = s['suspended'] == true;
    owned = s['owned'] == true;
    missions = s['missions'] == true;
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
    } catch (error) {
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
          if (error is BridgeError &&
              {
                'STUDIO_LOCKED',
                'STUDIO_SERVICE_DENIED',
                'STUDIO_CHANGED',
                'STALE_HOST_HANDLE',
              }.contains(error.code)) {
            notice = '无法核对原会话或后台权限，已停止连接。';
          } else if (attempts < delays.length) {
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
    if (cmd['op'] == 'preview' &&
        (selected == null || selected!.restriction(need) != null)) {
      setState(() => notice = '执行位置或输出上限已不可用，请重新选择。');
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
          final previous = selected;
          models = [];
          target = null;
          models = DaemonModel.directory(
            v as List,
            includeOwned: cmd['include_owned'] == true,
          );
          target = previous?.retainIn(models);
          if (previous != null && target == null) {
            notice = '原模型或授权已变化，请重新选择。未切换到其他设备。';
          } else if (models.isEmpty) {
            notice = '后台未连接可用模型。';
          }
        case 'preview':
          if (v['target'] != target ||
              selected == null ||
              selected!.name != v['name'] ||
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
    } catch (error) {
      if (current(n)) {
        clearReview();
        if (error is BridgeError &&
            {
              'STUDIO_SERVICE_NOT_SENT',
              'AGENT_TASK_PENDING',
              'STUDIO_SERVICE_PENDING',
            }.contains(error.code)) {
          // Rust only emits these errors before writing to the daemon socket.
          if (cmd['op'] == 'confirm') settle(clearDraft: false);
          notice = error.code == 'AGENT_TASK_PENDING'
              ? '请先在项目助手核对未完成的步骤。'
              : error.code == 'STUDIO_SERVICE_PENDING'
              ? '这份草稿已有独立后台任务，请在原会话核对。未重复提交。'
              : '来源、授权或预览已变化，未提交。请返回工作台核对。';
        } else if (cmd['op'] == 'confirm') {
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

  Future<void> deliver({String? extension}) async {
    final text = answer, job = answerJob, owner = instance, n = epoch;
    if (!visible ||
        busy ||
        review != null ||
        owner == null ||
        text == null ||
        job == null) {
      return;
    }
    bool live() =>
        current(n) &&
        visible &&
        instance == owner &&
        answer == text &&
        answerJob == job &&
        jobs.any((row) => row['id'] == job && row['phase'] == 'done');
    if (!live()) return;
    Future<String?> reload() async {
      if (!live()) return null;
      final reply = await request({'op': 'answer', 'job': job}, n);
      final value = reply['value'] as Map;
      if (!live() || value['job'] != job) return null;
      return value['answer'] as String?;
    }

    setState(() {
      busy = true;
      notice = null;
    });
    var stale = false;
    try {
      if (extension != null) {
        final outcome = await FinalExport.saveServiceAnswer(
          shown: text,
          extension: extension,
          current: live,
          reload: reload,
        );
        if (!current(n)) return;
        stale = outcome == FinalExport.stale;
        notice = switch (outcome) {
          FinalExport.saved => '回答已保存为 ${extension.toUpperCase()}。',
          FinalExport.cancelled => null,
          FinalExport.stale => '原回答已变化或不可用，未保存。',
          FinalExport.unknown => '无法确认保存结果。请检查所选位置，不会自动重试。',
        };
      } else {
        final fresh = await reload();
        if (!mounted || !live()) return;
        if (fresh != text) {
          stale = true;
          notice = '未能核对原回答，未复制。';
        } else if (widget.focus == null ||
            widget.toWorkspaceDraft?.call(text) != true) {
          notice = '任务页已有草稿或正在运行，请先处理原任务。';
        } else {
          Navigator.of(context).pop();
        }
      }
    } on FormatException catch (e) {
      if (current(n)) notice = e.message;
    } catch (_) {
      stale = true;
      if (current(n)) notice = '无法核对原后台或交付结果，请检查权限及保存位置。';
    } finally {
      if (current(n)) {
        setState(() {
          if (stale) {
            answer = null;
            answerJob = null;
          }
          busy = false;
        });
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

  Widget directory() {
    final request = need;
    final best = DaemonModel.suggest(models, request, preference);
    final reason = selected?.restriction(request);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (models.length > 1 && review == null)
          Wrap(
            spacing: 6,
            children: [
              for (final p in RoutePreference.values)
                ChoiceChip(
                  selected: p == preference,
                  label: Text(p.title),
                  onSelected: busy
                      ? null
                      : (_) => setState(() => preference = p),
                ),
            ],
          ),
        if (best != null && best != selected && review == null)
          ListTile(
            key: const ValueKey('daemon-recommend'),
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.auto_awesome_outlined),
            title: Text(
              '推荐 · ${modelName(best.name)}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              '${availabilityLabel(best.option)} · ${best.option.contextTokens} tokens · 不计费',
            ),
            enabled: !busy,
            onTap: busy ? null : () => setState(() => target = best.target),
          ),
        DropdownButton<String>(
          isExpanded: true,
          value: target,
          hint: const Text('选择执行位置'),
          items: [
            for (final m in models)
              DropdownMenuItem(
                value: m.target,
                enabled: m.restriction(request) == null,
                child: Text(
                  [modelName(m.name), ?m.restriction(request)].join(' · '),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: busy || review != null
              ? null
              : (v) => setState(() => target = v),
        ),
        if (reason != null) Text(reason),
        if (selected case final m?)
          if (memoryLabel(m.option) case final memory?) Text(memory),
        if (selected case final m? when reason == null)
          Text(
            '${m.option.device == null ? "本机" : "自有设备"} · 不计费 · 上下文 ${m.option.contextTokens} tokens',
          ),
      ],
    );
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
        title: Text(
          widget.focus == null
              ? '独立后台'
              : '独立后台 · ${PersonalTask.serviceLabel(widget.focus!)}',
        ),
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
                    if (instance != null &&
                        widget.focus == null &&
                        health != null)
                      health!.summary(
                        paused: paused,
                        owned: owned,
                        missions: missions,
                        jobs: jobs,
                      )
                    else if (instance != null)
                      const Text('退出窗口后，已提交任务继续执行。'),
                    if (widget.focus == null && instance != null && missions)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          key: const ValueKey('daemon-missions'),
                          icon: const Icon(Icons.groups_outlined),
                          label: const Text('委托后台协作'),
                          onPressed: busy || review != null || pending != null
                              ? null
                              : () {
                                  final link = instance;
                                  if (link == null) return;
                                  Navigator.of(context).push<void>(
                                    MaterialPageRoute(
                                      builder: (_) => DaemonMissions(
                                        profile: widget.profile,
                                        instance: link,
                                        send: widget.call,
                                        owned: owned,
                                        local: const {
                                          'attached',
                                          'ready',
                                        }.contains(localState),
                                      ),
                                    ),
                                  );
                                },
                        ),
                      ),
                    if (widget.focus == null && instance != null)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          key: const ValueKey('daemon-digests'),
                          icon: const Icon(Icons.event_repeat_outlined),
                          onPressed: busy || review != null || pending != null
                              ? null
                              : () => Navigator.of(context).push<void>(
                                  MaterialPageRoute(
                                    builder: (_) => DigestPanel(
                                      profile: widget.profile,
                                      send: widget.call,
                                    ),
                                  ),
                                ),
                          label: const Text('周期资料摘要'),
                        ),
                      ),
                    if (imported != null && target == null)
                      const Text('已带入工作台草稿。请选择执行位置，核对正文后再批准。'),
                    if (notice != null) Text(notice!),
                    if (receiptFailure)
                      const Text('无法核对客户端资料目录，已暂停新提交。请检查后重新连接。'),
                    if (busy) const LinearProgressIndicator(),
                    if (instance != null) ...[
                      if (widget.focus == null && pending != null && !busy) ...[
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
                      if (widget.focus == null && localState == 'unconfirmed')
                        const Text('模型状态待核对，请先检查服务。不会自动重启模型。'),
                      if (widget.focus == null)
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
                      if (models.isNotEmpty) directory(),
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
                          onPressed:
                              busy ||
                                  draft.text.trim().isEmpty ||
                                  selected == null ||
                                  selected!.restriction(need) != null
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
                          const Text(
                            '批准后独立后台单独保存此副本。原会话仅记录任务摘要、进度和输出上限。删除会话不会取消后台任务或删除独立副本。',
                          ),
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
                      if (answer != null) ...[
                        SelectableText(answer!),
                        if (widget.focus != null ||
                            defaultTargetPlatform == TargetPlatform.macOS)
                          const Text('只复制当前回答，操作前会重新核对。保存的文件由你独立管理。'),
                        Wrap(
                          spacing: 8,
                          children: [
                            if (widget.focus != null &&
                                widget.toWorkspaceDraft != null)
                              OutlinedButton(
                                key: const ValueKey('service-answer-draft'),
                                onPressed: busy ? null : () => deliver(),
                                child: const Text('带入空白任务草稿'),
                              ),
                            if (defaultTargetPlatform == TargetPlatform.macOS)
                              for (final ext in FinalExport.formats)
                                OutlinedButton(
                                  key: ValueKey('service-answer-$ext'),
                                  onPressed: busy
                                      ? null
                                      : () => deliver(extension: ext),
                                  child: Text('保存 ${ext.toUpperCase()}'),
                                ),
                          ],
                        ),
                      ],
                      if (jobs.isEmpty)
                        Text(
                          widget.focus == null
                              ? '暂无后台任务'
                              : '尚未找到原任务，请稍后重新核对。不会重新提交。',
                        ),
                      for (final j in jobs)
                        ListTile(
                          title: Text(
                            '${task(j).stage.label} · ${j["device"] == true ? "自有设备 · ${ownedModelLabel(j["model"] as String)}" : "本机"}',
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${task(j).label} · ${j["codex"] == true ? "Codex" : "Orange"}${j["limit"] is int ? " · 上限 ${j["limit"]} tokens" : ""} · ${j["id"]}',
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (progress(j).hint case final hint?) Text(hint),
                              if (expired(j)) ...[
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
                              ] else if (progress(j).canPause ||
                                  progress(j).canResume)
                                Wrap(
                                  children: [
                                    for (final action in [
                                      if (progress(j).canPause)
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
                              : progress(j).canCancel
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
