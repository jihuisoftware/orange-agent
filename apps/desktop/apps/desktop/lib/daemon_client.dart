// An explicit client connection never opens the daemon's SQLite profile.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
  const DaemonClient({super.key, required this.profile, this.call = _request});
  final String profile;
  final DaemonCall call;
  @override
  State<DaemonClient> createState() => _Client();
}

class _Client extends State<DaemonClient> with WidgetsBindingObserver {
  static const menu = MethodChannel('orange_agent/background');
  final draft = TextEditingController();
  int epoch = 0;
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
    menu.setMethodCallHandler((call) async {
      if (call.method == 'prepareQuit') return draft.text.isEmpty;
      if (call.method == 'hidden' || call.method == 'visible') return true;
      return false;
    });
    unawaited(connect());
  }

  @override
  void dispose() {
    ++epoch;
    WidgetsBinding.instance.removeObserver(this);
    menu.setMethodCallHandler(null);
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

  void snapshot(Map s) {
    jobs = (s['jobs'] as List).cast<Map>();
    paused = s['suspended'] == true;
    owned = s['owned'] == true;
  }

  Future<void> connect() async {
    if (!mounted || !visible) return;
    final n = ++epoch;
    setState(() {
      instance = null;
      review = null;
      answer = null;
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
      while (current(n)) {
        final seq = int.parse(reply['value']['sequence'] as String);
        reply = await request({
          'op': 'changes',
          'after': seq,
          'wait_ms': 12000,
        }, n);
        if (current(n)) setState(() => snapshot(reply['value'] as Map));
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
          notice = '后台连接已断开。重新连接后核对原任务，不会自动重发。';
        });
      }
    }
  }

  Future<void> act(Map<String, Object?> cmd) async {
    if (!mounted || !visible || busy || instance == null) return;
    final n = epoch;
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
          draft.clear();
          review = null;
          notice = '已加入后台队列。关闭客户端不会取消已提交的请求。';
        case 'answer':
          if (v['job'] != cmd['job'] || v['answer'] is! String) {
            throw StateError('wrong receipt');
          }
          answer = v['answer'] as String;
      }
    } catch (_) {
      if (current(n)) {
        review = null;
        notice = cmd['op'] == 'confirm'
            ? '提交结果待核对。请刷新原任务，勿重复提交。'
            : '无法核对请求，请检查后台状态和授权。';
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

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Orange Agent · 后台任务'),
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
                  const Text('独立服务模式 · 仅管理当前个人资料。退出此窗口不停止独立服务。'),
                  if (notice != null) Text(notice!),
                  if (busy) const LinearProgressIndicator(),
                  if (instance != null) ...[
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          onPressed: busy || review != null
                              ? null
                              : () => act({
                                  'op': 'models',
                                  'include_owned': false,
                                }),
                          child: const Text('本机模型'),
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
                              : () =>
                                    act({'op': paused ? 'resume' : 'suspend'}),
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
                    if (target != null && review == null) ...[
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
                        subtitle: Text(j['id'] as String),
                        trailing: j['phase'] == 'done'
                            ? TextButton(
                                onPressed: busy
                                    ? null
                                    : () =>
                                          act({'op': 'answer', 'job': j['id']}),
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
  );
}
