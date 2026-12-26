// A single-use proposal, separate from the device execution approval.
import 'dart:async';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'owned_model.dart';
import 'src/rust/api/goals.dart';
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/owned_node.dart';
import 'studio_routing.dart';

class GoalDevicePlanner extends StatefulWidget {
  const GoalDevicePlanner({
    super.key,
    required this.gateway,
    required this.source,
    required this.current,
  });
  final ChatGateway gateway;
  final GoalCheckpoint source;
  final bool Function() current;
  @override
  State<GoalDevicePlanner> createState() => _Planner();
}

class _Planner extends State<GoalDevicePlanner> {
  GoalCheckpoint get original => widget.source;
  String get handle => widget.gateway.handle;
  List<OwnedDevice>? devices;
  GoalPlanningPreview? offer;
  GoalCheckpoint? pending;
  bool busy = false, sent = false, leaving = false, detaching = false;
  String? notice;
  Timer? expiry;
  bool get live =>
      mounted &&
      !leaving &&
      widget.current() &&
      ModalRoute.of(context)?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    if (original.planning?.state == 'pending') {
      pending = original;
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (live) unawaited(run(list));
      });
    }
  }

  @override
  void dispose() {
    expiry?.cancel();
    final preview = offer;
    if (preview != null && !sent) unawaited(discard(preview));
    super.dispose();
  }

  Future<void> discard(GoalPlanningPreview item) async {
    try {
      await discardOwnedReview(handle: handle, reviewId: item.review.reviewId);
    } catch (_) {
      // The host also expires the one-use preview even after disconnection.
      if (live) setState(() => notice = '无法确认预览已清除。未提交，原预览到期后失效。');
    }
  }

  void exit() {
    if (!live) return;
    leaving = true;
    Navigator.pop(context);
  }

  Future<void> run(Future<void> Function() operation) async {
    if (busy || !live) return;
    setState(() {
      busy = true;
      notice = null;
      detaching = false;
    });
    try {
      await operation();
    } catch (e) {
      if (!live) return;
      notice = switch (e) {
        BridgeError(code: 'TEXT_LOCAL_ONLY') => ModelNeed.privateNotice,
        BridgeError(code: 'GOAL_CHANGED') => '原目标已变化。请返回重新打开，未重复提交。',
        BridgeError(
          code: 'GOAL_DEVICE_CHANGED' || 'OWNED_CHANGED' || 'OWNED_DENIED',
        ) =>
          '原设备或配对不可用。请在自有设备中核对。',
        BridgeError(code: 'NETWORK_LINK_PENDING' || 'NETWORK_AUTH_CHANGED') =>
          '网络路径已变化，请核对授权。',
        _ =>
          sent || pending != null
              ? '结果未确认。请按原任务编号核对，未重复提交。'
              : '无法核对原目标或设备。未提交请求。',
      };
    } finally {
      if (live) setState(() => busy = false);
    }
  }

  Future<void> list() async {
    if (ModelNeed.requiresLocal(original.objective)) {
      notice = ModelNeed.privateNotice;
      return;
    }
    final rows = await widget.gateway.devices();
    if (!live) return;
    devices = rows
        .where(
          (p) =>
              p.state == 'ready' &&
              p.backend == 'nvidia-llama.cpp' &&
              p.modelSha256 == LocalWeights.nine,
        )
        .toList();
    if (devices!.isEmpty) notice = '未找到默认使用 Qwen3.5 9B 的已配对设备。可返回手动编写步骤。';
  }

  Future<void> prepare(OwnedDevice device) async {
    if (sent || pending != null || offer != null) return;
    final candidate = await previewDeviceGoalPlan(
      handle: handle,
      id: original.id,
      revision: original.revision,
      peer: device.peer,
    );
    final r = candidate.review;
    if (!live ||
        r.peer != device.peer ||
        r.device != device.device ||
        r.endpoint != device.endpoint ||
        r.backend != device.backend ||
        r.modelSha256 != LocalWeights.nine ||
        r.outputLimit != 256 ||
        r.question == null ||
        !r.question!.endsWith(original.objective) ||
        candidate.pathLabel.isEmpty ||
        ModelNeed.requiresLocal(r.question!) ||
        !ChatGateway.validUntil(r.expiresUnix)) {
      await discard(candidate);
      throw const FormatException();
    }
    offer = candidate;
    expiry = Timer.periodic(const Duration(seconds: 1), (_) {
      if (live &&
          !busy &&
          identical(offer, candidate) &&
          !ChatGateway.validUntil(r.expiresUnix)) {
        expiry?.cancel();
        setState(() {
          offer = null;
          notice = '预览已过期，请重新核对。';
        });
        unawaited(discard(candidate));
      }
    });
  }

  Future<void> send(GoalPlanningPreview item) async {
    final r = item.review;
    if (sent ||
        !identical(item, offer) ||
        !live ||
        !ChatGateway.validUntil(r.expiresUnix)) {
      throw const FormatException();
    }
    expiry?.cancel();
    sent = true;
    offer = null;
    Object? failed;
    try {
      await confirmOwnedAction(
        handle: handle,
        reviewId: r.reviewId,
        digest: r.digest,
      );
    } catch (e) {
      // The durable intent, not this transport response, decides what can
      // be recovered. Only an exact read of that intent is permitted below.
      failed = e;
    }
    if (!live) return;
    final next = await loadTextGoal(handle: handle, id: original.id);
    if (!live) return;
    if (next.planning?.task != r.reviewId ||
        next.planning?.peer != r.peer ||
        next.planning?.proof != r.digest ||
        next.pending != r.reviewId) {
      if (failed != null) throw failed;
      notice = '无法确认设备是否接收。请返回核对已保存目标，不会重发。';
      return;
    }
    setState(() => pending = next);
    await read();
  }

  Future<void> read() async {
    final expected = pending;
    if (expected == null ||
        expected.pending == null ||
        expected.planning?.state != 'pending') {
      return;
    }
    final clock = Stopwatch()..start();
    while (live && clock.elapsed < const Duration(seconds: 60)) {
      final next = await checkDeviceGoalPlan(
        handle: handle,
        id: expected.id,
        revision: expected.revision,
        task: expected.pending!,
      );
      if (!live) return;
      if (next.id != expected.id ||
          next.planning?.task != expected.pending ||
          next.planning?.proof != expected.planning?.proof) {
        throw const FormatException();
      }
      if (next.pending == null) {
        exit();
        return;
      }
      if (next.revision != expected.revision ||
          next.pending != expected.pending) {
        throw const FormatException();
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    if (live) notice = '设备尚未给出完整结果。可稍后继续查询原任务。';
  }

  Future<void> detach() async {
    final g = pending;
    if (g == null || g.pending == null) return;
    await detachDeviceGoalPlan(
      handle: handle,
      id: g.id,
      revision: g.revision,
      task: g.pending!,
    );
    if (live) exit();
  }

  @override
  Widget build(BuildContext context) {
    final entry = offer;
    final waiting = pending;
    final committing = busy && sent && waiting == null;
    return PopScope(
      canPop: !committing,
      child: AlertDialog(
        scrollable: true,
        title: const Text('自有设备规划'),
        content: SizedBox(
          width: 540,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('只生成可编辑的计划，不执行步骤。不附带验收词、历史、文件或记忆。'),
              if (busy) const LinearProgressIndicator(),
              if (notice != null) Text(notice!),
              if (waiting != null) ...[
                SelectableText('原任务编号 ${waiting.pending}'),
                if (busy) const Text('正在查询原设备。不再发送目标。'),
                if (!busy && !detaching) ...[
                  FilledButton(
                    onPressed: () => run(read),
                    child: const Text('查询原计划回执'),
                  ),
                  TextButton(
                    onPressed: () => setState(() => detaching = true),
                    child: const Text('结束等待，手动写计划'),
                  ),
                ],
                if (detaching) ...[
                  const Text('此目标将不再同步设备计划。设备上的请求可能仍在运行，可在自有设备中单独处理。'),
                  FilledButton(
                    onPressed: () => run(detach),
                    child: const Text('确认停止同步'),
                  ),
                  TextButton(
                    onPressed: () => setState(() => detaching = false),
                    child: const Text('保留同步'),
                  ),
                ],
              ] else if (entry != null) ...[
                const Divider(),
                Text(
                  'Qwen3.5 9B · ${entry.review.endpoint} · ${entry.pathLabel}',
                ),
                const Text('无费用，最多输出 256 tokens。批准后发送下方全文，计划将保存到本机目标。'),
                SelectableText(entry.review.question!),
                FilledButton(
                  key: const ValueKey('goal-9b-approve'),
                  onPressed: busy ? null : () => run(() => send(entry)),
                  child: const Text('仅批准本次规划'),
                ),
              ] else if (!sent)
                for (final d in devices ?? const <OwnedDevice>[])
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Qwen3.5 9B · ${d.endpoint}'),
                    subtitle: const Text('点此核对发送内容'),
                    onTap: busy ? null : () => run(() => prepare(d)),
                  ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: committing ? null : exit,
            child: Text(
              committing
                  ? '正在核对提交'
                  : busy && waiting != null
                  ? '停止等待并返回'
                  : '返回目标',
            ),
          ),
        ],
      ),
    );
  }
}
