// A temporary TLS passage is shut before the relay is activated. A direct
// HTTP fallback would fail the directory, submission and recovery checks.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/studio_context.dart';
import 'package:orange_desktop/studio_controller.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/src/rust/api/studio.dart' as studio;
import 'package:orange_desktop/src/rust/api/resources.dart' as resources;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = Platform.environment['ORANGE_LINK_TRIAL']!;
  Future<String> wait(String name) async {
    final f = File('$root/$name');
    final deadline = DateTime.now().add(
      Duration(seconds: name == 'worker-active' ? 100 : 50),
    );
    while (!f.existsSync()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Missing fixture barrier $name');
      }
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    return f.readAsStringSync();
  }

  void signal(String name, Object value) {
    final f = File('$root/$name.pending');
    f.writeAsStringSync(jsonEncode(value), flush: true);
    f.renameSync('$root/$name');
  }

  test('verified pair, LAN cut, reviewed path, single submission, restart and revoke', () async {
    expect(root, startsWith('/private/tmp/oa-link-ui-'));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_LINK_LIB']!,
      ),
    );
    final user = Directory('$root/host')..createSync();
    var h = '';
    try {
      final opened = await host.initializeHost(
        applicationDataDirectory: user.path,
      );
      h = opened.handle;
      expect(opened.runtimeVersion, matches(RegExp(r'^\d+\.\d+\.\d+$')));
      final source = Platform.environment['ORANGE_EXPECT_RUNTIME_COMMIT'];
      if (source != null) expect(opened.runtimeSourceCommit, source);
      signal('ready', true);
      final offer = await wait('offer');
      expect(
        Uri.parse(jsonDecode(offer)['endpoint'] as String).host,
        '127.0.0.1',
      );
      final pair = await node.reviewOwnedModelPair(handle: h, offerJson: offer);
      await node.confirmOwnedAction(
        handle: h,
        reviewId: pair.reviewId,
        digest: pair.digest,
      );
      final peer = pair.peer;
      expect(await node.readOwnedLink(handle: h, peer: peer), isNull);
      final pending = await node.requestOwnedLink(
        handle: h,
        peer: peer,
        confirmed: true,
      );
      expect(pending.state, 'pending');
      signal('request', {
        'peer': peer,
        'id': pending.requestId,
        'caller': pending.caller,
      });
      await wait('approved');
      final view = await node.refreshOwnedLink(handle: h, peer: peer);
      expect(view.state, 'offered');
      expect(view.relay, startsWith('http://127.0.0.1:'));
      final direct = Platform.environment['ORANGE_LINK_DIRECT'] == '1';
      final adaptive = Platform.environment['ORANGE_LINK_ADAPTIVE'] == '1';
      final wanLab = Platform.environment['ORANGE_WAN_LAB'] == '1';
      if (adaptive && wanLab) {
        expect(view.adaptiveCaller, '127.0.0.1');
        expect(view.adaptiveNode, '127.0.0.1');
      }
      expect(view.adaptiveNode != null, adaptive);
      expect(view.adaptiveCaller != null, adaptive);
      expect(view.observedPath, isNull);
      expect(view.directNode != null, direct);
      expect(view.directCaller != null, direct);
      expect(view.directActive, isFalse);
      Future<void> denied(Future<node.NetworkLink> call, String code) =>
          expectLater(
            call,
            throwsA(
              isA<host.BridgeError>().having((e) => e.code, 'code', code),
            ),
          );
      signal('reviewed', true);
      await wait('cut');
      await denied(
        node.activateReviewedLinkV2(
          handle: h,
          peer: peer,
          requestId: view.requestId,
          bindingId: view.bindingId!,
          reviewDigest: view.reviewDigest!,
          allowCandidateExchange: !adaptive,
          confirmed: true,
        ),
        'OWNED_CHANGED',
      );
      final activated = await node.activateReviewedLinkV2(
        allowCandidateExchange: adaptive,
        handle: h,
        peer: peer,
        requestId: view.requestId,
        bindingId: view.bindingId!,
        reviewDigest: view.reviewDigest!,
        confirmed: true,
      );
      expect(activated.state, 'active');
      expect(activated.directActive, isFalse);
      if (adaptive) {
        final snapshot = await node.readOwnedLink(handle: h, peer: peer);
        expect(snapshot?.observedPath, anyOf('direct', 'relay'));
        if (wanLab) expect(snapshot?.observedPath, 'relay');
        debugPrint(
          'NETWORK_ADAPTIVE selected=${snapshot?.observedPath} paired=true',
        );
      }
      Future<node.NetworkLink> choose(
        node.NetworkLink snapshot,
        bool value, {
        bool confirmed = true,
      }) => node.selectOwnedPath(
        handle: h,
        peer: peer,
        requestId: snapshot.requestId,
        reviewDigest: snapshot.reviewDigest!,
        direct: value,
        confirmed: confirmed,
      );
      if (direct) {
        await denied(
          choose(activated, true, confirmed: false),
          'OWNED_INVALID',
        );
        await denied(choose(view, true), 'OWNED_CHANGED');
        expect((await choose(activated, true)).directActive, isTrue);
      } else {
        await denied(choose(activated, true), 'NETWORK_LINK_PENDING');
      }
      final items = await studio.studioModelDirectoryV2(
        handle: h,
        includeOwned: true,
      );
      expect(items.single.device?.peer, peer);
      expect(items.single.availability, 'idle');
      final path = await node.readOwnedLink(handle: h, peer: peer);
      expect(items.single.networkReview, isNotNull);
      expect(items.single.networkReview, path?.reviewDigest);
      expect(
        items.single.pathLabel,
        contains(
          adaptive
              ? '自动直连'
              : direct
              ? '私网直连'
              : '指定中继',
        ),
      );
      if (direct) {
        expect(items.single.networkReview, isNot(activated.reviewDigest));
      }
      if (Platform.environment['ORANGE_LINK_OUTAGE'] == '1') {
        signal('read-begin', true);
        await wait('read-go');
        for (var i = 0; i < 16; i++) {
          final info = await node.inspectOwnedDevice(handle: h, peer: peer);
          expect(info.peer, peer);
        }
        signal('read-end', true);
        await wait('read-checked');
      }
      final handoff = Platform.environment['ORANGE_OWNER_HANDOFF'] == '1';
      if (handoff) {
        signal('owner-ready', true);
        await wait('worker-active');
        final readiness = await node.inspectOwnedReadiness(
          handle: h,
          peer: peer,
        );
        expect(readiness.state, 'owner_wait');
      }
      const question =
          'Repeat this exact verification token without commentary: ORANGE_DESK_518';
      final room = wanLab
          ? await studio.createStudioSession(handle: h, projectId: 'personal')
          : null;
      if (room != null) {
        // The user's previous LAN selection cannot consent to the new route.
        // The device sees neither a submission nor a reservation.
        final stale = await studio.reviewStudioDevice(
          handle: h,
          id: room.head.id,
          revision: room.head.revision,
          peer: peer,
          modelSha256: items.single.modelSha256,
          question: question,
          selection: TurnChoices().plan(const [], question).selection,
        );
        expect(stale.networkReview, isNotNull);
        expect(stale.networkReview, items.single.networkReview);
        await expectLater(
          studio.submitStudioDeviceV2(
            handle: h,
            id: room.head.id,
            reviewId: stale.reviewId,
            digest: stale.digest,
          ),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'STUDIO_ROUTE_CHANGED',
            ),
          ),
        );
        final unchanged = await studio.openStudioSession(
          handle: h,
          id: room.head.id,
        );
        expect(unchanged.head.revision, room.head.revision);
        expect(unchanged.pendingPeer, isNull);
        expect(await node.listOwnedTasks(handle: h, peer: peer), isEmpty);
        debugPrint(
          'NETWORK_COMPOSER stale=denied reservations=0 unchanged=true',
        );
      }
      final review = room == null
          ? await node.reviewOwnedText(handle: h, peer: peer, text: question)
          : await studio.reviewStudioDevice(
              handle: h,
              id: room.head.id,
              revision: room.head.revision,
              peer: peer,
              modelSha256: items.single.modelSha256,
              question: question,
              selection: TurnChoices().plan(const [], question).selection,
            );
      expect(review.pathLabel, items.single.pathLabel);
      expect(review.networkReview, items.single.networkReview);
      if (room == null) {
        await node.confirmOwnedAction(
          handle: h,
          reviewId: review.reviewId,
          digest: review.digest,
        );
      } else {
        expect(review.question, question);
        expect(
          review.outputLimit,
          TurnChoices().plan(const [], question).selection.outputLimit,
        );
        expect(review.outputLimit, greaterThan(512));
        expect(review.peer, peer);
        final submitted = await studio.submitStudioDeviceV2(
          networkReview: items.single.networkReview,
          handle: h,
          id: room.head.id,
          reviewId: review.reviewId,
          digest: review.digest,
        );
        expect(submitted.pendingPeer, peer);
      }
      if (handoff) {
        final task = (await node.listOwnedTasks(handle: h, peer: peer)).single;
        expect(task.id, review.reviewId);
        expect(task.phase, 'waiting_gpu');
        expect(task.result, isNull);
      }
      if (wanLab) {
        expect(direct, isFalse);
        expect(activated.directNode, isNull);
        signal('lab-submitted', review.reviewId);
        await wait('lab-cut');
      }
      await host.closeHost(handle: h);
      h = "";
      // Close signals the prior actor; the SQLite lock survives until
      // that actor exits. Only retry opening this same temporary profile.
      final deadlineToOpen = DateTime.now().add(const Duration(seconds: 8));
      while (h.isEmpty) {
        try {
          h = (await host.initializeHost(applicationDataDirectory: user.path))
              .handle;
        } on host.BridgeError catch (e) {
          if (e.code != 'HOST_BUSY' || DateTime.now().isAfter(deadlineToOpen)) {
            rethrow;
          }
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      }
      expect(
        (await node.readOwnedLink(handle: h, peer: peer))?.state,
        'active',
      );
      if (room != null) {
        final pending = (await node.listOwnedTasks(
          handle: h,
          peer: peer,
        )).single;
        expect(pending.id, review.reviewId);
        expect(pending.approval, review.digest);
        final controller = StudioController(ChatGateway(h));
        try {
          await controller.open(room.head.id);
          expect(controller.room?.pendingPeer, peer);
          var observedOffline = false;
          controller.addListener(() {
            if (controller.reconnectingDevice && !observedOffline) {
              observedOffline = true;
              signal('lab-offline', pending.id);
            }
          });
          // The controller is the same one used by the conversation view.
          // Only resume once. The gateway stays down until a read actually fails.
          final result = controller.resumeDevice();
          await wait('lab-restored');
          final recovery = Stopwatch()..start();
          await result;
          recovery.stop();
          expect(observedOffline, isTrue);
          expect(controller.reconnectingDevice, isFalse);
          expect(controller.notice, isNull);
          expect(controller.room?.head.id, room.head.id);
          expect(controller.room?.pendingPeer, isNull);
          final turn = controller.room!.turns.single;
          expect(turn.question, question);
          expect(turn.answer, contains('ORANGE_DESK_518'));
          final head = controller.room!.head;
          final id = await resources.backupSession(
            handle: h,
            session: head.id,
            revision: head.revision,
          );
          final snap = (await resources.inspectSessionBackups(
            handle: h,
            session: head.id,
          )).single;
          expect(snap.valid, isTrue);
          expect(snap.id, id);
          final branch = await resources.restoreSessionBackup(
            handle: h,
            id: id,
            revision: snap.revision,
            sessionRevision: snap.sessionRevision,
          );
          final restored = await studio.openStudioSession(
            handle: h,
            id: branch,
          );
          expect(branch, isNot(head.id));
          expect(restored.head.projectId, head.projectId);
          expect(restored.turns.single.question, question);
          expect(restored.turns.single.answer, turn.answer);
          expect(
            restored.turns.single.usage?.outputTokens,
            turn.usage?.outputTokens,
          );
          expect(restored.draft, isEmpty);
          expect(restored.pendingPeer, isNull);
          expect(restored.head.unconfirmed, isFalse);
          expect(
            (await studio.openStudioSession(
              handle: h,
              id: head.id,
            )).turns.single.answer,
            turn.answer,
          );
          debugPrint(
            'NETWORK_BACKUP answer=true independent=true pending=false draft=false',
          );
          debugPrint(
            'NETWORK_USAGE input=${turn.usage?.inputTokens} output=${turn.usage?.outputTokens} cap=${review.outputLimit}',
          );
          debugPrint(
            'NETWORK_WAN_RECOVERY original=true studio_turns=1 resume_ms=${recovery.elapsedMilliseconds}',
          );
        } finally {
          controller.dispose();
        }
      }
      node.NetworkLink? relay;
      if (direct) {
        final reopened = (await node.readOwnedLink(handle: h, peer: peer))!;
        expect(reopened.directActive, isTrue);
        relay = await choose(reopened, false);
        expect(relay.directActive, isFalse);
        await denied(choose(activated, true), 'OWNED_CHANGED');
      }
      final deadline = DateTime.now().add(const Duration(seconds: 146));
      while (true) {
        final receipt = await node.inspectOwnedTask(
          handle: h,
          peer: peer,
          id: review.reviewId,
        );
        expect(receipt.approval, review.digest);
        if (receipt.phase == 'completed') {
          expect(receipt.result?.contains('ORANGE_DESK_518'), true);
          break;
        }
        expect(
          receipt.phase,
          handoff ? anyOf('waiting_gpu', 'running') : equals('running'),
        );
        if (DateTime.now().isAfter(deadline)) fail('Inference deadline');
        await Future<void>.delayed(const Duration(milliseconds: 280));
      }
      if (adaptive && wanLab) {
        final path = await node.readOwnedLink(handle: h, peer: peer);
        expect(path?.requestId, view.requestId);
        expect(path?.bindingId, view.bindingId);
        expect(path?.observedPath, 'relay');
        debugPrint('NETWORK_ADAPTIVE restored=relay original_binding=true');
      }
      if (relay != null) {
        expect((await choose(relay, true)).directActive, isTrue);
        final same = await node.inspectOwnedTask(
          handle: h,
          peer: peer,
          id: review.reviewId,
        );
        expect(same.approval, review.digest);
        expect(same.result?.contains('ORANGE_DESK_518'), true);
      }
      expect(
        (await node.forgetOwnedTask(
          handle: h,
          peer: peer,
          id: review.reviewId,
        )).phase,
        'deleted',
      );
      if (Platform.environment['ORANGE_LINK_OUTAGE'] == '1') {
        signal('before-outage', true);
        await wait('offline');
        try {
          await node.withdrawOwnedLink(
            handle: h,
            peer: peer,
            requestId: view.requestId,
            confirmed: true,
          );
          fail('Withdrawal must not be reported as confirmed during outage');
        } on host.BridgeError catch (error) {
          expect(error.code, 'NETWORK_REVOCATION_PENDING');
        }
        expect(
          (await node.readOwnedLink(handle: h, peer: peer))?.state,
          'revoking',
        );
        try {
          await node.inspectOwnedDevice(handle: h, peer: peer);
          fail('An unconfirmed withdrawal must also block a cached connection');
        } on host.BridgeError catch (error) {
          expect(error.code, 'NETWORK_LINK_PENDING');
        }
        if (direct) {
          await denied(choose(activated, true), 'NETWORK_LINK_PENDING');
        }
        signal('blocked', true);
        await wait('online');
      }
      if (Platform.environment['ORANGE_LINK_RECEIPT'] == '1') {
        // The relay has exited and LAN bootstrap was already removed.
        final proof = jsonDecode(await wait('proof')) as String;
        Future<void> confirm(String value) => node.confirmOwnedWithdrawal(
          handle: h,
          peer: peer,
          requestId: view.requestId,
          receipt: value,
        );
        final invalid =
            proof.substring(0, proof.length - 1) +
            (proof.endsWith('0') ? '1' : '0');
        await expectLater(
          confirm(invalid),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'NETWORK_RECEIPT_INVALID',
            ),
          ),
        );
        expect(
          (await node.readOwnedLink(handle: h, peer: peer))?.state,
          'revoking',
        );
        await confirm(proof);
        await expectLater(confirm(proof), throwsA(isA<host.BridgeError>()));
        debugPrint(
          'NETWORK_OFFLINE_RECEIPT invalid=blocked valid=confirmed duplicate=denied',
        );
      } else {
        await node.withdrawOwnedLink(
          handle: h,
          peer: peer,
          requestId: view.requestId,
          confirmed: true,
        );
      }
      expect(await node.readOwnedLink(handle: h, peer: peer), isNull);
      expect((await node.listOwnedDevices(handle: h)).single.peer, peer);
      signal('finished', review.reviewId);
    } on host.BridgeError catch (e, stack) {
      Error.throwWithStackTrace(
        StateError('Native command failed with ${e.code}'),
        stack,
      );
    } finally {
      if (h.isNotEmpty) {
        await host.closeHost(handle: h);
      }
      RustLib.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
