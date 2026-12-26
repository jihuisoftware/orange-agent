// One synthetic goal on an ephemeral loopback-only test peer. The parent
// runs submission and recovery as separate processes and never retries submit.
import 'dart:async';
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

void require(bool yes, String stage) {
  if (!yes) throw StateError('Goal planning check failed at $stage');
}

const goal =
    'Create a two-step plan for drafting a welcome message to new library visitors. Use exactly two short numbered instructions, one per line.';
const criterion = 'CHECK_MUST_STAY_LOCAL';

Future<void> main(List<String> args) async {
  final phase = args.single;
  final root = Directory(Platform.environment['ORANGE_OWNED_FIXTURE']!)
      .resolveSymbolicLinksSync();
  require(
    RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$').hasMatch(root),
    'isolated profile',
  );
  await RustLib.init(
    externalLibrary: ExternalLibrary.open(
      Platform.environment['ORANGE_OWNED_BRIDGE']!,
    ),
  );
  String? opened;
  try {
    final h = (await openPersonalProfile('$root/client')).handle;
    opened = h;
    final ticket = File('$root/goal.json');
    if (phase == 'probe') {
      require((await listTextGoals(handle: h)).isEmpty, 'fresh host');
      stdout.writeln('GOAL fresh=true');
      return;
    }
    if (phase == 'submit') {
      require(
        !ticket.existsSync() &&
            (await listOwnedDevices(handle: h)).isEmpty &&
            (await listTextGoals(handle: h)).isEmpty,
        'single submission',
      );
      final raw = File('$root/pair.json').readAsStringSync();
      final json = jsonDecode(raw);
      final url = Uri.parse(json['endpoint'] as String);
      require(
        url.scheme == 'https' &&
            url.host == '127.0.0.1' &&
            json['model_sha256'] == LocalWeights.nine,
        '9B tunnel',
      );
      final pair = await reviewOwnedModelPair(handle: h, offerJson: raw);
      require(
        pair.modelSha256 == LocalWeights.nine &&
            pair.backend == 'nvidia-llama.cpp',
        'GPU',
      );
      await confirmOwnedAction(
        handle: h,
        reviewId: pair.reviewId,
        digest: pair.digest,
      );
      final device = (await listOwnedDevices(handle: h)).single;
      final g = await createTextGoal(
        handle: h,
        objective: goal,
        criterion: criterion,
      );
      Future<GoalPlanningPreview> preview() => previewDeviceGoalPlan(
        handle: h,
        id: g.id,
        revision: g.revision,
        peer: device.peer,
      );
      final first = await preview();
      await discardOwnedReview(handle: h, reviewId: first.review.reviewId);
      require(
        (await listOwnedTasks(handle: h, peer: device.peer)).isEmpty,
        'discard',
      );
      final review = (await preview()).review;
      require(
        review.question!.endsWith(goal) &&
            !review.question!.contains(criterion) &&
            review.modelSha256 == LocalWeights.nine &&
            review.peer == device.peer &&
            review.outputLimit == 256 &&
            review.reviewId != first.review.reviewId,
        'scope',
      );
      ticket.createSync(exclusive: true);
      ticket.writeAsStringSync(
        jsonEncode({'id': g.id, 'task': review.reviewId, 'peer': device.peer}),
        flush: true,
      );
      await confirmOwnedAction(
        handle: h,
        reviewId: review.reviewId,
        digest: review.digest,
      );
      final saved = await loadTextGoal(handle: h, id: g.id);
      require(
        saved.pending == review.reviewId &&
            saved.planning?.proof == review.digest &&
            saved.planning?.state == 'pending' &&
            saved.steps.isEmpty,
        'reserved',
      );
      stdout.writeln(
        'GOAL submitted=1 discarded=1 criterion_sent=false pending=true',
      );
      return;
    }
    require(phase == 'read', 'phase');
    final ids = jsonDecode(ticket.readAsStringSync());
    final id = ids['id'] as String;
    final task = ids['task'] as String;
    final peer = ids['peer'] as String;
    var saved = await loadTextGoal(handle: h, id: id);
    require(
      saved.pending == task &&
          saved.planning?.peer == peer &&
          saved.criterion == criterion,
      'reopen',
    );
    try {
      final watch = Stopwatch()..start();
      while (saved.pending != null &&
          watch.elapsed < const Duration(seconds: 90)) {
        saved = await checkDeviceGoalPlan(
          handle: h,
          id: id,
          revision: saved.revision,
          task: task,
        );
        if (saved.pending != null) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
      require(
        saved.planning?.state == 'completed' &&
            saved.planning?.task == task &&
            saved.pending == null &&
            saved.proposal.isNotEmpty &&
            !saved.accepted &&
            saved.modelId == null &&
            saved.steps.isEmpty &&
            saved.outputs.isEmpty,
        'draft only',
      );
      final steps = await draftOwnedGoal(
        handle: h,
        id: id,
        revision: saved.revision,
      );
      require(
        steps.length == 2 && steps.last.requiredText == criterion,
        'two editable steps',
      );
      require(
        (await listOwnedTasks(handle: h, peer: peer)).single.id == task,
        'single request',
      );
    } finally {
      await forgetOwnedTask(handle: h, peer: peer, id: task);
      await revokeOwnedDevice(handle: h, peer: peer);
      await deleteTextGoal(handle: h, id: id, revision: saved.revision);
      require((await listTextGoals(handle: h)).isEmpty, 'cleanup');
    }
    stdout.writeln(
      'GOAL recovered=true steps=2 executed=0 requests=1 revoked=true',
    );
  } finally {
    if (opened != null) await closeHost(handle: opened);
    RustLib.dispose();
  }
}
