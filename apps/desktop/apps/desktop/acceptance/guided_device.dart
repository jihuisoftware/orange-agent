// Only run under scripts/check-device-goal.py --guided. Independent foreground
// clients, synthetic text, no existing identities, no retries of submissions.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/goals.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void require(bool pass, String reason) {
  if (!pass) throw StateError('guided: $reason');
}

Future<void> refused(Future<dynamic> Function() work, String code) async {
  try {
    await work();
  } on BridgeError catch (e) {
    require(e.code == code, 'unexpected refusal');
    return;
  }
  throw StateError('guided: missing refusal');
}

const steps = [
  'Source order: item OR-842, quantity 37. Output only this short line exactly: OR-842 | 37',
  'Draft a short record from the order.',
];
const finalStep =
    'Return ONLY a JSON object with fields item (the item code string from the source) and qty (the integer quantity). Use the original values. No markdown or explanation.';

Future<void> main(List<String> args) async {
  final phase = args.single;
  final root = Directory(Platform.environment['ORANGE_OWNED_FIXTURE']!)
      .resolveSymbolicLinksSync();
  require(
    RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$').hasMatch(root),
    'profile',
  );
  await RustLib.init(
    externalLibrary: ExternalLibrary.open(
      Platform.environment['ORANGE_OWNED_BRIDGE']!,
    ),
  );
  final h = (await openPersonalProfile('$root/client')).handle;
  final log = File('$root/review-id.json');
  late String peer;
  late GoalCheckpoint g;

  Future<GoalInputPreview> prepare({
    String pin = '',
    bool replan = false,
  }) async {
    final v = await previewGuidedInput(
      handle: h,
      id: g.id,
      revision: g.revision,
      pin: pin,
      replan: replan,
    );
    final d = v.deviceReview!;
    require(
      d.peer == peer &&
          d.modelSha256 == LocalWeights.nine &&
          d.backend == 'nvidia-llama.cpp' &&
          d.outputLimit == 256 &&
          d.question == v.question &&
          d.pathLabel != null &&
          utf8.encode(v.question).length <= 3000,
      'reviewed payload',
    );
    return v;
  }

  Future<void> send(GoalInputPreview view) async {
    final r = view.deviceReview!;
    final before = g.guide!.attempts.length;
    await confirmOwnedAction(handle: h, reviewId: r.reviewId, digest: r.digest);
    g = await loadTextGoal(handle: h, id: g.id);
    final last = g.guide!.attempts.last;
    require(
      g.pending == r.reviewId &&
          last.task == r.reviewId &&
          last.proof == r.digest &&
          last.inputDigest == view.digest &&
          last.kind == view.kind &&
          g.guide!.attempts.length == before + 1 &&
          last.state == 'pending',
      'atomic reservation',
    );
    await refused(
      () => previewGuidedInput(
        handle: h,
        id: g.id,
        revision: g.revision,
        pin: '',
        replan: false,
      ),
      'GOAL_CHANGED',
    );
  }

  Future<void> receive() async {
    final id = g.pending!;
    final start = Stopwatch()..start();
    while (g.pending != null && start.elapsed < const Duration(seconds: 92)) {
      g = await checkGuidedReceipt(
        handle: h,
        id: g.id,
        revision: g.revision,
        task: id,
      );
      if (g.pending != null) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    final entry = g.guide!.attempts.last;
    require(
      g.pending == null && entry.task == id && entry.state == 'completed',
      'original result',
    );
    await refused(
      () => checkGuidedReceipt(
        handle: h,
        id: g.id,
        revision: g.revision,
        task: id,
      ),
      'GOAL_CHANGED',
    );
  }

  try {
    if (phase == 'probe') {
      require((await listTextGoals(handle: h)).isEmpty, 'fresh profile');
      stdout.writeln('GUIDED fresh=true');
      return;
    }
    if (phase == 'submit') {
      require(
        !log.existsSync() &&
            (await listOwnedDevices(handle: h)).isEmpty &&
            (await listTextGoals(handle: h)).isEmpty,
        'clean start',
      );
      final raw = File('$root/pair.json').readAsStringSync();
      final url = Uri.parse(jsonDecode(raw)['endpoint']);
      require(url.scheme == 'https' && url.host == '127.0.0.1', 'loopback');
      final pair = await reviewOwnedModelPair(handle: h, offerJson: raw);
      require(
        pair.modelSha256 == LocalWeights.nine &&
            pair.backend == 'nvidia-llama.cpp',
        '9B only',
      );
      await confirmOwnedAction(
        handle: h,
        reviewId: pair.reviewId,
        digest: pair.digest,
      );
      peer = (await listOwnedDevices(handle: h)).single.peer;
      g = await createTextGoal(
        handle: h,
        objective: 'Prepare a precise order record. Follow only the current step. Keep the item code and quantity unchanged.',
        criterion: 'item',
      );
      g = await setGoalRules(
        handle: h,
        id: g.id,
        revision: g.revision,
        rules: const GoalRules(
          format: 'json',
          fields: ['item', 'qty'],
          forbidden: '',
          minimumChars: 0,
          repairOnce: false,
        ),
      );
      g = await startReviewedGoal(
        handle: h,
        id: g.id,
        revision: g.revision,
        steps: steps,
        peer: peer,
        allowDeviceRepair: false,
      );
      require(
        g.guide!.attempts.isEmpty && g.guide!.maximumSteps == 2,
        'budget',
      );
      final discard = await prepare();
      await discardOwnedReview(
        handle: h,
        reviewId: discard.deviceReview!.reviewId,
      );
      require(
        (await listOwnedTasks(handle: h, peer: peer)).isEmpty,
        'no side effects',
      );
      final first = await prepare();
      require(
        first.spans.isEmpty &&
            first.question.endsWith(steps.first) &&
            !first.question.contains(steps.last),
        'first scope',
      );
      log.createSync(exclusive: true);
      log.writeAsStringSync(
        jsonEncode({
          'peer': peer,
          'id': g.id,
          'first': first.deviceReview!.reviewId,
        }),
        flush: true,
      );
      await send(first);
      stdout.writeln(
        'GUIDED first=reserved discarded=1 budget=3 output_cap=768',
      );
      return;
    }
    require(phase == 'replan' || phase == 'finish', 'known phase');
    final saved = jsonDecode(log.readAsStringSync());
    peer = saved['peer'];
    g = await loadTextGoal(handle: h, id: saved['id']);
    require(
      g.guide!.peer == peer &&
          g.guide!.attempts.first.task == saved['first'] &&
          g.pending != null,
      'reopen',
    );
    if (phase == 'replan') {
      require(
        g.outputs.isEmpty && g.guide!.attempts.length == 1,
        'pending first',
      );
      await receive();
      require(
        g.outputs.single.contains('OR-842') && g.outputs.single.contains('37'),
        'source facts',
      );
      await refused(
        () => prepare(pin: 'never present in the result'),
        'GOAL_PIN',
      );
      final plan = await prepare(pin: 'OR-842', replan: true);
      require(
        plan.kind == 'replan' &&
            plan.spans.where((s) => s.pinned).single.step == 1 &&
            plan.question.contains('OR-842') &&
            plan.question.contains('37'),
        'pinned replan',
      );
      await send(plan);
      stdout.writeln(
        'GUIDED reopen=first facts=2 pin_checked=true replan=reserved',
      );
      return;
    }
    try {
      require(
        g.guide!.attempts.length == 2 &&
            g.guide!.attempts.last.kind == 'replan',
        'reopen suggestion',
      );
      await receive();
      require(
        g.steps.last == steps.last &&
            g.guide!.suggestion!.trim().isNotEmpty &&
            g.outputs.length == 1,
        'proposal only',
      );
      await refused(() => prepare(replan: true), 'GOAL_CHANGED');
      await refused(
        () => reviseGuidedTail(
          handle: h,
          id: g.id,
          revision: g.revision,
          remaining: ['extra', 'over limit'],
        ),
        'GOAL_TAIL',
      );
      final old = await prepare();
      final before = g.outputs.single;
      g = await reviseGuidedTail(
        handle: h,
        id: g.id,
        revision: g.revision,
        remaining: [finalStep],
      );
      require(
        g.steps.first == steps.first &&
            g.outputs.single == before &&
            g.guide!.amendments.single.replaced.single == steps.last,
        'prefix',
      );
      await refused(
        () => confirmOwnedAction(
          handle: h,
          reviewId: old.deviceReview!.reviewId,
          digest: old.deviceReview!.digest,
        ),
        'GOAL_CHANGED',
      );
      require(
        (await listOwnedTasks(handle: h, peer: peer)).length == 2,
        'stale approval',
      );
      final last = await prepare();
      require(
        last.kind == 'step' &&
            last.spans.single.step == 1 &&
            last.question.contains('OR-842') &&
            last.question.contains('37') &&
            !last.question.contains(steps.last),
        'review evidence',
      );
      await send(last);
      await receive();
      require(
        g.outputs.length == 2 && g.delivery!.issues.isEmpty,
        'validated delivery',
      );
      final parsed = jsonDecode(g.outputs.last);
      require(
        parsed['item'] == 'OR-842' && parsed['qty'] == 37,
        'final values',
      );
      g = await acceptTextGoal(handle: h, id: g.id, revision: g.revision);
      require(
        g.accepted &&
            g.guide!.attempts.map((a) => a.task).toSet().length == 3 &&
            (await listOwnedTasks(handle: h, peer: peer)).length == 3,
        'no replay',
      );
    } finally {
      final rows = await listOwnedTasks(handle: h, peer: peer);
      for (final r in rows) {
        await forgetOwnedTask(handle: h, peer: peer, id: r.id);
      }
      await revokeOwnedDevice(handle: h, peer: peer);
      final current = await loadTextGoal(handle: h, id: g.id);
      await deleteTextGoal(handle: h, id: g.id, revision: current.revision);
      require((await listTextGoals(handle: h)).isEmpty, 'cleanup');
    }
    stdout.writeln(
      'GUIDED reopen=replan revised=1 preserved=1 stale=denied accepted=true item=OR-842 qty=37 calls=3 replay=0 deleted=true revoked=true',
    );
  } finally {
    await closeHost(handle: h);
    RustLib.dispose();
  }
}
