import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/owned_pool.dart';
import 'package:orange_desktop/owned_answer_guard.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/extensions_panel.dart';
import 'package:orange_desktop/src/rust/api/extensions.dart';

import 'extension_flow.dart';

import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dir = Platform.environment['ORANGE_POOL_DIR']!;
  final stage = Platform.environment['ORANGE_POOL_STAGE']!;
  final requested = Platform.environment['ORANGE_POOL_MODEL'];
  final marker = File('$dir/state.json');
  late String h, a, b, code;
  final denied = throwsA(isA<host.BridgeError>());
  Future<List<PoolMember>> members() => ownedPoolMembers(handle: h);
  Future<List<OwnedTask>> jobs() => listPoolTasks(handle: h);
  Future<PoolObservation> probe(String peer) async =>
      (await probeOwnedPool(handle: h)).singleWhere(
        (r) =>
            r.peer == peer &&
            (requested == null || peer != b || r.modelSha256 == requested),
      );
  Future<OwnedReview> review(PoolObservation o, String text) =>
      reviewPoolProfile(
        handle: h,
        peer: o.peer,
        observation: o.observation,
        modelSha256: o.modelSha256,
        text: text,
        outputLimit: 64,
      );
  Future<OwnedTask> send(OwnedReview r) =>
      confirmPoolTask(handle: h, reviewId: r.reviewId, digest: r.digest);
  Future<void> include(PoolMember m, bool enabled, String name) =>
      configurePoolMember(
        handle: h,
        peer: m.device.peer,
        revision: m.revision,
        included: enabled,
        label: name,
      );
  Future<String> pair(String name) async {
    final data = File('$dir/$name.json').readAsStringSync();
    final v = await reviewOwnedModelPair(handle: h, offerJson: data);
    expect(v.device, jsonDecode(data)['device']);
    await confirmOwnedAction(handle: h, reviewId: v.reviewId, digest: v.digest);
    return v.peer;
  }

  Future<OwnedTask> answer(OwnedTask first, String expected) async {
    final end = DateTime.now().add(const Duration(seconds: 130));
    while (DateTime.now().isBefore(end)) {
      final row = await inspectOwnedTask(
        handle: h,
        peer: first.peer,
        id: first.id,
      );
      expect(row.approval, first.approval);
      if (row.phase == 'completed') {
        expect(row.result, contains(expected));
        return row;
      }
      expect(row.phase, 'running');
      await Future<void>.delayed(const Duration(milliseconds: 180));
    }
    fail('Timed out waiting for original node');
  }

  // A GPU capacity gauge stays on screen after discovery has finished.
  Finder loading() => find.byWidgetPredicate(
    (widget) => widget is LinearProgressIndicator && widget.value == null,
  );

  Future<void> waitFor(WidgetTester t, Finder f) async {
    final until = DateTime.now().add(const Duration(seconds: 20));
    while (f.evaluate().isEmpty || loading().evaluate().isNotEmpty) {
      if (DateTime.now().isAfter(until)) fail('Missing device control $f');
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await t.pump(const Duration(milliseconds: 40));
    }
  }

  Future<void> click(WidgetTester t, Finder f) async {
    await waitFor(t, f);
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pump();
  }

  Future<void> showDevice(
    WidgetTester t,
    OwnedDevice device,
    String expected,
  ) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: OwnedNodePanel(handle: h)),
        ),
      ),
    );
    await click(t, find.text('自有设备推理'));
    await click(t, find.text(device.endpoint));
    await click(t, find.text('查询原任务'));
    final f = find.byKey(const ValueKey('device-answer'));
    await waitFor(t, f);
    expect(t.widget<SelectableText>(f).data, contains(expected));
  }

  Future<void> verifyHidden(WidgetTester t, String key) async {
    await t.pump(const Duration(seconds: 5));
    await waitFor(t, find.text(OwnedAnswerGuard.changed));
    expect(find.byKey(ValueKey(key)), findsNothing);
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle();
  }

  setUpAll(() async {
    expect(dir, matches(RegExp(r'^/private/tmp/oa-pool-test-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_POOL_BRIDGE']!,
      ),
    );
    h = (await host.initializeHost(applicationDataDirectory: '$dir/client'))
        .handle;
    if (stage != 'setup') {
      final saved = jsonDecode(marker.readAsStringSync());
      a = saved['a'];
      b = saved['b'];
      code = saved['code'];
    }
  });
  tearDownAll(() async {
    await host.closeHost(handle: h);
    RustLib.dispose();
  });
  if (stage == 'setup') {
    test('joining is opt-in, changes revoke prior reviews and undo cannot restore them', () async {
      a = await pair('a');
      b = await pair('b');
      expect(a, isNot(b));
      code = 'ORANGE_${Random.secure().nextInt(90000) + 10000}';
      marker.writeAsStringSync(jsonEncode({'a': a, 'b': b, 'code': code}));
      expect(await probeOwnedPool(handle: h), isEmpty);
      final m = (await members()).singleWhere((m) => m.device.peer == a);
      await include(m, true, 'Desk');
      await expectLater(include(m, false, ''), denied);
      final only = await probeOwnedPool(handle: h);
      expect(only.single.peer, a);
      final r = await review(only.single, 'do not send');
      await include((await members()).first, true, 'Local');
      await expectLater(send(r), denied);
      final m2 = (await members()).singleWhere((m) => m.device.peer == b);
      await include(m2, true, 'Second');
      final o = await probe(b);
      await expectLater(
        reviewPoolProfile(
          handle: h,
          peer: a,
          observation: o.observation,
          modelSha256: o.modelSha256,
          text: 'not transferable',
          outputLimit: 64,
        ),
        denied,
      );
      if (requested != null) {
        final secondary = (await members()).singleWhere(
          (m) => m.device.peer == b,
        );
        expect(o.modelSha256, requested);
        expect(o.minimumMib, greaterThanOrEqualTo(10500));
        expect(o.modelSha256, isNot(secondary.device.modelSha256));
        await expectLater(
          reviewPoolProfile(
            handle: h,
            peer: b,
            observation: o.observation,
            modelSha256: secondary.device.modelSha256,
            text: 'mismatched profile',
            outputLimit: 64,
          ),
          denied,
        );
      }
      final bad = await review(o, 'wrong proof');
      await expectLater(
        confirmPoolTask(handle: h, reviewId: bad.reviewId, digest: '0' * 64),
        denied,
      );
      await expectLater(send(bad), denied);
      // A fresh challenge after a pause is required even if the device comes
      // back before confirmation. B must not receive an implicit fallback.
      final old = await review(
        await probe(a),
        'old capacity must not dispatch',
      );
      for (final cmd in ['pause', 'resume']) {
        final proc = await Process.run(
          Platform.environment['ORANGE_POOL_LOCAL_NODE']!,
          ['--control', '$dir/a', cmd],
        );
        expect(proc.exitCode, 0);
        expect(jsonDecode(proc.stdout)['paused'], cmd == 'pause');
      }
      await expectLater(
        send(old),
        throwsA(
          isA<host.BridgeError>().having((e) => e.code, 'code', 'POOL_CHANGED'),
        ),
      );
      await expectLater(send(old), denied);
      expect(await jobs(), isEmpty);
      debugPrint(
        'POOL_SETUP members=2 optIn=true switchedApprovalDenied=true badDigestConsumed=true refreshedTicketRefused=true tasks=0',
      );
    });
  } else if (stage == 'send') {
    testWidgets(
      'show paused and idle, explicit choice, review and single dispatch',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(540, 720);
        addTearDown(t.view.resetDevicePixelRatio);
        addTearDown(t.view.resetPhysicalSize);
        Future<void> wait(Finder f) async {
          final end = DateTime.now().add(const Duration(seconds: 25));
          final spinner = loading();
          final dialog = find.byType(OwnedPool);
          while (f.evaluate().isEmpty ||
              (dialog.evaluate().isEmpty
                      ? spinner
                      : find.descendant(of: dialog, matching: spinner))
                  .evaluate()
                  .isNotEmpty) {
            if (DateTime.now().isAfter(end)) {
              fail(
                'missing $f, notice=${t.widgetList<Text>(find.byKey(const ValueKey('pool-message'))).map((v) => v.data).toList()}',
              );
            }
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 45)),
            );
            await t.pump(const Duration(milliseconds: 45));
          }
        }

        Future<void> tap(Finder f) async {
          await wait(f);
          FocusManager.instance.primaryFocus?.unfocus();
          await t.pump(const Duration(milliseconds: 260));
          await t.ensureVisible(f);
          await t.pump(const Duration(milliseconds: 250));
          await t.tap(f);
          await t.pump();
        }

        final preview = Platform.environment['ORANGE_STUDIO_PREVIEW'];
        final shot = GlobalKey();
        if (preview != null) {
          await t.runAsync(() async {
            final font = FontLoader('Roboto')
              ..addFont(
                File('/System/Library/Fonts/STHeiti Light.ttc')
                    .readAsBytes()
                    .then((b) => ByteData.view(b.buffer)),
              );
            await font.load();
            final icons = FontLoader('MaterialIcons')
              ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
            await icons.load();
          });
        }
        Finder key(String v) => find.byKey(ValueKey(v));
        await t.pumpWidget(
          MaterialApp(
            builder: (ctx, child) => RepaintBoundary(key: shot, child: child!),
            home: Scaffold(
              body: SingleChildScrollView(
                child: extensionPort == null
                    ? OwnedNodePanel(handle: h)
                    : ExtensionsPanel(gateway: ChatGateway(h)),
              ),
            ),
          ),
        );
        if (extensionPort == null) {
          await tap(find.text('自有设备推理'));
          await tap(find.text('我的算力池'));
        } else {
          await selectToolText(
            t,
            code,
            'Repeat the exact verification token from the data. Return only the token.',
            'pool',
          );
          await wait(find.byType(OwnedPool));
          final first = t
              .widget<OwnedPool>(find.byType(OwnedPool))
              .extensionInput!;
          expect(first.prompt, isNot(contains(privateMarker)));
          await t.runAsync(() async {
            final o = await probe(b);
            debugPrint(
              'POOL_PROBE state=${o.state} hasTicket=${o.expiresUnix != null}',
            );
            expect(o.state, 'idle');
            expect(o.expiresUnix, isNotNull);
            Future<OwnedReview> use(String value) => reviewPoolProfile(
              handle: h,
              peer: b,
              observation: o.observation,
              modelSha256: o.modelSha256,
              text: value,
              outputLimit: 64,
              extensionTransfer: first.transferId,
            );
            await expectLater(use('modified'), denied);
            final OwnedReview ticket;
            try {
              ticket = await use(first.prompt);
            } on host.BridgeError catch (error) {
              debugPrint('POOL_REVIEW refused=${error.code}');
              rethrow;
            }
            final tool = (await listExtensions(handle: h)).single;
            await changeExtension(
              handle: h,
              pin: tool.tool.pin,
              revision: tool.revision,
              action: 'disable',
            );
            await expectLater(send(ticket), denied);
            await expectLater(send(ticket), denied);
            expect(await jobs(), isEmpty);
            final disabled = (await listExtensions(handle: h)).single;
            await changeExtension(
              handle: h,
              pin: disabled.tool.pin,
              revision: disabled.revision,
              action: 'remove',
            );
          });
          await tap(find.text('返回工具列表'));
          await selectToolText(
            t,
            code,
            'Repeat the exact verification token from the data. Return only the token.',
            'pool',
          );
        }
        await tap(find.text('检查设备状态'));
        await wait(key('choose-$b'));
        final target = (await t.runAsync(members))!
            .singleWhere((m) => m.device.peer == b);
        if (target.device.backend == 'nvidia-llama.cpp') {
          final gauge = find.byWidgetPredicate(
            (w) => w is LinearProgressIndicator && w.semanticsLabel == '可用显存',
          );
          expect(gauge, findsOneWidget);
          expect(
            t.widget<LinearProgressIndicator>(gauge).value,
            inInclusiveRange(0.0, 1.0),
          );
          expect(find.textContaining('启动要求'), findsOneWidget);
          expect(
            t.getSemantics(gauge).value,
            (t.widget<LinearProgressIndicator>(gauge).value! * 100)
                .round()
                .toString(),
          );
          debugPrint('POOL_MEMORY available=true gauge=true');
        }
        expect(find.textContaining('已暂停'), findsOneWidget);
        expect(key('choose-$a'), findsNothing);
        if (requested != null) {
          await tap(key('pool-profile-$requested'));
          await wait(key('choose-$b'));
          expect(key('choose-$a'), findsNothing);
          expect(
            t.widget<ChoiceChip>(key('pool-profile-$requested')).selected,
            isTrue,
          );
        }
        await tap(key('choose-$b'));
        if (preview != null) {
          t.view.physicalSize = const Size(760, 910);
          await t.pump();
          await t.pump(const Duration(milliseconds: 350));
          final surface =
              shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          await t.runAsync(() async {
            final image = await surface.toImage(pixelRatio: 1);
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            await File('$preview/pool.png')
                .writeAsBytes(bytes!.buffer.asUint8List());
            image.dispose();
          });
          t.view.physicalSize = const Size(540, 720);
          await t.pump();
          await t.pump(const Duration(milliseconds: 350));
        }

        if (extensionPort == null) {
          await t.enterText(
            key('pool-text'),
            'Repeat this exact verification token without commentary: $code',
          );
        } else {
          expect(t.widget<TextField>(key('pool-text')).readOnly, isTrue);
        }
        await t.pump();
        await tap(find.text('预览单次分配'));
        await wait(key('pool-preview'));
        if (requested != null) {
          expect(find.textContaining(requested), findsOneWidget);
        }
        if (extensionPort != null) {
          expect(
            t.widget<SelectableText>(key('pool-preview')).data,
            t.widget<SelectableText>(key('compute-exact')).data,
          );
        }
        expect((await t.runAsync(jobs))!, isEmpty);
        await tap(find.text('仅批准这台设备'));
        await wait(find.text('同步原设备'));
        final submitted = (await t.runAsync(jobs))!.single;
        expect(submitted.peer, b);
        expect(submitted.poolModel, requested ?? target.device.modelSha256);
        expect(submitted.phase, anyOf('running', 'completed'));
        if (extensionPort != null) {
          final used = t
              .widget<OwnedPool>(find.byType(OwnedPool))
              .extensionInput!;
          await t.runAsync(() async {
            await expectLater(
              reviewPoolProfile(
                handle: h,
                peer: b,
                observation: 'stale',
                modelSha256: submitted.poolModel!,
                text: used.prompt,
                outputLimit: 64,
                extensionTransfer: used.transferId,
              ),
              throwsA(
                isA<host.BridgeError>().having(
                  (e) => e.code,
                  'transfer',
                  'MCP_TRANSFER_CHANGED',
                ),
              ),
            );
          });
          debugPrint(
            'POOL_EXTENSION selected=true revokedBeforeSend=true replayDenied=true',
          );
        }
        await t.pumpWidget(const SizedBox());
        debugPrint('POOL_SEND confirmed=true unchosen=paused target=B tasks=1');
      },
    );
  } else if (stage == 'offline') {
    testWidgets('resume an original answer while the other machine is offline', (
      t,
    ) async {
      late OwnedTask task, result;
      late PoolMember second;
      await t.runAsync(() async {
        final rows = await probeOwnedPool(handle: h);
        expect(rows.singleWhere((r) => r.peer == a).state, 'unreachable');
        task = (await jobs()).single;
        if (requested != null) {
          expect(task.poolModel, requested);
          debugPrint(
            'POOL_PROFILE ticketBound=true pinnedOnReopen=true model=9B',
          );
        }
        expect(task.peer, b);
        expect(task.result, isNull);
        await expectLater(
          inspectOwnedTask(handle: h, peer: a, id: task.id),
          denied,
        );
        result = await answer(task, code);
        second = (await members()).singleWhere((m) => m.device.peer == b);
      });
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: OwnedPool(handle: h)),
        ),
      );
      await click(t, find.byKey(ValueKey('sync-${task.id}')));
      final field = find.byKey(const ValueKey('pool-answer'));
      await waitFor(t, field);
      expect(t.widget<SelectableText>(field).data, contains(code));
      await t.runAsync(() async {
        await include(second, false, second.label);
        expect(await jobs(), isEmpty);
        await include(
          (await members()).singleWhere((m) => m.device.peer == b),
          true,
          'Second',
        );
        expect((await jobs()).single.id, task.id);
      });
      await verifyHidden(t, 'pool-answer');
      await showDevice(t, second.device, code);
      await t.runAsync(() async {
        expect(
          (await forgetOwnedTask(handle: h, peer: b, id: result.id)).phase,
          'deleted',
        );
        expect(
          (await inspectOwnedTask(handle: h, peer: b, id: result.id)).result,
          isNull,
        );
      });
      await verifyHidden(t, 'device-answer');
      debugPrint('POOL_VISIBILITY rejoinedHidden=true deletedHidden=true');
      debugPrint(
        'POOL_RESUME recovered=B backend=${second.device.backend} offline=A wrongPeerDenied=true reissued=0 deleted=true',
      );
    });
  } else {
    testWidgets(
      'a second explicit choice uses A and removes both temporary credentials',
      (t) async {
        late String fresh;
        late OwnedDevice local;
        await t.runAsync(() async {
          expect(stage, 'return');
          final rows = await probeOwnedPool(handle: h);
          expect(
            rows.where((r) => r.state == 'idle'),
            hasLength(requested == null ? 2 : 3),
          );
          expect(rows.map((r) => r.peer).toSet(), {a, b});
          fresh = 'ORANGE_${Random.secure().nextInt(90000) + 10000}';
          final r = await review(
            rows.singleWhere((r) => r.peer == a),
            'Repeat this exact verification token without commentary: $fresh',
          );
          final result = await send(r);
          await expectLater(send(r), denied);
          await answer(result, fresh);
          expect(await jobs(), hasLength(2));
          if (requested != null) {
            final original = (await members()).singleWhere(
              (m) => m.device.peer == b,
            );
            final stop = await review(
              await probe(b),
              'Generate a long numbered list of vegetables, one per line.',
            );
            expect(stop.modelSha256, requested);
            final accepted = await send(stop);
            expect(accepted.phase, 'running');
            await expectLater(send(stop), denied);
            final shutdown = await cancelOwnedTask(
              handle: h,
              peer: b,
              id: accepted.id,
            );
            expect(shutdown.phase, anyOf('cancelling', 'cancelled'));
            var status = shutdown;
            final timeout = DateTime.now().add(const Duration(seconds: 60));
            while (status.phase == 'cancelling' &&
                DateTime.now().isBefore(timeout)) {
              await Future<void>.delayed(const Duration(milliseconds: 200));
              status = await inspectOwnedTask(
                handle: h,
                peer: b,
                id: accepted.id,
              );
            }
            expect(status.phase, 'cancelled');
            expect(status.result, isNull);
            expect(status.poolModel, requested);
            expect(
              (await forgetOwnedTask(
                handle: h,
                peer: b,
                id: accepted.id,
              )).phase,
              'deleted',
            );
            final clean = await probeOwnedPool(handle: h);
            expect(
              clean.where((v) => v.peer == b && v.state == 'idle'),
              hasLength(2),
            );
            expect(
              (await members()).singleWhere((m) => m.device.peer == b),
              original,
            );
            debugPrint(
              'POOL_CANCEL cancelled=true noAnswer=true released=true pairingPreserved=true',
            );
          }
          await revokeOwnedDevice(handle: h, peer: b);
          local = (await members()).single.device;
          expect(local.peer, a);
        });
        await showDevice(t, local, fresh);
        final op = await t.runAsync(
          () => Process.run(Platform.environment['ORANGE_POOL_LOCAL_NODE']!, [
            '--control',
            '$dir/a',
            'revoke',
            a,
          ]),
        );
        expect(op!.exitCode, 0);
        expect(jsonDecode(op.stdout)['revoked'], a);
        await verifyHidden(t, 'device-answer');
        expect(await t.runAsync(members), isEmpty);
        debugPrint('POOL_OWNER revokedWhileVisible=true removed=true');
        debugPrint(
          'POOL_RETURN bothIdle=true destination=A freshConsent=true replayDenied=true revoked=2',
        );
      },
    );
  }
}
