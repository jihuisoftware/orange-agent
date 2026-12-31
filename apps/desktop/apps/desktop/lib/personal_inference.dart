import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;

import 'src/rust/api/gateway.dart' show codexSharedOffers;
import 'src/rust/api/owned_node.dart';
import 'src/rust/api/personal_order.dart';
import 'src/rust/api/personal_result.dart';
import 'src/rust/api/personal_stream.dart';
import 'src/rust/api/studio.dart';
import 'studio_budget.dart';

/// One typed operation per authority boundary. The result of a market search
/// cannot stand in for an upload, spending approval or committed answer.
sealed class InferenceStage<T> {
  const InferenceStage();
  String get model;
  int get outputLimit;
  Future<T> run(String handle);
}

/// Freeze the reviewed ordinals before awaiting any provider. The Rust journal
/// independently checks the revision and renders this same bounded history.
class SessionInput {
  SessionInput(this.session, String text, StudioContext context)
    : question = text.trim(),
      selection = StudioContext(
        ordinals: context.ordinals.sublist(0).asUnmodifiableView(),
        protocol: context.protocol,
        outputLimit: context.outputLimit,
      ) {
    if (question.isEmpty ||
        question.contains('\u0000') ||
        session.head.unconfirmed ||
        session.head.archived ||
        selection.ordinals.length > 8 ||
        !StudioBudget.limits.contains(selection.outputLimit)) {
      throw const FormatException('输入或会话状态无效');
    }
    final buffer = StringBuffer();
    var previous = 0;
    var used = utf8.encode(question).length;
    for (final index in selection.ordinals) {
      if (index <= previous || index > session.turns.length) {
        throw const FormatException('引用已变化');
      }
      final turn = session.turns[index - 1];
      if (turn.usage?.selection.protocol.startsWith('partial:') == true) {
        throw const FormatException('未完成回答不作为历史引用。');
      }
      used +=
          utf8.encode(turn.question).length +
          utf8.encode(turn.answer).length +
          64;
      buffer.write('用户：${turn.question}\n助手：${turn.answer}\n\n');
      previous = index;
    }
    if (used > 3000) throw const FormatException('请减少引用或缩短问题');
    if (buffer.isNotEmpty) buffer.write('用户：');
    buffer.write(question);
    payload = buffer.toString();
  }

  final StudioSession session;
  final String question;
  final StudioContext selection;
  late final String payload;
  SessionHead get head => session.head;

  Future<String> enqueue(
    String handle, {
    String? localId,
    OwnedDevice? device,
    String? networkReview,
    required bool priority,
    required bool codex,
    String? after,
  }) {
    if ((localId == null) == (device == null)) throw StateError('请选择一个执行位置');
    return enqueueStudioJobV3(
      codex: codex,
      handle: handle,
      id: head.id,
      revision: head.revision,
      modelId: localId,
      device: device,
      networkReview: networkReview,
      selection: selection,
      priority: priority,
      after: after,
    );
  }
}

final class LocalTurn extends InferenceStage<StudioSession> {
  const LocalTurn(this.input, this.model, this.request);
  final SessionInput input;
  @override
  final String model;
  final String request;
  @override
  int get outputLimit => input.selection.outputLimit;
  @override
  Future<StudioSession> run(String handle) async {
    final room = await sendStudioTurn(
      handle: handle,
      id: input.head.id,
      revision: input.head.revision,
      requestId: request,
      modelId: model,
      question: input.question,
      selection: input.selection,
    );
    final selection = room.turns.lastOrNull?.usage?.selection;
    if (room.head.id != input.head.id ||
        room.head.projectId != input.head.projectId ||
        room.modelId != model ||
        room.head.unconfirmed ||
        room.turns.length != input.session.turns.length + 1 ||
        room.turns.last.question != input.question ||
        selection == null ||
        selection.outputLimit != outputLimit ||
        (selection.protocol != input.selection.protocol &&
            !(input.selection.protocol == 'chat_completions' &&
                selection.protocol == 'partial:chat_completions')) ||
        !listEquals(selection.ordinals, input.selection.ordinals)) {
      throw StateError('本机回执不匹配');
    }
    return room;
  }
}

final class PairedTurn extends InferenceStage<OwnedReview> {
  const PairedTurn(this.input, this.device);
  final SessionInput input;
  final OwnedDevice device;
  @override
  String get model => device.modelSha256;
  @override
  int get outputLimit => input.selection.outputLimit;
  @override
  Future<OwnedReview> run(String handle) => reviewStudioDevice(
    handle: handle,
    id: input.head.id,
    revision: input.head.revision,
    peer: device.peer,
    modelSha256: model,
    question: input.question,
    selection: input.selection,
  );
}

final class SharedSearch extends InferenceStage<List<OrderOffer>> {
  const SharedSearch(this.draft, this.pairing, {required this.codex});
  final OrderDraft draft;
  final String pairing;
  final bool codex;
  @override
  String get model => draft.modelSha256;
  @override
  int get outputLimit => draft.outputLimit;
  @override
  Future<List<OrderOffer>> run(String handle) {
    if (draft.consentToUpload ||
        draft.prompt.trim().isEmpty ||
        draft.prompt.contains('\u0000') ||
        utf8.encode(draft.prompt).length > (codex ? 8192 : 65536) ||
        outputLimit < 1 ||
        outputLimit > 4096 ||
        model.isEmpty ||
        pairing.isEmpty) {
      throw StateError('请核对模型、输入及授权');
    }
    final search = codex ? codexSharedOffers : discoverScopedTextOffers;
    return search(handle: handle, pairingHandle: pairing, draft: draft);
  }
}

/// A preview is replaceable and never itself a receipt. The identity of a
/// committed shared answer may not change on a subsequent status poll.
abstract final class InferenceStream {
  static String prefix(String previous, String next) =>
      next.startsWith(previous) ? next : previous;

  static bool matches(
    TextResultKey key,
    LiveTextFrame frame, {
    required (String, String)? binding,
    required bool commitPending,
    required TextAnswer? committed,
  }) {
    final receipt = frame.receipt;
    if (receipt.jobId != key.jobId ||
        receipt.invocationId != key.invocationId ||
        binding != null &&
            binding != (frame.connectionGeneration, frame.streamId) ||
        commitPending && frame.committed == null ||
        (receipt.execution == 'succeeded') != (frame.committed != null) ||
        committed != null && frame.committed != committed) {
      return false;
    }
    return frame.temporary == null ||
        (receipt.execution == 'running' &&
            frame.attemptId != null &&
            frame.previewSeq != null);
  }
}
