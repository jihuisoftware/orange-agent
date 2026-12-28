// One synthetic task via an isolated, newly paired GPU. Native policy tests
// call the bridge directly so they do not depend on the Flutter send button.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/studio_routing.dart';
import 'package:orange_desktop/src/rust/api/gateway.dart' as gateway;
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/src/rust/api/personal_order.dart' as market;
import 'package:orange_desktop/src/rust/api/studio.dart' as studio;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('9B recommendation, native privacy fences and one reviewed turn', () async {
    final root = Platform.environment['ORANGE_OWNED_FIXTURE']!;
    expect(root, matches(RegExp(r'^/private/tmp/oa-own-[a-zA-Z0-9_-]+$')));
    final raw = File('$root/pair.json').readAsStringSync();
    final offer = jsonDecode(raw);
    expect(offer['endpoint'], startsWith('https://127.0.0.1:'));
    expect(offer['model_sha256'], LocalWeights.nine);
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_OWNED_BRIDGE']!,
      ),
    );
    final handle = (await host.initializeHost(
      applicationDataDirectory: '$root/client',
    )).handle;
    final phase = Platform.environment['OA_ROUTE_PHASE'] ?? 'single';
    expect(phase, isIn(['single', 'pair', 'offline', 'recover']));
    final saved = File('$root/route-session');
    const sample = 'Reply only with the verification label MANGO342.';
    var stage = phase;
    try {
      final String expectedPeer;
      if (phase == 'pair' || phase == 'single') {
        final pair = await node.reviewOwnedModelPair(
          handle: handle,
          offerJson: raw,
        );
        await node.confirmOwnedAction(
          handle: handle,
          reviewId: pair.reviewId,
          digest: pair.digest,
        );
        expectedPeer = pair.peer;
      } else {
        final prior = await studio.openStudioSession(
          handle: handle,
          id: saved.readAsStringSync(),
        );
        final pinned = prior.preferences!.device!;
        expect(prior.draft, sample);
        expect(pinned.modelSha256, LocalWeights.nine);
        expect(pinned.endpoint, offer['endpoint']);
        expectedPeer = pinned.peer;
        if (phase == 'offline') {
          final disconnected = await studio.studioModelDirectoryV2(
            handle: handle,
            includeOwned: true,
          );
          expect(disconnected.single.device, pinned);
          expect(disconnected.single.availability, 'unreachable');
          expect(
            const ModelNeed().suggest(
              disconnected,
              RoutePreference.task,
              pinned,
            ),
            isNull,
          );
          expect(await studio.studioJobs(handle: handle), isEmpty);
          final after = await studio.openStudioSession(
            handle: handle,
            id: prior.head.id,
          );
          expect(after.preferences!.device, pinned);
          expect(after.draft, sample);
          expect(after.turns, isEmpty);
          debugPrint(
            'ROUTE_OFFLINE pinned=true draft=true queued=0 fallback=0',
          );
          return;
        }
      }
      stage = 'catalog';
      final list = await studio.studioModelDirectoryV2(
        handle: handle,
        includeOwned: true,
      );
      final pick = const ModelNeed(
        task: TextTask.reasoning,
        output: 128,
      ).suggest(list, RoutePreference.task, null);
      expect(pick?.device?.modelSha256, LocalWeights.nine);
      expect(pick?.availability, 'idle');
      expect(pick?.freeMib, greaterThanOrEqualTo(10500));
      final device = pick!.device!;
      expect(device.peer, expectedPeer);
      if (phase == 'pair') {
        final initial = await studio.checkpointStudioEditor(
          handle: handle,
          projectId: 'personal',
          draft: sample,
          preferences: studio.StudioPreferences(
            device: device,
            localProfile: 'current',
            protocol: 'chat_completions',
            outputLimit: 128,
            recentDevice: false,
          ),
        );
        expect(initial.preferences!.device, device);
        saved.writeAsStringSync(initial.head.id, flush: true);
        debugPrint('ROUTE_SAVED pinned=9B sent=0');
        return;
      }
      if (phase == 'recover') {
        final prior = await studio.openStudioSession(
          handle: handle,
          id: saved.readAsStringSync(),
        );
        expect(prior.preferences!.device, device);
        expect(prior.turns, isEmpty);
        expect(
          await node.listOwnedTasks(handle: handle, peer: device.peer),
          isEmpty,
        );
      }
      expect(
        const ModelNeed(localOnly: true)
            .suggest(list, RoutePreference.quality, device),
        isNull,
      );
      final selection = studio.StudioContext(
        ordinals: Uint32List(0),
        protocol: 'chat_completions',
        outputLimit: 128,
      );
      const blocked = 'user: [仅本机] synthetic private line';
      final local = await studio.checkpointStudioEditor(
        handle: handle,
        projectId: 'personal',
        draft: blocked,
        preferences: studio.StudioPreferences(
          device: device,
          localProfile: 'current',
          protocol: 'chat_completions',
          outputLimit: 128,
          recentDevice: false,
        ),
      );
      var refusals = 0;
      Future<void> refuse(String route, Future<Object?> operation) async {
        stage = route;
        await expectLater(
          operation,
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'privacy code',
              'TEXT_LOCAL_ONLY',
            ),
          ),
          reason: route,
        );
        refusals++;
      }

      await refuse(
        'owned',
        node.reviewOwnedText(handle: handle, peer: device.peer, text: blocked),
      );
      await refuse(
        'codex',
        gateway.codexDevicePreview(
          handle: handle,
          peer: device.peer,
          text: 'password=mock_value',
          outputLimit: 128,
        ),
      );
      await refuse(
        'studio',
        studio.reviewStudioDevice(
          handle: handle,
          id: local.head.id,
          revision: local.head.revision,
          peer: device.peer,
          modelSha256: device.modelSha256,
          question: blocked,
          selection: selection,
        ),
      );
      for (final codex in [false, true]) {
        await refuse(
          'queue-$codex',
          studio.enqueueStudioJobV3(
            handle: handle,
            id: local.head.id,
            revision: local.head.revision,
            device: device,
            selection: selection,
            priority: false,
            codex: codex,
          ),
        );
      }
      await refuse(
        'scheduled',
        node.reviewOwnedRunV2(
          handle: handle,
          peer: device.peer,
          startDelay: 0,
          windowSeconds: 900,
          modelSha256: device.modelSha256,
          steps: const [
            node.OwnedRunStep(
              text: 'neutral',
              previous: false,
              requiredText: blocked,
              maxTokens: 128,
              delaySeconds: 0,
            ),
          ],
        ),
      );
      await refuse(
        'pool',
        node.reviewPoolProfile(
          handle: handle,
          peer: device.peer,
          observation: 'never-consumed',
          modelSha256: device.modelSha256,
          text: blocked,
          outputLimit: 128,
        ),
      );
      await refuse(
        'third-party',
        gateway.reviewLoopbackChat(
          handle: handle,
          routeId: 'no-service',
          question: blocked,
          outputLimit: 128,
        ),
      );
      market.OrderDraft draft(bool upload) => market.OrderDraft(
        userId: 'testbuyer',
        ownerId: 'personal',
        budgetId: 'budget',
        modelVersion: 'qwen35-9b-q4km-text-v1',
        modelSha256: device.modelSha256,
        region: 'us',
        prompt: blocked,
        outputLimit: 128,
        ceiling: '400',
        networkScope: 'friends',
        consentToUpload: upload,
      );
      await refuse(
        'offers',
        market.discoverScopedTextOffers(
          handle: handle,
          pairingHandle: 'unused',
          draft: draft(false),
        ),
      );
      await refuse(
        'quote',
        market.prepareScopedTextOrder(
          handle: handle,
          pairingHandle: 'unused',
          draft: draft(true),
        ),
      );
      expect(refusals, 10);
      expect(await studio.studioJobs(handle: handle), isEmpty);
      expect(
        await node.listOwnedTasks(handle: handle, peer: device.peer),
        isEmpty,
      );
      expect(
        (await studio.openStudioSession(
          handle: handle,
          id: local.head.id,
        )).draft,
        blocked,
      );
      debugPrint(
        'NATIVE_POLICY denials=$refusals queue=0 tasks=0 local_draft=preserved',
      );
      stage = 'question';
      final room = phase == 'recover'
          ? await studio.openStudioSession(
              handle: handle,
              id: saved.readAsStringSync(),
            )
          : await studio.createStudioSession(
              handle: handle,
              projectId: 'personal',
            );
      const prompt = sample;
      final review = await studio.reviewStudioDevice(
        handle: handle,
        id: room.head.id,
        revision: room.head.revision,
        peer: device.peer,
        modelSha256: device.modelSha256,
        question: prompt,
        selection: selection,
      );
      expect(review.question, prompt);
      expect(review.peer, device.peer);
      expect(review.modelSha256, LocalWeights.nine);
      expect(review.outputLimit, 128);
      var session = await studio.submitStudioDeviceV2(
        handle: handle,
        id: room.head.id,
        reviewId: review.reviewId,
        digest: review.digest,
      );
      stage = 'receipt';
      if (phase == 'recover') {
        final active = await studio.studioModelDirectoryV2(
          handle: handle,
          includeOwned: true,
        );
        expect(active.single.device, device);
        expect(active.single.availability, 'busy');
        expect(
          const ModelNeed().suggest(active, RoutePreference.task, device),
          isNull,
        );
        final prior = await studio.openStudioSession(
          handle: handle,
          id: saved.readAsStringSync(),
        );
        expect(prior.preferences!.device, device);
        debugPrint('ROUTE_BUSY original=true recommended=0');
      }
      final end = DateTime.now().add(const Duration(seconds: 110));
      while (session.pendingPeer != null && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        session = (await studio.syncStudioDevice(
          handle: handle,
          id: room.head.id,
          revision: session.head.revision,
          cancel: false,
        )).session;
      }
      expect(session.turns.single.answer, contains('MANGO342'));
      final task = (await node.listOwnedTasks(
        handle: handle,
        peer: device.peer,
      )).single;
      expect(task.id, review.reviewId);
      expect(task.approval, review.digest);
      if (phase == 'recover') {
        final ready = await studio.studioModelDirectoryV2(
          handle: handle,
          includeOwned: true,
        );
        expect(
          const ModelNeed()
              .suggest(
                ready,
                RoutePreference.task,
                device,
                purpose: RoutePurpose.reading,
              )
              ?.device,
          device,
        );
        debugPrint('ROUTE_RESTORED peer=same model=9B tasks=1');
      }
      await node.forgetOwnedTask(
        handle: handle,
        peer: device.peer,
        id: task.id,
      );
      await node.revokeOwnedDevice(handle: handle, peer: device.peer);
      expect(
        (await studio.studioModelDirectoryV2(
          handle: handle,
          includeOwned: true,
        )).where((e) => e.device != null),
        isEmpty,
      );
      debugPrint(
        'DEVICE_ROUTING recommended=9B blocked=10 sent=1 revoked=true',
      );
    } on host.BridgeError catch (e) {
      debugPrint('DEVICE_FAILURE stage=$stage code=${e.code}');
      rethrow;
    } finally {
      await host.closeHost(handle: handle);
      RustLib.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
