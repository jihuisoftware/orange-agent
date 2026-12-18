import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final folder = Platform.environment['ORANGE_OWNED_FIXTURE']!;
  final offer = File('$folder/pair.json').readAsStringSync();
  final wire = jsonDecode(offer) as Map<String, dynamic>;
  late host.HostView session;
  setUpAll(() async {
    expect(folder, matches(RegExp(r'^/private/tmp/oa-own-[a-zA-Z0-9_-]+$')));
    expect(wire['endpoint'], startsWith('https://127.0.0.1:'));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_OWNED_BRIDGE']!,
      ),
    );
    session = await host.initializeHost(
      applicationDataDirectory: '$folder/client',
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: session.handle);
    RustLib.dispose();
  });
  testWidgets(
    'review, reject, approve once, recover, erase and revoke on loopback',
    (t) async {
      t.view.physicalSize = const Size(1200, 1600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Future<void> wait(bool Function() predicate) async {
        final deadline = DateTime.now().add(const Duration(seconds: 30));
        while (!predicate()) {
          if (DateTime.now().isAfter(deadline)) {
            fail('Timed out waiting for node UI');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> idle() =>
          wait(() => find.byType(LinearProgressIndicator).evaluate().isEmpty);
      Future<void> click(String text) async {
        await idle();
        final f = find.text(text);
        await wait(() => f.evaluate().isNotEmpty);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
        await idle();
        await t.pumpAndSettle();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: OwnedNodePanel(handle: session.handle),
            ),
          ),
        ),
      );
      await click('自有设备推理');
      await t.enterText(find.byType(TextField).first, offer);
      await click('本机核对配对信息');
      expect(find.textContaining(wire['device'] as String), findsOneWidget);
      expect(find.textContaining('处理位置  CPU'), findsOneWidget);
      await click('确认联网配对');
      expect(find.text('配对成功。发送任务前请再次核对。'), findsOneWidget);
      await click('检查可用性');
      expect(find.textContaining('当前可用'), findsOneWidget);
      expect(find.text('查询原任务'), findsNothing);
      await t.enterText(find.byType(TextField).last, 'not authorized');
      await click('预览发送内容');
      await click('放弃');
      expect(find.text('查询原任务'), findsNothing);
      final token = 'ORANGE_${Random.secure().nextInt(1 << 30)}';
      await t.enterText(
        find.byType(TextField).last,
        'Repeat this exact verification token without commentary: $token',
      );
      await click('预览发送内容');
      expect(find.textContaining(token), findsOneWidget);
      await click('仅批准本次发送');
      expect(find.textContaining(token), findsNothing);
      final clock = Stopwatch()..start();
      while (find.textContaining(token).evaluate().isEmpty) {
        if (clock.elapsed > const Duration(seconds: 150)) {
          fail('No confirmed answer');
        }
        await click('查询原任务');
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 250)),
        );
      }
      expect(find.textContaining(token), findsOneWidget);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(find.textContaining(token), findsNothing);
      await click('自有设备推理');
      await click(wire['endpoint'] as String);
      expect(find.textContaining(token), findsNothing);
      await click('查询原任务');
      expect(find.textContaining(token), findsOneWidget);
      await click('删除回答');
      await click('确认');
      expect(find.textContaining(token), findsNothing);
      expect(find.text('查询原任务'), findsNothing);
      final api = ChatGateway(session.handle);
      final verified = await t.runAsync(() async {
        final peer = (await api.devices()).single;
        final route = (await api.routes()).single;
        expect(route.location, 'paired');
        expect(route.identity, peer.device);
        expect(route.endpoint, wire['endpoint']);
        expect(route.needsApproval, isTrue);
        expect(route.permitsReferences, isFalse);
        final code = 'BUDGET_${Random.secure().nextInt(1000000)}';
        final input = ChatInput.compose(
          peer.peer,
          [],
          'Repeat this code and nothing else: $code',
          remote: true,
          includeHistory: false,
        );
        final bad = api.preview(peer, input, limit: 513);
        await expectLater(
          bad,
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'ROUTE_BUDGET',
            ),
          ),
        );
        final review = await api.preview(peer, input, limit: 64);
        expect(review.modelSha256, route.model);
        expect(review.outputLimit, 64);
        expect(review.question, input.wire);
        var submissions = 0;
        await api.confirm(
          peer,
          review,
          input,
          () => true,
          onSubmit: () {
            submissions++;
          },
        );
        expect(submissions, 1);
        await expectLater(api.submit(review), throwsA(isA<host.BridgeError>()));
        final deadline = DateTime.now().add(const Duration(seconds: 120));
        while (DateTime.now().isBefore(deadline)) {
          final receipt = await api.lookup(peer.peer, review.reviewId);
          expect(receipt.approval, review.digest);
          if (receipt.phase == 'completed') {
            expect(receipt.result, contains(code));
            final gone = await node.forgetOwnedTask(
              handle: session.handle,
              peer: peer.peer,
              id: receipt.id,
            );
            expect(gone.phase, 'deleted');
            expect(gone.result, isNull);
            return true;
          }
          expect(receipt.phase, anyOf('queued', 'running'));
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        return false;
      });
      expect(verified, isTrue);
      await click('撤销配对');
      await click('确认');
      expect(find.text(wire['endpoint'] as String), findsNothing);
      expect(find.text('已撤销设备配对。'), findsOneWidget);
      expect(await t.runAsync(api.routes), isEmpty);
      debugPrint(
        'PAIRED_ROUTE limit=64 replayDenied=true deleted=true revoked=true',
      );
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'OWNED_TEXT realBridge=true sourceChecked=true hidden=true removed=true revoked=true',
      );
    },
  );
}
