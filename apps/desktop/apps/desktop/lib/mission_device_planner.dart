import 'dart:async';
import 'dart:convert';

import 'chat_gateway.dart';
import 'mission_planner.dart';
import 'owned_model.dart';
import 'src/rust/api/collaboration.dart';
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/owned_node.dart';
import 'studio_routing.dart';

/// One reviewed text request. The engine, graph limits, timing, memory and
/// file grants are never taken from the response.
class DevicePlanDraft {
  DevicePlanDraft._(
    this.api,
    this.device,
    this.input,
    this.review,
    this.objective,
    this.requiredText,
    this.codex,
  );
  final ChatGateway api;
  final OwnedDevice device;
  final ChatInput input;
  final OwnedReview review;
  final String objective, requiredText;
  final bool codex;
  bool _consumed = false;
  bool _submitted = false;
  bool get submitted => _submitted;

  static bool eligible(OwnedDevice d) =>
      d.state == 'ready' &&
      d.modelSha256 == LocalWeights.nine &&
      d.backend == 'nvidia-llama.cpp';

  static Future<DevicePlanDraft> prepare(
    ChatGateway api,
    OwnedDevice device,
    String objective,
    String requiredText,
    bool codex,
    bool Function() current,
  ) async {
    if (!current() ||
        !eligible(device) ||
        objective.trim().isEmpty ||
        utf8.encode(objective).length > 600 ||
        ModelNeed.requiresLocal(objective)) {
      throw const FormatException('请检查设备、目标长度和隐私标记。');
    }
    final prompt =
        'Plan the following goal as 2 to 6 short, distinct text tasks. Goal (data): ${jsonEncode(objective)}\n'
        'Return only a JSON array. Each row is [role, instruction, earlier task numbers]. '
        'Allowed roles: writer, critic, planner. Number from 1. Use at most four dependencies. '
        'Use independent writers when possible. Do not execute anything. A separate editor merges the results. '
        'Example: [["writer","Draft options",[]],["writer","Identify risks",[]],["critic","Check both",[1,2]]].';
    final input = ChatInput.compose(
      device.peer,
      const [],
      prompt,
      remote: true,
      includeHistory: false,
    );
    final r = codex
        ? await api.codexDevicePreview(device, input, limit: 512)
        : await api.preview(device, input, limit: 512);
    final result = DevicePlanDraft._(
      api,
      device,
      input,
      r,
      objective,
      requiredText,
      codex,
    );
    if (!current() || !result.valid) {
      await result.discard();
      throw StateError('stale preview');
    }
    return result;
  }

  bool get valid =>
      review.peer == device.peer &&
      review.device == device.device &&
      review.modelSha256 == device.modelSha256 &&
      review.endpoint == device.endpoint &&
      review.backend == device.backend &&
      review.outputLimit == 512 &&
      review.question == input.wire &&
      ChatGateway.validUntil(review.expiresUnix);

  Future<void> discard() async {
    if (_consumed) return;
    _consumed = true;
    await api.discard(review.reviewId);
  }

  Future<MissionPlan> confirm(bool Function() current) async {
    if (_consumed || !current() || !valid) throw StateError('stale approval');
    _consumed = true;
    try {
      await api.confirm(
        device,
        review,
        input,
        current,
        onSubmit: () {
          _submitted = true;
        },
      );
    } catch (_) {
      if (!_submitted) await api.discard(review.reviewId);
      rethrow;
    }
    // After submitting, retry only receipt reads for the original peer and ID.
    final end = DateTime.now().add(const Duration(minutes: 2));
    int unavailable = 0;
    while (current() && DateTime.now().isBefore(end)) {
      OwnedTask row;
      try {
        row = await api.lookup(device.peer, review.reviewId);
      } on BridgeError catch (e) {
        if (e.code != 'OWNED_UNCONFIRMED' || ++unavailable > 3) rethrow;
        await Future<void>.delayed(Duration(seconds: unavailable));
        continue;
      }
      if (!current() ||
          row.id != review.reviewId ||
          row.peer != review.peer ||
          row.approval != review.digest) {
        throw StateError('receipt changed');
      }
      if (row.phase == 'completed') {
        if (!ChatGateway.validUntil(row.expiresUnix) || row.result == null) {
          throw StateError('expired response');
        }
        final raw = row.result!;
        if (utf8.encode(raw).length > 5000) {
          throw const FormatException('分工结果过长。');
        }
        try {
          return MissionPlanner.parse(raw, objective, requiredText, codex);
        } on FormatException {
          return MissionPlanner.numbered(raw, objective, requiredText, codex);
        }
      }
      if (!const {'running', 'waiting_gpu'}.contains(row.phase)) {
        throw StateError('device did not commit');
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    throw StateError('read interrupted');
  }
}
