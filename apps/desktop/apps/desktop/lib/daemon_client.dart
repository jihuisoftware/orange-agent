// An explicit client connection never opens the daemon's SQLite profile.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'studio_routing.dart';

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
    this.standalone = true,
  });
  final bool standalone;
  final String profile;
  final DaemonCall call;
  @override
  State<DaemonClient> createState() => _Client();
}

class _Client extends State<DaemonClient> with WidgetsBindingObserver {
  static const menu = MethodChannel('orange_agent/background');
  final draft = TextEditingController();
  int epoch = 0;
  Timer? reconnect;
  static const delays = [1, 2, 4, 8, 15, 30];
  int attempts = 0;
  String localState = 'absent';
  String? modelInstance;
  ({String instance, String ticket})? pending;
  bool checking = false;
  String? answerJob;
  bool busy = false,
      paused = false,
      visible = true,
      owned = false,
      codex = false;
  String? instance, notice, answer, target;
  Map? review;
  List<Map> jobs = [], models = [];
  bool current(int n) => mounted && n == epoch;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.standalone) {
      menu.setMethodCallHandler((call) async {
        if (call.method == 'prepareQuit') return draft.text.isEmpty;
        if (call.method == 'hidden' || call.method == 'visible') return true;
        return false;
      });
    }
    unawaited(connect());
  }

  @override
  void didUpdateWidget(covariant DaemonClient oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.profile != oldWidget.profile) {
      ++epoch;
      reconnect?.cancel();
      pending = null;
      draft.clear();
      codex = false;
      review = null;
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
    ++epoch;
    WidgetsBinding.instance.removeObserver(this);
    if (widget.standalone) menu.setMethodCallHandler(null);
    draft.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.inactive) return;
    if (state == AppLifecycleState.resumed) {
      if (visible) return;
      visible = true;
      unawaited(connect());
    } else {
      reconnect?.cancel();
      ++epoch;
      setState(() {
        visible = false;
        review = null;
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
      review = null;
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
  }

  // Only read back a receipt after a lost acknowledgement. A ticket is
  // scoped to the original service incarnation and is never submitted twice.
  Future<void> reconcile(int n) async {
    final record = pending;
    if (record == null ||
        checking ||
        !current(n) ||
        record.instance != instance) {
      return;
    }
    setState(() => checking = true);
    try {
      final frame = await request({
        'op': 'receipt',
        'ticket': record.ticket,
      }, n);
      if (!current(n) || record != pending) return;
      final job = frame['value']['job'];
      if (job is String && job.isNotEmpty) {
        setState(() {
          pending = null;
          draft.clear();
          review = null;
          notice = '已找回原任务 $job，没有重复提交。';
        });
      }
    } catch (_) {
      // The approval remains locked if lookup is inconclusive.
    } finally {
      if (current(n)) setState(() => checking = false);
    }
  }

  Future<void> connect({bool automatic = false}) async {
    if (!mounted || !visible) return;
    reconnect?.cancel();
    if (!automatic) attempts = 0;
    final n = ++epoch;
    setState(() {
      instance = null;
      review = null;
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
    });
    try {
      var reply = await request({'op': 'status'}, n);
      if (!current(n)) return;
      setState(() {
        instance = reply['instance'] as String;
        snapshot(reply['value'] as Map);
        notice = null;
      });
      if (pending != null) await reconcile(n);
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
          instance = null;
          review = null;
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
    if (pending != null && const {'confirm', 'preview'}.contains(cmd['op'])) {
      return;
    }
    final n = epoch;
    if (cmd['op'] == 'confirm') {
      pending = (instance: instance!, ticket: cmd['ticket'] as String);
    }
    setState(() {
      busy = true;
      notice = null;
      answer = null;
    });
    try {
      final response = await request(cmd, n);
      if (!current(n)) return;
      final v = response['value'];
      switch (cmd['op']) {
        case 'wake_model':
        case 'release_model':
          modelSnapshot(v as Map);
          models = [];
          target = null;
          review = null;
          notice = localState == 'ready' ? '本机模型已启动。' : '空闲模型已释放。';
        case 'models':
          models = (v as List).cast<Map>();
          target = null;
          if (models.isEmpty) notice = '后台未连接可用模型。';
        case 'preview':
          if (v['target'] != target ||
              v['text'] != draft.text.trim() ||
              v['limit'] != 256 ||
              v['codex'] != codex ||
              v['ticket'] is! String) {
            throw StateError('stale preview');
          }
          review = v as Map;
        case 'discard':
          review = null;
        case 'confirm':
          if (v['job'] is! String) throw StateError('missing receipt');
          pending = null;
          draft.clear();
          review = null;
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
        review = null;
        if (cmd['op'] == 'confirm') {
          await reconcile(n);
        } else if (cmd['op'] == 'release_model') {
          notice = '模型正在使用或状态已变更，未确认释放。';
        } else {
          notice = '无法核对请求，请检查后台状态和授权。';
        }
      }
    } finally {
      if (current(n)) setState(() => busy = false);
    }
  }

  String modelName(String name) {
    final digest = name.split(' · ').last;
    final label = ownedModelLabel(digest);
    return label == '未识别的模型'
        ? name
        : '$label · ${name.substring(0, name.length - digest.length)}${digest.substring(0, 8)}';
  }

  String phase(String state) =>
      const {
        'queued': '排队中',
        'running': '执行中',
        'paused': '已暂停',
        'stopping': '正在停止',
        'done': '已完成',
        'failed': '失败',
        'cancelled': '已取消',
        'unknown': '结果待核对',
      }[state] ??
      '状态待核对';

  Future<void> leave() async {
    if (busy) return;
    if (draft.text.isNotEmpty || pending != null) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('断开独立服务？'),
          content: const Text('草稿和待核对提示会清除，已接收的任务仍会继续。'),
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
                  padding: const EdgeInsets.all(22),
                  children: [
                    Text(
                      instance == null
                          ? '仅连接本机独立服务'
                          : '已连接 · ${jobs.where((j) => j["phase"] == "running").length} 执行中 · ${jobs.where((j) => j["phase"] == "queued").length} 排队中',
                    ),
                    const Text('退出窗口后，已提交任务继续执行。'),
                    if (notice != null) Text(notice!),
                    if (busy) const LinearProgressIndicator(),
                    if (instance != null) ...[
                      if (pending != null && !busy) ...[
                        const Text('上次提交结果待核对，请先查看原任务。不会自动重发。'),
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
                              onPressed: checking
                                  ? null
                                  : () => setState(() {
                                      pending = null;
                                      draft.clear();
                                      notice = '已清除此处草稿，原任务如已接收仍会继续。';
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
                          pending == null) ...[
                        TextField(
                          controller: draft,
                          enabled: !busy,
                          minLines: 2,
                          maxLines: 5,
                          decoration: const InputDecoration(
                            labelText: '单次文本任务，不附带历史或项目文件',
                          ),
                          onChanged: (_) => setState(() {}),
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
                                  'limit': 256,
                                }),
                          child: const Text('核对目标与正文'),
                        ),
                      ],
                      if (review case final r?) ...[
                        Text(
                          '${modelName(r["name"] as String)} · ${r["codex"] == true ? "Codex" : "Orange"} · 最多 256 tokens',
                        ),
                        SelectableText(r['text'] as String),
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
                                      'op': 'confirm',
                                      'ticket': r['ticket'],
                                    }),
                              child: const Text('仅批准这次后台执行'),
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
                            '${phase(j["phase"] as String)} · ${j["device"] == true ? ownedModelLabel(j["model"] as String) : "本机"}',
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${j["codex"] == true ? "Codex" : "Orange"} · ${j["id"]}',
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (const {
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
                              if (j['phase'] == 'unknown')
                                const Text('未确认结果，不能自动重试。'),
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
