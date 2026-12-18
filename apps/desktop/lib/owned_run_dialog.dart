import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'owned_model.dart';

import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/owned_node.dart';

class OwnedRunDialog extends StatelessWidget {
  const OwnedRunDialog({super.key, required this.handle, required this.device});
  final String handle;
  final OwnedDevice device;
  @override
  Widget build(BuildContext context) => _RunSession(
    key: ValueKey((handle, device)),
    handle: handle,
    device: device,
  );
}

// Dispose pending approvals, visible answers and in-flight checks together.
class _RunSession extends StatefulWidget {
  const _RunSession({
    required super.key,
    required this.handle,
    required this.device,
  });

  final String handle;
  final OwnedDevice device;

  @override
  State<_RunSession> createState() => _RunState();
}

class _Draft {
  String text = '', requiredText = '';
  bool previous = false;
  int tokens = 128, delay = 0;
  OwnedRunStep get step => OwnedRunStep(
    text: text.trim(),
    previous: previous,
    requiredText: requiredText.trim(),
    maxTokens: tokens,
    delaySeconds: delay,
  );
}

enum _Action { sync, cancel, delete }

String _time(String value) {
  final n = int.tryParse(value);
  if (n == null || n < 0 || n > 8640000000000) return '未知';
  return DateTime.fromMillisecondsSinceEpoch(n * 1000)
      .toString()
      .split('.')
      .first;
}

String _label(String state) => switch (state) {
  'queued' => '排队中',
  'not_admitted' => '设备未接收',
  'running' => '正在执行',
  'cancelling' => '正在取消',
  'completed' => '已完成',
  'expired' => '已过期',
  'failed' => '未通过执行或结果检查',
  'cancelled' => '已取消',
  'unknown' => '执行结果未知，节点不会重跑',
  'deleted' => '已删除',
  'cancel_pending' => '取消待核对',
  'delete_pending' => '删除待核对',
  _ => '提交待核对',
};

class _RunState extends State<_RunSession> with WidgetsBindingObserver {
  late final String handle = widget.handle;
  String get peer => widget.device.peer;
  List<OwnedRun> rows = [];
  List<_Draft> drafts = [_Draft()];
  final accepted = <int>{};
  final scroll = ScrollController();
  int start = 0, window = 3600, epoch = 0;
  bool busy = false, editing = false;
  String? note, pendingDelete;
  OwnedRunReview? review;
  OwnedRun? answer;
  Timer? expiry, visibility;
  // A successful read advances the native receipt revision. Canceling the
  // visibility timer cannot cancel a read that has already left the process.
  final checks = <String, Future<bool>>{};
  bool current(int n) => mounted && n == epoch;
  int get tokens => drafts.fold(0, (sum, d) => sum + d.tokens);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(load());
  }

  void top() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) scroll.jumpTo(0);
    });
  }

  Future<void> discard(String id) async {
    try {
      await discardOwnedRun(handle: handle, id: id);
    } catch (_) {
      /* The in-memory ticket also expires and cannot authorize another plan. */
    }
  }

  void hideAnswer() {
    visibility?.cancel();
    expiry?.cancel();
    answer = null;
  }

  Future<bool> verifyAnswer(OwnedRun shown) async {
    try {
      final live = await syncOwnedRun(handle: handle, peer: peer, id: shown.id);
      return live == shown;
    } catch (_) {
      return false;
    }
  }

  void monitorAnswer(int ticket, String id) {
    visibility?.cancel();
    visibility = Timer(const Duration(seconds: 5), () async {
      final shown = answer;
      if (!current(ticket) || shown == null || shown.id != id) return;
      final check = checks.putIfAbsent(id, () => verifyAnswer(shown));
      final valid = await check;
      if (identical(checks[id], check)) checks.remove(id);
      if (!current(ticket) || answer?.id != id) return;
      if (valid) {
        monitorAnswer(ticket, id);
        return;
      }
      hideAnswer();
      note = '设备回答或访问权限已变化，已收起内容。';
      await load();
    });
  }

  void clear() {
    epoch++;
    hideAnswer();
    if (review case final r?) unawaited(discard(r.id));
    review = null;
    answer = null;
    pendingDelete = null;
    accepted.clear();
    note = null;
    busy = false;
  }

  void hide() {
    clear();
    drafts = [_Draft()];
    editing = false;
    rows = [];
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    hide();
    scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(hide);
    } else {
      unawaited(load());
    }
  }

  Future<void> load() async {
    hideAnswer();
    final n = ++epoch;
    setState(() {
      busy = true;
      answer = null;
      pendingDelete = null;
    });
    try {
      final list = await listOwnedRuns(handle: handle, peer: peer);
      if (!current(n)) return;
      setState(() {
        rows = list;
        busy = false;
      });
    } catch (_) {
      if (current(n)) {
        setState(() {
          hide();
          note = '无法读取本机记录，请核对设备授权。';
        });
      }
    }
  }

  void back() {
    setState(() {
      clear();
      editing = false;
      drafts = [_Draft()];
    });
    top();
  }

  Future<void> prepare() async {
    if (busy || review != null) return;
    final steps = drafts.map((e) => e.step).toList();
    if (steps.any(
          (s) =>
              s.text.isEmpty ||
              utf8.encode(s.text).length > 1800 ||
              utf8.encode(s.requiredText).length > 120,
        ) ||
        tokens > 1024 ||
        drafts.fold<int>(0, (sum, e) => sum + e.delay) >= window) {
      setState(() => note = '请核对每步文本、检查词、等待时间和总输出上限。');
      top();
      return;
    }
    final n = ++epoch;
    setState(() {
      busy = true;
      note = null;
    });
    try {
      final r = await reviewOwnedRun(
        handle: handle,
        peer: peer,
        steps: steps,
        startDelay: start,
        windowSeconds: window,
      );
      if (!current(n)) {
        await discard(r.id);
        return;
      }
      if (r.device != widget.device ||
          r.modelSha256 != widget.device.modelSha256 ||
          !listEquals(r.steps, steps) ||
          r.approvals.length != steps.length ||
          r.approvals.toSet().length != steps.length) {
        await discard(r.id);
        throw const FormatException();
      }
      if (!current(n)) return;
      final ms =
          int.parse(r.approveByUnix) * 1000 -
          DateTime.now().millisecondsSinceEpoch;
      expiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
        if (current(n)) {
          setState(() {
            clear();
            note = '预览已过期，没有发送。';
          });
        }
      });
      setState(() {
        busy = false;
        review = r;
      });
    } catch (_) {
      if (current(n)) {
        setState(() {
          busy = false;
          note = '无法生成预览，请检查输入与配对权限。';
        });
      }
    }
    top();
  }

  Future<void> submit() async {
    final r = review;
    if (r == null || busy || accepted.length != r.steps.length) return;
    final n = ++epoch;
    expiry?.cancel();
    setState(() {
      busy = true;
      review = null;
      editing = false;
      drafts = [_Draft()];
      accepted.clear();
    });
    top();
    try {
      final row = await submitOwnedRun(
        handle: handle,
        id: r.id,
        approvals: r.approvals,
      );
      if (!current(n)) return;
      if (row.id != r.id ||
          row.peer != peer ||
          row.fingerprint != r.fingerprint) {
        throw const FormatException();
      }
      note = '节点已接收。可以关闭桌面，稍后同步原任务。';
    } catch (e) {
      if (!current(n)) return;
      note = switch (e is BridgeError ? e.code : '') {
        'OWNED_RUN_NOT_ADMITTED' => '计划未入队。请检查设备是否暂停、队列是否已满或设备是否需要恢复。',
        'OWNED_NOT_FOUND' => '节点可能尚不支持计划任务。不会改发单次问题。',
        _ => '接收结果未确认，请同步原编号，不会自动重发。',
      };
    }
    await load();
  }

  Future<void> act(OwnedRun row, _Action action) async {
    if (busy) return;
    if (action == _Action.delete && pendingDelete != row.id) {
      setState(() {
        hideAnswer();
        pendingDelete = row.id;
      });
      return;
    }
    hideAnswer();
    final n = ++epoch;
    setState(() {
      busy = true;
      note = null;
      pendingDelete = null;
    });
    final check = checks[row.id];
    if (check != null) {
      setState(() => note = '正在核对原任务，请稍候。');
      final valid = await check;
      if (!current(n)) return;
      if (!valid) {
        note = '未能复核原任务，本次操作已停止。请核对授权后重新同步。';
        await load();
        return;
      }
    }
    try {
      final result = await switch (action) {
        _Action.sync => syncOwnedRun(handle: handle, peer: peer, id: row.id),
        _Action.cancel => cancelOwnedRun(
          handle: handle,
          peer: peer,
          id: row.id,
        ),
        _Action.delete => forgetOwnedRun(
          handle: handle,
          peer: peer,
          id: row.id,
        ),
      };
      if (!current(n)) return;
      if (result.fingerprint != row.fingerprint ||
          result.id != row.id ||
          result.peer != peer) {
        throw const FormatException();
      }
      setState(() {
        final meta = OwnedRun(
          id: result.id,
          peer: result.peer,
          fingerprint: result.fingerprint,
          state: result.state,
          completed: result.completed,
          total: result.total,
          deadlineUnix: result.deadlineUnix,
          nextUnix: result.nextUnix,
          expiresUnix: result.expiresUnix,
        );
        rows = [for (final old in rows) old.id == row.id ? meta : old];
        busy = false;
        if (action == _Action.sync &&
            result.state == 'completed' &&
            result.result != null) {
          answer = result;
          monitorAnswer(n, result.id);
          final ms =
              int.parse(result.expiresUnix!) * 1000 -
              DateTime.now().millisecondsSinceEpoch;
          expiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
            if (current(n)) setState(hideAnswer);
          });
        }
        note = '已同步 · ${_label(result.state)}';
      });
    } catch (e) {
      if (!current(n)) return;
      note = e is BridgeError && e.code == 'OWNED_DENIED'
          ? '授权已撤销。请重新核对设备。'
          : '未能核对本次操作。仅查询原任务，不会重发问题。';
      await load();
    }
    top();
  }

  @override
  Widget build(BuildContext context) {
    final r = review;
    return Dialog(
      insetPadding: const EdgeInsets.all(18),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 670, maxHeight: 740),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 10, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      r != null
                          ? '逐步批准'
                          : editing
                          ? '新建计划'
                          : '设备计划任务',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭计划任务',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            if (busy) const LinearProgressIndicator(),
            Expanded(
              child: ListView(
                controller: scroll,
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                children: [
                  Text(
                    '${widget.device.endpoint} · ${widget.device.backend} · ${ownedModelLabel(widget.device.modelSha256)}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (note != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text(note!),
                    ),
                  if (r != null)
                    ...preview(r)
                  else if (editing)
                    ...edit()
                  else
                    ...history(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Iterable<Widget> history() sync* {
    yield const SizedBox(height: 10);
    yield const Text('本机只保存编号、计划摘要和上次进度。点击同步后，显示回答时每 5 秒复核一次，最多显示两分钟。');
    yield Wrap(
      spacing: 8,
      children: [
        FilledButton.icon(
          onPressed: busy
              ? null
              : () => setState(() {
                  clear();
                  editing = true;
                  start = 0;
                  window = 3600;
                }),
          icon: const Icon(Icons.add),
          label: const Text('新建计划'),
        ),
        TextButton(onPressed: busy ? null : load, child: const Text('重读本机记录')),
      ],
    );
    if (answer case final a?) {
      yield SelectableText(a.result!, key: const ValueKey('run-result'));
      yield Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: () => setState(hideAnswer),
          child: const Text('隐藏回答'),
        ),
      );
    }
    if (rows.isEmpty && !busy) yield const Text('这台设备还没有计划任务。');
    for (final row in rows) {
      yield const Divider();
      yield Text('${_label(row.state)} · ${row.completed}/${row.total} 步');
      yield SelectableText(
        row.id,
        style: Theme.of(context).textTheme.bodySmall,
      );
      if (['queued', 'running', 'unconfirmed'].contains(row.state)) {
        yield Text('截止 ${_time(row.deadlineUnix)}');
      }
      if (row.nextUnix != null && row.state == 'queued') {
        yield Text('最早执行 ${_time(row.nextUnix!)}');
      }
      if (row.state == 'not_admitted') {
        yield const Text('本次计划未入队。设备恢复接收后，请新建并重新批准。');
      } else if (row.state != 'deleted') {
        yield Wrap(
          spacing: 6,
          children: [
            OutlinedButton(
              onPressed: busy ? null : () => act(row, _Action.sync),
              child: const Text('同步结果'),
            ),
            if ([
              'queued',
              'running',
              'unconfirmed',
              'cancel_pending',
            ].contains(row.state))
              TextButton(
                onPressed: busy ? null : () => act(row, _Action.cancel),
                child: const Text('取消计划'),
              ),
            if ([
              'completed',
              'unknown',
              'expired',
              'failed',
              'cancelled',
              'delete_pending',
            ].contains(row.state))
              TextButton(
                onPressed: busy ? null : () => act(row, _Action.delete),
                child: Text(pendingDelete == row.id ? '确认删除设备回答' : '删除设备回答'),
              ),
            if (pendingDelete == row.id)
              TextButton(
                onPressed: () => setState(() => pendingDelete = null),
                child: const Text('保留'),
              ),
          ],
        );
      }
    }
  }

  Widget select(
    String label,
    int value,
    Map<int, String> items,
    ValueChanged<int> onChange,
  ) => SizedBox(
    width: 200,
    child: DropdownButtonFormField<int>(
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final e in items.entries)
          DropdownMenuItem(
            value: e.key,
            child: Text(e.value, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: busy
          ? null
          : (v) {
              if (v != null) setState(() => onChange(v));
            },
    ),
  );
  Iterable<Widget> edit() sync* {
    yield const Text('最多 4 步，仅发送下方文本。请勿输入密钥。切后台会清除未提交的内容。');
    yield Wrap(
      spacing: 16,
      children: [
        select('开始时间，从预览时算起', start, {
          0: '批准后尽快',
          60: '1 分钟后',
          600: '10 分钟后',
          3600: '1 小时后',
          21600: '6 小时后',
        }, (v) => start = v),
        select('执行窗口', window, {
          600: '10 分钟',
          3600: '1 小时',
          21600: '6 小时',
        }, (v) => window = v),
      ],
    );
    for (final (i, d) in drafts.indexed) {
      yield const Divider(height: 24);
      yield Text(
        '第 ${i + 1} 步',
        style: Theme.of(context).textTheme.titleMedium,
      );
      yield TextFormField(
        key: ValueKey('run-prompt-$i'),
        initialValue: d.text,
        enabled: !busy,
        minLines: 2,
        maxLines: 5,
        autocorrect: false,
        enableSuggestions: false,
        onChanged: (s) => d.text = s,
        decoration: const InputDecoration(labelText: '问题，最多 1800 个 UTF-8 字节'),
      );
      yield TextFormField(
        key: ValueKey('run-required-$i'),
        initialValue: d.requiredText,
        enabled: !busy,
        autocorrect: false,
        enableSuggestions: false,
        onChanged: (s) => d.requiredText = s,
        decoration: const InputDecoration(labelText: '回答必须包含的文字，可选，最多 120 字节'),
      );
      yield Wrap(
        spacing: 16,
        children: [
          select('输出上限', d.tokens, {
            for (final n in [64, 128, 256, 512]) n: '$n tokens',
          }, (v) => d.tokens = v),
          if (i > 0)
            select('上一步完成后等待', d.delay, {
              0: '不等待',
              10: '10 秒',
              60: '1 分钟',
              600: '10 分钟',
            }, (v) => d.delay = v),
        ],
      );
      if (i > 0) {
        yield CheckboxListTile(
          key: ValueKey('run-carry-$i'),
          contentPadding: EdgeInsets.zero,
          value: d.previous,
          onChanged: busy ? null : (v) => setState(() => d.previous = v!),
          title: const Text('将上一步回答附到本步问题'),
        );
      }
    }
    yield Text('总输出上限 $tokens / 1024 tokens');
    yield Wrap(
      spacing: 8,
      children: [
        if (drafts.length < 4)
          TextButton(
            onPressed: busy ? null : () => setState(() => drafts.add(_Draft())),
            child: const Text('添加一步'),
          ),
        if (drafts.length > 1)
          TextButton(
            onPressed: busy ? null : () => setState(() => drafts.removeLast()),
            child: const Text('移除最后一步'),
          ),
        FilledButton(
          onPressed: busy ? null : prepare,
          child: const Text('预览计划'),
        ),
        TextButton(onPressed: busy ? null : back, child: const Text('放弃草稿')),
      ],
    );
  }

  Iterable<Widget> preview(OwnedRunReview r) sync* {
    yield Text(
      '最早执行 ${_time(r.startUnix)}\n截止 ${_time(r.deadlineUnix)}\n批准有效至 ${_time(r.approveByUnix)}',
    );
    yield Text(
      '设备指纹 ${r.device.device}\n模型 ${ownedModelLabel(r.modelSha256)}\n模型摘要 ${r.modelSha256}',
    );
    yield const Text(
      '节点在本机 SQLite 暂存计划和必要的前序回答，未额外加密。任务结束后清除计划，最终回答最多保留 24 小时。超时或检查不通过会停止后续步骤。',
    );
    for (final (i, d) in r.steps.indexed) {
      yield const Divider();
      yield Text('第 ${i + 1} 步 · 最多 ${d.maxTokens} tokens');
      yield SelectableText(d.text);
      if (d.requiredText.isNotEmpty) yield Text('必须包含 “${d.requiredText}”');
      if (i > 0) {
        yield Text(
          '等待 ${d.delaySeconds} 秒 · ${d.previous ? "附带上一步回答" : "不附带前文"}',
        );
      }
      yield CheckboxListTile(
        key: ValueKey('run-approve-$i'),
        contentPadding: EdgeInsets.zero,
        title: Text('批准第 ${i + 1} 步'),
        value: accepted.contains(i),
        onChanged: busy
            ? null
            : (v) => setState(() {
                if (v == true) {
                  accepted.add(i);
                } else {
                  accepted.remove(i);
                }
              }),
      );
    }
    yield Wrap(
      spacing: 10,
      children: [
        FilledButton(
          key: const ValueKey('run-submit'),
          onPressed: busy || accepted.length != r.steps.length ? null : submit,
          child: Text('提交计划 · ${r.steps.length} 步'),
        ),
        TextButton(
          onPressed: busy ? null : () => setState(clear),
          child: const Text('返回修改'),
        ),
      ],
    );
  }
}
