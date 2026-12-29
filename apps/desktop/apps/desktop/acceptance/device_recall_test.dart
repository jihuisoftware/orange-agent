// An isolated, explicitly paired device. Only an approved synthetic
// declaration may enter the question. All other material stays on this Mac.
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/memory_controller.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/owned_path.dart';
import 'package:orange_desktop/recall_transfer.dart';
import 'package:orange_desktop/src/rust/api/goals.dart' show createTextGoal;
import 'package:orange_desktop/src/rust/api/host.dart'
    show BridgeError, closeHost;
import 'package:orange_desktop/src/rust/api/memory.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('private recall binds the live authorization, exact version and one reviewed question', () async {
    final env = Platform.environment;
    final live = env['OA_RECALL_DEVICE'] == 'approved';
    final fixture = live
        ? Directory(env['ORANGE_OWNED_FIXTURE']!)
        : await Directory('/private/tmp').createTemp('oa-goal-');
    final root = fixture.resolveSymbolicLinksSync();
    expect(root, matches(RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        live ? env['ORANGE_OWNED_BRIDGE']! : env['ORANGE_GOAL_BRIDGE']!,
      ),
    );
    final h = (await openPersonalProfile('$root/client')).handle;
    final c = MemoryController(NativeMemoryCommands(h));
    final api = ChatGateway(h);
    const localScope = 'fixture-recall';
    final denied = throwsA(isA<BridgeError>());
    try {
      final peers = await api.devices();
      if (live) {
        expect(peers, hasLength(1));
        expect(isOwnedNine(peers.single), isTrue);
        expect(peers.single.endpoint, startsWith('https://127.0.0.1:'));
      } else {
        expect(peers, isEmpty);
      }
      final peer = live
          ? peers.single.peer
          : '00000000-0000-4000-8000-000000000001';
      await c.refresh();
      await c.createScope(localScope, false);
      await c.chooseScope(localScope);
      await c.open(write: true);
      expect(c.canWrite, isTrue);
      final p = (await studioProjects(handle: h)).single;
      const text = '发货城市=东京';
      const question = '发货城市是哪里？只写城市名，并标注记忆编号。';
      final query = ProjectRecallQuery(
        projectId: p.id,
        projectRevision: p.revision,
        selection: c.selection!,
        question: question,
      );
      Future<List<ProjectRecallHit>> lookup() =>
          recallProjectMemoriesV2(handle: h, query: query);
      Future<void> store(String title, String body, {int start = 0}) async {
        c.beginNew();
        await c.prepare(title: title, content: body, enabled: true);
        await c.approve();
        expect(c.error, isNull);
        final row = c.entries.singleWhere((r) => r.title == title);
        final g = await createTextGoal(
          handle: h,
          objective: title,
          criterion: 'review',
        );
        await bindGoalMemoryV3(
          handle: h,
          confirmed: true,
          selection: c.selection!,
          purpose: 'constraint',
          target: GoalMemoryTarget(
            projectId: p.id,
            projectRevision: p.revision,
            goalId: g.id,
            goalRevision: g.revision,
          ),
          excerpt: MemoryExcerpt(
            entryId: row.entryId,
            version: row.version,
            startByte: start,
            text: body.substring(start),
          ),
        );
      }

      await store('发货城市', text);
      await store('发货城市的内部备注', '[local-only] 内部备注=HIDDEN', start: 13);
      final rows = await lookup();
      final hit = rows.singleWhere((v) => v.excerpt.text == text);
      final partial = rows.singleWhere((v) => v.excerpt.startByte != 0);
      Future<OwnedReview> preview(String id) => reviewDeviceRecall(
        handle: h,
        query: query,
        peer: peer,
        receipts: [id],
      );
      await expectLater(preview('not-a-receipt'), denied);
      await expectLater(
        preview(partial.receipt),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'partial',
            'MEMORY_DEVICE_PARTIAL',
          ),
        ),
      );
      if (!live) {
        await expectLater(preview(hit.receipt), denied);
        stdout.writeln(
          'RECALL preflight forged=denied partial=denied no_device=denied',
        );
        return;
      }
      final route = (device: peers.single, path: OwnedPath.lan);
      final unused = await RecallTransfer.prepare(api, route, query, [hit]);
      expect(unused.review.question, contains(text));
      expect(unused.review.question, isNot(contains('HIDDEN')));
      await unused.discard();
      await expectLater(unused.confirm(), denied);
      expect(await listOwnedTasks(handle: h, peer: peer), isEmpty);
      final job = await RecallTransfer.prepare(api, route, query, [hit]);
      expect(await job.valid(), isTrue);
      await job.confirm();
      await expectLater(job.confirm(), throwsStateError);
      final deadline = DateTime.now().add(const Duration(seconds: 110));
      String? result;
      while (result == null && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(seconds: 1));
        result = await job.read();
      }
      expect(result, contains('东京'));
      expect(result, isNot(contains('HIDDEN')));
      final task = (await listOwnedTasks(handle: h, peer: peer)).single;
      expect(task.id, job.review.reviewId);
      expect(task.result, isNull);
      await expectLater(
        inspectOwnedTask(handle: h, peer: peer, id: task.id),
        denied,
      );
      await unlinkGoalMemory(handle: h, target: hit.target, confirmed: true);
      await expectLater(job.read(), denied);
      await c.closeAccess();
      await expectLater(job.read(), denied);
      stdout.writeln(
        'RECALL 9B approved=1 answer=true source=verified generic=denied unlinked=denied revoked=denied',
      );
    } finally {
      await c.closeAccess();
      c.dispose();
      await closeHost(handle: h);
      RustLib.dispose();
      if (!live) await fixture.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
