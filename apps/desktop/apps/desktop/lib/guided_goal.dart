import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'goal_rules.dart';
import 'owned_model.dart';
import 'personal_task.dart';
import 'src/rust/api/goals.dart';
import 'src/rust/api/host.dart' show BridgeError, ModelConnectionView;
import 'src/rust/api/owned_node.dart';
import 'studio_routing.dart';
import 'text_goal.dart';

part 'guided_goal_view.dart';

String _kind(String action, int n) => switch (action) {
  'replan' => '重排建议',
  'repair' => '定稿纠正',
  _ => '第 $n 步',
};

int _maximum(int steps, bool repair) =>
    steps + (steps > 1 ? 1 : 0) + (repair ? 1 : 0);

Widget guideProgress(GoalCheckpoint g) {
  final info = g.guide!;
  final cap = _maximum(info.maximumSteps, g.delivery?.rules.repairOnce == true);
  final count = info.attempts.length;
  final failed =
      info.attempts.isNotEmpty &&
      !const {'pending', 'completed'}.contains(info.attempts.last.state);
  return Text(
    [
      info.peer == null ? '本机逐步执行' : '自有 9B 逐步执行',
      '调用 $count / $cap，按上限计 ${count * 256} / ${cap * 256} 输出 tokens',
      if (g.pending != null) '结果待核对',
      if (failed) '上次请求未完成，流程已停止',
    ].join(' · '),
    key: const ValueKey('guide-budget'),
  );
}

/// Resolve against the immutable, already authorized version. Do not locate by
/// substring or interpret the model's own references as evidence.
String guidedExcerpt(GoalCheckpoint g, GoalSpan span) {
  final text = span.rejected && span.step == g.steps.length
      ? g.delivery?.original
      : !span.rejected && span.step > 0 && span.step <= g.outputs.length
      ? g.outputs[span.step - 1]
      : null;
  if (text == null || span.start < 0 || span.end <= span.start) {
    throw const FormatException('来源已变化。');
  }
  final bytes = utf8.encode(text);
  if (span.end > bytes.length) throw const FormatException('原文超出范围。');
  return utf8.decode(bytes.sublist(span.start, span.end));
}

class GuidedGoalDialog extends StatefulWidget {
  const GuidedGoalDialog({
    super.key,
    required this.gateway,
    required this.original,
    required this.plan,
    required this.current,
  });
  final ChatGateway gateway;
  final GoalCheckpoint original;
  final String plan;
  final bool Function() current;
  @override
  State<GuidedGoalDialog> createState() => _GuideState();
}

class _GuideState extends State<GuidedGoalDialog> with WidgetsBindingObserver {
  String get handle => widget.gateway.handle;
  late GoalCheckpoint g = widget.original;
  final tail = TextEditingController(), pin = TextEditingController();
  List<OwnedDevice>? devices;
  String? peer, notice, localRequest;
  ModelConnectionView? model;
  bool offerRepair = false, closed = false, busy = false, checking = false;
  GoalInputPreview? offer;
  Timer? guard;
  String get savedTail => g.steps.skip(g.outputs.length).join('\n');
  bool get editing => tail.text != savedTail;
  int get nextStep => g.outputs.length + 1;
  bool get finished => g.steps.isNotEmpty && g.outputs.length == g.steps.length;
  bool get correcting => !finished && g.delivery?.original != null;
  bool get live =>
      mounted &&
      !closed &&
      widget.current() &&
      ModalRoute.of(context)?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    tail.text = g.guide == null ? widget.plan : savedTail;
    peer = g.guide?.peer;
    guard = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(check()),
    );
  }

  Future<void> discard(GoalInputPreview? item) async {
    final d = item?.deviceReview;
    if (d == null) return;
    try {
      await discardOwnedReview(handle: handle, reviewId: d.reviewId);
    } catch (_) {
      /* Single-use previews also expire in Rust. */
    }
  }

  Future<void> cancelLocal(String id) async {
    try {
      await widget.gateway.cancelLocal(id);
    } catch (_) {
      /* Any unknown receipt stays reserved. */
    }
  }

  void clearOffer() {
    final old = offer;
    offer = null;
    model = null;
    unawaited(discard(old));
  }

  void clear() {
    closed = true;
    guard?.cancel();
    clearOffer();
    if (localRequest case final id?) unawaited(cancelLocal(id));
    localRequest = null;
    tail.clear();
    pin.clear();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    clear();
    tail.dispose();
    pin.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && state != AppLifecycleState.resumed && !closed) {
      setState(clear);
    }
  }

  Future<void> verify(GoalCheckpoint expected) async {
    final item = await loadTextGoalRevision(
      handle: handle,
      id: expected.id,
      revision: expected.revision,
    );
    if (!live ||
        item.id != expected.id ||
        item.revision != expected.revision ||
        g != expected) {
      throw const FormatException('任务版本已变化。');
    }
  }

  Future<void> check() async {
    if (closed || !mounted || busy || checking) return;
    if (!widget.current()) {
      setState(clear);
      return;
    }
    if (!live) return;
    checking = true;
    final shown = g;
    final previous = offer;
    try {
      await verify(shown);
      if (!live || busy || !identical(previous, offer)) return;
      if (previous?.deviceReview case final review?) {
        if (!ChatGateway.validUntil(review.expiresUnix)) {
          setState(() {
            clearOffer();
            notice = '预览已过期，请重新核对。';
          });
        }
      }
    } catch (_) {
      if (mounted && !closed && !busy && identical(shown, g)) setState(clear);
    } finally {
      checking = false;
    }
  }

  void edit(VoidCallback update) {
    if (live && !busy) setState(update);
  }

  void apply(GoalCheckpoint next) {
    if (g.id != next.id ||
        g.origin != next.origin ||
        g.objective != next.objective ||
        g.guide != null &&
            (g.guide!.peer != next.guide?.peer ||
                g.guide!.maximumSteps != next.guide?.maximumSteps)) {
      throw const FormatException('原任务或执行位置已变化。');
    }
    g = next;
    tail.text = savedTail;
    pin.clear();
    clearOffer();
  }

  Future<void> run(Future<void> Function() action) async {
    if (!live || busy) return;
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      await verify(g);
      if (live) await action();
    } catch (e) {
      if (!live) return;
      clearOffer();
      if (localRequest case final id?) unawaited(cancelLocal(id));
      localRequest = null;
      final message = switch (e) {
        FormatException() => e.message,
        BridgeError(code: 'TEXT_LOCAL_ONLY') => ModelNeed.privateNotice,
        BridgeError(code: 'GOAL_TAIL') => '只能修改未完成的步骤，不能超出原上限、重复或清空。',
        BridgeError(code: 'GOAL_PIN') => '请从已有结果复制一段连续原文，最多 384 字节。',
        BridgeError(code: 'GOAL_PIN_LIMIT' || 'CHAT_LIMIT') =>
          '上下文空间不足。请减少指定原文或精简尚未完成的步骤。',
        BridgeError(code: 'CHAT_MODEL_CHANGED') => '请恢复原本机模型。不能切换执行位置。',
        BridgeError(
          code: 'GOAL_DEVICE_CHANGED' || 'OWNED_CHANGED' || 'OWNED_DENIED',
        ) =>
          '设备或配对已变化，请核对原设备。',
        BridgeError(code: 'GOAL_LOCAL_CORRECTION') => '本机纠正权限不能用于设备，请先关闭本机纠正。',
        BridgeError(code: 'GOAL_CHANGED') => '任务版本已变化。请核对已保存记录。',
        BridgeError(
          code: 'MODEL_NOT_CONFIGURED' || 'MODEL_SERVICE_UNAVAILABLE',
        ) =>
          '请先启动目标使用的本机模型。',
        _ => '无法确认结果。已停止，请核对记录，不会重发。',
      };
      try {
        final fresh = await loadTextGoal(handle: handle, id: g.id);
        if (!live) return;
        if (fresh.revision != g.revision) apply(fresh);
        notice = message;
      } catch (_) {
        if (mounted && !closed) clear();
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> listDevices() async {
    final entries = await widget.gateway.devices();
    if (!live) return;
    devices = entries.where(isOwnedNine).toList();
    if (devices!.isEmpty) notice = '没有默认使用 Qwen3.5 9B 的已配对设备。';
  }

  Future<void> start() async {
    final steps = TextGoal.parse(tail.text, maximum: 12);
    final next = await startReviewedGoal(
      handle: handle,
      id: g.id,
      revision: g.revision,
      steps: steps,
      peer: peer,
      allowDeviceRepair: offerRepair,
    );
    if (!live) return;
    if (next.guide == null ||
        next.guide!.peer != peer ||
        next.guide!.attempts.isNotEmpty) {
      throw const FormatException('执行位置未确认。');
    }
    apply(next);
    notice = '已保存。核对下一步后再执行。';
  }

  Future<void> amend() async {
    final remaining = TextGoal.parse(
      tail.text,
      maximum: g.guide!.maximumSteps - g.outputs.length,
    );
    final record = await reviseGuidedTail(
      handle: handle,
      id: g.id,
      revision: g.revision,
      remaining: remaining,
    );
    if (!live) return;
    apply(record);
    notice = '只修改了后续步骤，尚未发起新调用。';
  }

  Future<void> preview(bool replan) async {
    if (g.pending != null || editing || offer != null) return;
    final snapshot = await previewGuidedInput(
      handle: handle,
      id: g.id,
      revision: g.revision,
      pin: pin.text,
      replan: replan,
    );
    try {
      if (!live) return;
      final target = snapshot.deviceReview;
      if (snapshot.kind !=
              (replan
                  ? 'replan'
                  : correcting
                  ? 'repair'
                  : 'step') ||
          (target == null) != (g.guide!.peer == null) ||
          utf8.encode(snapshot.question).length > 3000) {
        throw const FormatException('预览与原计划不符。');
      }
      for (final span in snapshot.spans) {
        final value = guidedExcerpt(g, span);
        if (!snapshot.question.contains(jsonEncode(value)) ||
            span.pinned && value != pin.text) {
          throw const FormatException('预览无法对应原文。');
        }
      }
      if (pin.text.isNotEmpty && !snapshot.spans.any((s) => s.pinned)) {
        throw const FormatException('未找到指定原文。');
      }
      if (target == null) {
        model = await widget.gateway.localModel();
        if (g.modelId != null && model!.modelId != g.modelId) {
          throw const FormatException('原本机模型不匹配。');
        }
      } else if (target.peer != g.guide!.peer ||
          target.question != snapshot.question ||
          target.outputLimit != 256 ||
          target.backend != 'nvidia-llama.cpp' ||
          target.modelSha256 != LocalWeights.nine ||
          target.pathLabel?.isNotEmpty != true ||
          ModelNeed.requiresLocal(snapshot.question) ||
          !ChatGateway.validUntil(target.expiresUnix)) {
        throw const FormatException('设备、网络路径或内容无法核对。');
      }
      if (!live) return;
      await verify(g);
      if (live) offer = snapshot;
    } finally {
      if (!identical(offer, snapshot)) await discard(snapshot);
    }
  }

  Future<void> send() async {
    final shown = offer;
    if (shown == null || g.pending != null || editing || !live) return;
    offer = null;
    if (shown.deviceReview case final target?) {
      if (!ChatGateway.validUntil(target.expiresUnix)) {
        await discard(shown);
        throw const FormatException('批准已过期。');
      }
      Object? issue;
      try {
        await confirmOwnedAction(
          handle: handle,
          reviewId: target.reviewId,
          digest: target.digest,
        );
      } catch (e) {
        issue = e;
      }
      if (!live) return;
      final stored = await loadTextGoal(handle: handle, id: g.id);
      if (!live) return;
      final last = stored.guide?.attempts.lastOrNull;
      if (stored.pending != target.reviewId ||
          last?.task != target.reviewId ||
          last?.proof != target.digest ||
          last?.inputDigest != shown.digest) {
        throw issue ?? const FormatException('没有找到对应的原始请求，请先核对进度。');
      }
      apply(stored);
      await readOriginal();
      return;
    }
    final selected = model!;
    final id = await widget.gateway.prepareLocal();
    if (!live) {
      await cancelLocal(id);
      return;
    }
    localRequest = id;
    final record = await runGuidedLocal(
      handle: handle,
      id: g.id,
      revision: g.revision,
      pin: pin.text,
      replan: shown.kind == 'replan',
      digest: shown.digest,
      requestId: id,
      modelId: selected.modelId,
    );
    if (!live) return;
    localRequest = null;
    apply(record);
  }

  Future<void> readOriginal() async {
    final request = g.pending;
    if (request == null) return;
    if (g.guide!.peer == null) {
      notice = '已核对本机记录，仍未确认。没有重新执行。';
      return;
    }
    final clock = Stopwatch()..start();
    while (live && clock.elapsed < const Duration(seconds: 60)) {
      final stored = await checkGuidedReceipt(
        handle: handle,
        id: g.id,
        revision: g.revision,
        task: request,
      );
      if (!live) return;
      if (stored.guide?.attempts.lastOrNull?.task != request) {
        throw const FormatException('回执编号不符。');
      }
      if (stored.pending == null) {
        apply(stored);
        return;
      }
      if (stored.pending != request || stored.revision != g.revision) {
        throw const FormatException('原任务已变化。');
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    if (live) notice = '暂未取得完整回答，请稍后继续查询原任务。';
  }

  @override
  Widget build(BuildContext context) => view(context);
}
