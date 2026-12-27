// A finite, reviewable handoff to a user-started daemon. No background file
// access is granted by navigation, parsing text or displaying stored plans.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'daemon_models.dart';
import 'digest_calendar.dart';
import 'owned_model.dart' show ownedModelLabel;
import 'personal_identity.dart' show PersonalExcerpt;
import 'src/rust/api/host.dart' show agentdRequest;
import 'studio_routing.dart' show ModelNeed;

part 'digest_history.dart';

typedef DigestCall = Future<String> Function(String, String?, String);
Future<String> _local(String profile, String? instance, String raw) =>
    agentdRequest(profile: profile, instance: instance, commandJson: raw);

class DigestPanel extends StatefulWidget {
  const DigestPanel({
    super.key,
    required this.profile,
    this.initial,
    this.send = _local,
  });
  final String profile;
  final PersonalExcerpt? initial;
  final DigestCall send;
  @override
  State<DigestPanel> createState() => _Panel();
}

String _message(String code) => switch (code) {
  'TEXT_LOCAL_ONLY' => '有资料标记为仅本机或疑似含凭据，禁止交给设备。',
  'DIGEST_SIZE' || 'CHAT_LIMIT' => '资料过长或为空，请缩短要求或精简文件后再预览。',
  'DIGEST_SOURCE' => '请核对资料箱、文件类型、权限和 UTF-8 编码。链接及不可核对的文件不能读取。',
  'DIGEST_INBOX_LIMIT' => '资料箱内条目过多，最多列出 64 份资料。',
  'DIGEST_CHANGED' => '资料或原目录已变化，原授权不能用于新内容。',
  'DIGEST_LIMIT' => '后台最多保留 12 个计划，共 64 个时段。请先清理已结束的记录。',
  'DIGEST_DUPLICATE' => '该计划已存在，请查看原记录。',
  'DIGEST_CALENDAR' || 'DIGEST_EXPIRED' => '时刻或次数已失效，请重新核对排期。',
  'DIGEST_JOB_PENDING' => '仍有运行中或结果不明的任务，不能删除。请先核对原任务。',
  'DIGEST_PREVIOUS_FAILED' => '上一期未成功，后续执行已停止。',
  'MODEL_CHANGED' ||
  'DIGEST_TARGET' ||
  'OWNED_DISABLED' => '原模型、设备或路径不可用，请重新核对执行位置。',
  'STALE_INSTANCE' || 'APPROVAL_INVALID' => '连接或批准票已失效，请重新连接并核对原计划。',
  'STUDIO_CHANGED' => '计划已变化，请刷新后重新核对。',
  'APPROVAL_EXPIRED' => '该期在发出前中断，请回到后台核对原任务。',
  _ => '操作未确认，请刷新核对原记录，不要重复提交。',
};

class _Panel extends State<DigestPanel> with WidgetsBindingObserver {
  final instruction = TextEditingController();
  final scroll = ScrollController();
  int generation = 0, limit = 256, repeat = 7;
  String? instance, notice, expected, answer, answerJob, selected;
  bool busy = false, visible = true, owned = false, suspended = false;
  String mode = 'series';
  List<DaemonModel> models = const [];
  List<Map> files = const [], plans = const [];
  final names = <String>{};
  final expanded = <String>{};
  Map? review;
  Timer? poll, expiry, sourceTimer;
  PersonalExcerpt? source;
  bool get locked => busy || instance == null || expected != null;
  bool live(int n) => mounted && visible && n == generation;
  DaemonModel? get target =>
      models.where((m) => m.target == selected).firstOrNull;
  bool get remote => target?.option.device != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    source = widget.initial;
    unawaited(connect());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ++generation;
    clear();
    instruction.dispose();
    scroll.dispose();
    super.dispose();
  }

  void clear() {
    poll?.cancel();
    sourceTimer?.cancel();
    expiry?.cancel();
    discard();
    instance = selected = answer = answerJob = notice = null;
    source = null;
    models = const [];
    files = const [];
    plans = const [];
    names.clear();
    expanded.clear();
    instruction.clear();
    busy = false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.resumed) {
      if (!visible) {
        setState(() => visible = true);
        unawaited(connect());
      }
    } else if (visible) {
      setState(() {
        visible = false;
        generation++;
        clear();
      });
    }
  }

  void discard() {
    expiry?.cancel();
    final ticket = review?['ticket'], session = instance;
    review = null;
    if (ticket != null && session != null) {
      unawaited(
        widget
            .send(
              widget.profile,
              session,
              jsonEncode({'op': 'discard', 'ticket': ticket}),
            )
            .then<void>((_) {}, onError: (Object _) {}),
      );
    }
  }

  Future<dynamic> call(
    int n,
    String op, [
    Map<String, Object?> args = const {},
  ]) async {
    if (!live(n)) throw StateError('closed');
    final link = instance;
    if (op != 'status' && link == null) throw StateError('disconnected');
    final msg = jsonDecode(
      await widget.send(widget.profile, link, jsonEncode({'op': op, ...args})),
    );
    if (!live(n) ||
        msg is! Map ||
        msg['version'] != 1 ||
        msg['instance'] is! String) {
      throw StateError('stale');
    }
    if (link != null && msg['instance'] != link ||
        msg['error'] == 'STALE_INSTANCE') {
      discard();
      instance = null;
      plans = [];
      models = [];
      answer = answerJob = selected = null;
      throw FormatException(_message('STALE_INSTANCE'));
    }
    if (msg['error'] != null) {
      if (op == 'approve_digest' &&
          const {
            'DIGEST_CHANGED',
            'DIGEST_EXPIRED',
            'DIGEST_DUPLICATE',
            'DIGEST_SOURCE',
            'DIGEST_LIMIT',
            'MODEL_CHANGED',
            'TEXT_LOCAL_ONLY',
            'DIGEST_SIZE',
          }.contains(msg['error'])) {
        expected = null;
      }
      throw FormatException(_message(msg['error'] as String));
    }
    if (op == 'status') instance = msg['instance'] as String;
    return msg['value'];
  }

  Future<void> act(
    Future<void> Function(int) work, {
    bool silent = false,
  }) async {
    if (!mounted || !visible || busy) return;
    final n = ++generation;
    if (!silent) {
      setState(() {
        busy = true;
        notice = null;
      });
    }
    try {
      await work(n);
    } catch (e) {
      if (live(n)) {
        if (silent) {
          answer = answerJob = null;
          plans = [];
        }
        notice = e is FormatException ? e.message : _message('');
      }
    } finally {
      if (live(n)) setState(() => busy = false);
    }
  }

  Future<void> connect() => act((n) async {
    discard();
    instance = null;
    models = [];
    selected = null;
    plans = [];
    answer = answerJob = null;
    final status = await call(n, 'status') as Map;
    owned = status['owned'] == true;
    suspended = status['suspended'] == true;
    await refresh(n);
    final from = source;
    if (from != null && instruction.text.isEmpty) {
      if (from.count != 0 ||
          !from.current() ||
          ModelNeed.requiresLocal(from.text) ||
          !await from.verify() ||
          !live(n) ||
          !from.current()) {
        source = null;
        throw const FormatException('原工作台草稿或授权已变化，请回到会话重新核对。');
      }
      instruction.text = from.text;
      sourceTimer?.cancel();
      sourceTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (mounted && source != null && !busy && !from.current()) {
          setState(() {
            discard();
            source = null;
            instruction.clear();
            notice = '已清除失效的工作台输入。';
          });
        }
      });
    }
    poll?.cancel();
    poll = Timer.periodic(const Duration(seconds: 6), (_) {
      if (mounted &&
          visible &&
          !busy &&
          review == null &&
          instance != null &&
          plans.isNotEmpty) {
        unawaited(act(refresh, silent: true));
      }
    });
  });

  Future<void> refresh(int n) async {
    final records = (await call(n, 'digests') as List).cast<Map>();
    if (records.length > 12) throw const FormatException('后台返回的计划数异常。');
    plans = records;
    expanded.retainAll(records.map((r) => r['id'] as String));
    if (expected != null && records.any((v) => v['id'] == expected)) {
      expected = null;
      source = null;
      instruction.clear();
      names.clear();
      notice = '已核对原计划，不会重复创建。';
    }
    if (!records.any(
      (r) => (r['occurrences'] as List).any(
        (v) => v['job'] == answerJob && v['phase'] == 'done',
      ),
    )) {
      answer = answerJob = null;
    }
  }

  void back() {
    setState(() {
      discard();
      notice = null;
    });
    top();
  }

  void actOrHide(String job) {
    if (answerJob == job) {
      setState(() {
        answerJob = null;
        answer = null;
      });
      return;
    }
    unawaited(inspect(job));
  }

  Future<void> renew(Map spec, String job) => act((n) async {
    final row = await call(n, 'preview_renewal', {'job': job}) as Map;
    if (row['job'] != job ||
        row['target'] != spec['target'] ||
        row['limit'] != spec['limit'] ||
        row['text'] is! String ||
        row['codex'] != false ||
        row['ticket'] is! String) {
      throw const FormatException('执行位置或原任务已变化，请核对原计划。');
    }
    final seconds =
        int.parse(row['expires_unix'] as String) -
        DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (seconds <= 0 || seconds > 90) {
      throw FormatException(_message('DIGEST_EXPIRED'));
    }
    review = row;
    top();
    expiry = Timer(Duration(seconds: seconds), () {
      if (mounted && identical(review, row) && !busy) {
        setState(() {
          discard();
          notice = '预览已过期。';
        });
      }
    });
  });
  Future<void> confirmRenewal(Map row) => act((n) async {
    if (!identical(review, row)) return;
    expiry?.cancel();
    review = null;
    final response = await call(n, 'approve_renewal', {
      'job': row['job'],
      'ticket': row['ticket'],
    }) as Map;
    if (response['job'] != row['job']) throw StateError('mismatched renewal');
    await refresh(n);
  });

  Future<void> scan(int n) async {
    final data = await call(n, 'prepare_digest_inbox') as Map;
    files = (data['files'] as List).cast<Map>();
    names.removeWhere((name) => !files.any((v) => v['name'] == name));
    final skipped = data['skipped'] as int;
    if (files.isEmpty || skipped > 0) {
      notice =
          '${files.isEmpty ? "请将资料放入下方目录后刷新。" : ""}${skipped > 0 ? "已略过 $skipped 份不可用或过长的文件。" : ""}';
    }
  }

  Future<void> directory(int n) async {
    selected = null;
    models = DaemonModel.directory(
      await call(n, 'models', {'include_owned': owned}) as List,
      includeOwned: owned,
    );
    if (models.isEmpty) notice = '未发现已经就绪的模型，请先在独立后台连接本机模型或配对自有设备。';
  }

  int get count => switch (mode) {
    'series' => names.length,
    'bundle' => 1,
    _ => repeat,
  };
  Future<void> validateSource(int n) async {
    final from = source;
    if (from != null &&
        (!from.current() ||
            !await from.verify() ||
            !live(n) ||
            !from.current())) {
      throw const FormatException('工作台来源已变化，未继续。');
    }
  }

  Future<void> preview(int n) async {
    final model = target;
    if (model == null ||
        names.isEmpty ||
        names.length > 8 ||
        remote && mode == 'changes') {
      throw const FormatException('请核对文件数量、执行模型与摘要方式。');
    }
    final compiled = DigestCalendar.parse(
      instruction.text,
      now: DateTime.now(),
      count: count,
    );
    if (utf8.encode(compiled.instruction).length > 600) {
      throw const FormatException('摘要要求最多 600 个 UTF-8 字节。');
    }
    if (remote && ModelNeed.requiresLocal(instruction.text)) {
      throw FormatException(_message('TEXT_LOCAL_ONLY'));
    }
    await validateSource(n);
    final spec = {
      'mode': mode,
      'files': names.toList(),
      'times': compiled.times,
      'limit': limit,
      'target': model.target,
      'instruction': compiled.instruction,
    };
    final row = await call(n, 'preview_digest', {'schedule': spec}) as Map;
    final checked = row['schedule'] as Map;
    final prompts = (row['prompts'] as List).cast<String>();
    if (row['id'] is! String ||
        row['ticket'] is! String ||
        row['name'] != model.name ||
        row['budget'] != count * limit ||
        row['valid_seconds'] != 90 ||
        checked.length != spec.length ||
        !listEquals(checked['files'] as List, names.toList()) ||
        !listEquals(checked['times'] as List, compiled.times) ||
        [
          'mode',
          'limit',
          'target',
          'instruction',
        ].any((key) => spec[key] != checked[key]) ||
        prompts.length != (mode == 'series' ? count : 1) ||
        prompts.any(
          (s) =>
              !s.contains(compiled.instruction) ||
              utf8.encode(s).length > 3000 ||
              remote && ModelNeed.requiresLocal(s),
        )) {
      throw const FormatException('预览与所选计划不一致，已停止。');
    }
    await validateSource(n);
    if (!live(n)) return;
    review = row;
    final until = DateTime.fromMillisecondsSinceEpoch(
      compiled.times.first * 1000,
    ).difference(DateTime.now());
    expiry = Timer(
      until < const Duration(seconds: 90) ? until : const Duration(seconds: 90),
      () {
        if (mounted && identical(review, row) && !busy) {
          setState(() {
            discard();
            notice = '预览已过期，未自动提交。';
          });
        }
      },
    );
    top();
  }

  void top() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && scroll.hasClients) scroll.jumpTo(0);
  });

  Future<void> approve(int n) async {
    final v = review!;
    await validateSource(n);
    if (!live(n) || !identical(v, review)) return;
    if ((v['schedule']['times'] as List).first <=
        DateTime.now().millisecondsSinceEpoch ~/ 1000) {
      discard();
      throw FormatException(_message('DIGEST_EXPIRED'));
    }
    expiry?.cancel();
    review = null;
    expected = v['id'] as String;
    final result =
        await call(n, 'approve_digest', {'ticket': v['ticket']}) as Map;
    if (result['id'] != expected) throw StateError('receipt');
    await refresh(n);
    if (expected == null) notice = '计划已启用。可关闭桌面，请保留独立后台进程。';
    top();
  }

  Future<void> control(Map row, String action) async {
    final rev = row['revision'], id = row['id'];
    if (busy || !visible) return;
    if (action == 'delete' || action == 'revoke') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(action == 'delete' ? '删除计划和后台副本？' : '撤销后续执行？'),
          content: Text(
            action == 'delete'
                ? '删除该计划生成的后台会话和本机结果，保留资料箱原件。无法撤回已发给设备的内容。'
                : '停止本计划并取消尚未派发的任务。已经发出的任务可能仍在执行，请按原编号核对。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('返回'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(action == 'delete' ? '确认删除' : '确认撤销'),
            ),
          ],
        ),
      );
      if (ok != true ||
          !mounted ||
          !visible ||
          !plans.any((r) => r['id'] == id && r['revision'] == rev)) {
        return;
      }
    }
    await act((n) async {
      await call(n, 'control_digest', {
        'id': id,
        'revision': rev,
        'action': action,
      });
      await refresh(n);
    });
  }

  Future<void> inspect(String job) => act((n) async {
    answer = answerJob = null;
    final receipt = await call(n, 'answer', {'job': job}) as Map;
    if (receipt['job'] != job || receipt['answer'] is! String) {
      throw StateError('receipt');
    }
    answerJob = job;
    answer = receipt['answer'] as String;
    await refresh(n);
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('周期资料摘要'),
      actions: [
        IconButton(
          onPressed: busy || review != null ? null : connect,
          tooltip: '重新连接',
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: !visible
        ? const SizedBox.shrink()
        : Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 800),
              child: ListView(
                controller: scroll,
                padding: const EdgeInsets.all(22),
                children: [
                  SizedBox(
                    height: 4,
                    child: busy ? const LinearProgressIndicator() : null,
                  ),
                  if (notice != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text(
                        notice!,
                        key: const ValueKey('digest-notice'),
                      ),
                    ),
                  if (suspended) const Text('后台调度已暂停。暂停期间不会派发，错过的时段不集中补发。'),
                  if (expected != null) ...[
                    SelectableText('批准结果未确认 · $expected\n只核对已有计划，不会再次发送批准。'),
                    OutlinedButton(
                      onPressed: busy ? null : connect,
                      child: const Text('核对原计划'),
                    ),
                  ],
                  if (review case final row?)
                    ...reviewWidgets(row)
                  else ...[
                    ...historyWidgets(),
                    if (expected == null) ...form(),
                  ],
                ],
              ),
            ),
          ),
  );

  Iterable<Widget> form() sync* {
    yield Text('安排摘要', style: Theme.of(context).textTheme.titleLarge);
    yield const SizedBox(height: 12);
    yield TextField(
      key: const ValueKey('digest-instruction'),
      controller: instruction,
      enabled: !locked,
      minLines: 1,
      maxLines: 4,
      decoration: const InputDecoration(
        labelText: '周期和摘要要求',
        hintText: '每个工作日上午 9 点，汇总进度和待办',
        border: OutlineInputBorder(),
      ),
    );
    yield const SizedBox(height: 12);
    yield const Text('可写“每周一下午 2 点”“每天 9:30”或“每隔 2 小时”。时间以当前设备为准，预览后按固定时刻执行。');
    yield const Divider(height: 30);
    yield Text('选择资料', style: Theme.of(context).textTheme.titleMedium);
    yield SelectableText('${widget.profile}/inbox');
    yield const Text(
      '仅此目录中的 UTF-8 文本、Markdown 和 CSV。最多选 8 份，每份最多 2400 字节。合并时总计最多 2400 字节，最终以预览为准。',
    );
    yield Align(
      alignment: Alignment.centerLeft,
      child: OutlinedButton.icon(
        key: const ValueKey('digest-inbox'),
        onPressed: locked ? null : () => act(scan),
        icon: const Icon(Icons.folder_outlined),
        label: Text(files.isEmpty ? '创建或读取资料箱' : '刷新资料箱'),
      ),
    );
    for (final row in files) {
      final name = row['name'] as String;
      final index = names.toList().indexOf(name);
      yield CheckboxListTile(
        key: ValueKey('digest-file-$name'),
        contentPadding: EdgeInsets.zero,
        title: Text('${index < 0 ? "" : "${index + 1}. "}$name'),
        subtitle: Text('${row["bytes"]} 字节'),
        value: index >= 0,
        onChanged: locked || index < 0 && names.length >= 8
            ? null
            : (on) => setState(() {
                if (on == true) {
                  names.add(name);
                } else {
                  names.remove(name);
                }
              }),
      );
    }
    yield const Divider(height: 30);
    yield Text('执行位置与范围', style: Theme.of(context).textTheme.titleMedium);
    yield Align(
      alignment: Alignment.centerLeft,
      child: OutlinedButton(
        key: const ValueKey('digest-models'),
        onPressed: locked ? null : () => act(directory),
        child: Text(owned ? '查找本机和已配对设备' : '查找本机模型'),
      ),
    );
    for (final m in models) {
      final device = m.option.device;
      final ready = m.option.availability == 'idle';
      yield ListTile(
        key: ValueKey('digest-model-${m.target}'),
        contentPadding: EdgeInsets.zero,
        title: Text(
          device == null
              ? '本机 · ${ownedModelLabel(m.option.modelSha256)}'
              : '自有设备 · ${ownedModelLabel(m.option.modelSha256)}',
        ),
        leading: Icon(
          m.target == selected
              ? Icons.radio_button_checked
              : Icons.radio_button_off,
        ),
        subtitle: Text(
          '${device?.endpoint ?? "仅本机处理"} · ${ready ? "可用" : "暂不可用"}',
        ),
        onTap: locked || !ready
            ? null
            : () => setState(() {
                selected = m.target;
                if (remote && mode == 'changes') mode = 'series';
              }),
      );
    }
    yield Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        for (final pair in const [
          ('series', '按勾选顺序每次一份'),
          ('bundle', '合并后单次摘要'),
          ('changes', '跟踪所选文件更新'),
        ])
          ChoiceChip(
            label: Text(pair.$2),
            selected: mode == pair.$1,
            onSelected: locked || pair.$1 == 'changes' && remote
                ? null
                : (_) => setState(() => mode = pair.$1),
          ),
      ],
    );
    yield Text(switch (mode) {
      'series' => '已选 $count 份，按顺序执行 $count 次。每份仅处理已确认的版本。',
      'changes' => '仅本机使用。按时读取同名文件的最新内容，未变化则跳过。目录更换或文件缺失时停止。',
      _ => '在下一个排期时刻汇总所选文件，仅运行一次。',
    });
    yield Wrap(
      spacing: 16,
      children: [
        if (mode == 'changes')
          DropdownButton<int>(
            value: repeat,
            onChanged: locked ? null : (v) => setState(() => repeat = v!),
            items: [
              for (final n in [2, 3, 4, 5, 7, 14, 30])
                DropdownMenuItem(value: n, child: Text('共检查 $n 次')),
            ],
          ),
        DropdownButton<int>(
          value: limit,
          onChanged: locked ? null : (v) => setState(() => limit = v!),
          items: [
            for (final n in [64, 128, 256, 512])
              DropdownMenuItem(value: n, child: Text('每次最多 $n tokens')),
          ],
        ),
      ],
    );
    yield FilledButton.icon(
      key: const ValueKey('digest-preview'),
      onPressed: locked || names.isEmpty || target == null
          ? null
          : () => act(preview),
      icon: const Icon(Icons.preview_outlined),
      label: const Text('预览时间与输入'),
    );
  }
}
