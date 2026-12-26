import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/mission_device_planner.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/src/rust/api/collaboration.dart' as agents;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('approved Ubuntu planner submits once and grants no execution authority', () async {
    final folder = Platform.environment['ORANGE_OWNED_FIXTURE']!;
    expect(folder, matches(RegExp(r'^/private/tmp/oa-own-[a-zA-Z0-9_-]+$')));
    final offer = File('$folder/pair.json').readAsStringSync();
    final wire = jsonDecode(offer);
    expect(wire['endpoint'], startsWith('https://127.0.0.1:'));
    expect(wire['model_sha256'], LocalWeights.nine);
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_OWNED_BRIDGE']!,
      ),
    );
    final handle = (await host.initializeHost(
      applicationDataDirectory: '$folder/client',
    )).handle;
    try {
      final pairing = await node.reviewOwnedModelPair(
        handle: handle,
        offerJson: offer,
      );
      await node.confirmOwnedAction(
        handle: handle,
        reviewId: pairing.reviewId,
        digest: pairing.digest,
      );
      final api = ChatGateway(handle);
      final device = (await api.devices()).single;
      expect(DevicePlanDraft.eligible(device), isTrue);
      Future<DevicePlanDraft> prepare(String text) => DevicePlanDraft.prepare(
        api,
        device,
        text,
        'LOCAL_CHECK_ONLY',
        false,
        () => true,
      );
      await expectLater(
        prepare('[仅本机] no transmission'),
        throwsFormatException,
      );
      const goal =
          'Compare two alternatives for a small garden. Independently assess cost and maintenance, then review both findings.';
      final cancelled = await prepare(goal);
      await cancelled.discard();
      await expectLater(cancelled.confirm(() => true), throwsStateError);
      expect(
        await node.listOwnedTasks(handle: handle, peer: device.peer),
        isEmpty,
      );
      final request = await prepare(goal);
      expect(request.review.question, contains(goal));
      expect(request.review.question, isNot(contains('LOCAL_CHECK_ONLY')));
      expect(request.input.history, isEmpty);
      expect(request.input.excerpts, isEmpty);
      expect(request.valid, isTrue);
      final plan = await request.confirm(() => true);
      await expectLater(request.confirm(() => true), throwsStateError);
      expect(plan.automatic, isFalse);
      expect(plan.engine, isNull);
      expect(plan.assignments.length, inInclusiveRange(3, 9));
      expect(plan.assignments.last.role, 'editor');
      expect(plan.assignments.last.requiredText, 'LOCAL_CHECK_ONLY');
      expect(await agents.listMissions(handle: handle), isEmpty);
      final task = (await node.listOwnedTasks(
        handle: handle,
        peer: device.peer,
      )).single;
      expect(task.id, request.review.reviewId);
      expect(task.phase, 'completed');
      await node.forgetOwnedTask(
        handle: handle,
        peer: device.peer,
        id: task.id,
      );
      await node.revokeOwnedDevice(handle: handle, peer: device.peer);
      expect(await api.devices(), isEmpty);
      debugPrint(
        'DEVICE_PLAN previews=2 submissions=1 missions=0 replay=denied private=denied steps=${plan.assignments.length}',
      );
    } finally {
      await host.closeHost(handle: handle);
      RustLib.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
