import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/gateway.dart'
    show codexDevicePreview;
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = Platform.environment['OA_CHECK_ROOT']!;
  final stage = Platform.environment['OA_CHECK_PHASE']!;
  final endpoint = Platform.environment['OA_CHECK_ENDPOINT']!;
  late HostView host;
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-ident-[a-z0-9_]+$')));
    expect(Uri.parse(endpoint).host, '127.0.0.1');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['OA_CHECK_BRIDGE']!,
      ),
    );
    host = await initializeHost(applicationDataDirectory: '$root/client');
  });
  tearDownAll(() async {
    await closeHost(handle: host.handle);
    RustLib.dispose();
  });
  testWidgets('explicit device check and revocation recovery: $stage', (
    t,
  ) async {
    t.view.physicalSize = const Size(1100, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    Future<void> settle() async {
      final deadline = DateTime.now().add(const Duration(seconds: 25));
      while (find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
        if (DateTime.now().isAfter(deadline)) {
          fail('device check did not settle');
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await t.pump(const Duration(milliseconds: 30));
      }
      await t.pumpAndSettle();
    }

    Future<void> tap(String label) async {
      final control = find.text(label);
      await t.ensureVisible(control);
      await t.pumpAndSettle();
      await t.tap(control);
      await t.pump();
      await settle();
    }

    Future<List<OwnedDevice>?> devices() =>
        t.runAsync(() => listOwnedDevices(handle: host.handle));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: OwnedNodePanel(handle: host.handle),
          ),
        ),
      ),
    );
    await tap('自有设备推理');
    if (stage == 'pair' || stage == 'answer' || stage == 'codex') {
      expect(await devices(), isEmpty);
      await t.enterText(
        find.byType(TextField).first,
        File('$root/node/pair.json').readAsStringSync(),
      );
      await tap('本机核对配对信息');
      expect(find.textContaining(endpoint), findsOneWidget);
      await tap('确认联网配对');
    } else {
      await tap(endpoint);
    }
    expect(find.byKey(const ValueKey('owned-identity-report')), findsNothing);
    if (stage == 'codex') {
      final peer = (await devices())!.single;
      const prompt = 'Reply only with the word orange.';
      final handle = host.handle;
      final done = await t.runAsync(() async {
        final r = await codexDevicePreview(
          handle: handle,
          peer: peer.peer,
          text: prompt,
          outputLimit: 64,
        );
        expect(r.question, prompt);
        expect(r.outputLimit, 64);
        expect(r.endpoint, endpoint);
        expect(r.modelSha256, peer.modelSha256);
        expect(await listOwnedTasks(handle: handle, peer: peer.peer), isEmpty);
        Future<void> approve() => confirmOwnedAction(
          handle: handle,
          reviewId: r.reviewId,
          digest: r.digest,
        );
        await approve();
        await expectLater(approve(), throwsA(isA<BridgeError>()));
        final end = DateTime.now().add(const Duration(seconds: 90));
        while (DateTime.now().isBefore(end)) {
          final result = await inspectOwnedTask(
            handle: handle,
            peer: peer.peer,
            id: r.reviewId,
          );
          expect(result.approval, r.digest);
          if (result.phase == 'completed') {
            expect(result.result?.toLowerCase(), contains('orange'));
            if (Platform.environment['OA_CODEX_TURNS'] == '2') {
              final api = ChatGateway(handle);
              final input = ChatInput.compose(
                peer.peer,
                [ChatTurn(peer.peer, prompt, result.result!, receipt: result)],
                'Repeat your last answer. Reply with the same word only.',
                remote: true,
                includeHistory: true,
              );
              final next = await api.codexDevicePreview(peer, input, limit: 64);
              expect(next.question, input.wire);
              expect(next.question, contains(result.result!));
              expect(next.reviewId, isNot(r.reviewId));
              expect(
                await listOwnedTasks(handle: handle, peer: peer.peer),
                hasLength(1),
              );
              var submits = 0;
              await api.confirm(
                peer,
                next,
                input,
                () => true,
                onSubmit: () {
                  submits++;
                },
              );
              expect(submits, 1);
              await expectLater(api.submit(next), throwsA(isA<BridgeError>()));
              while (DateTime.now().isBefore(end)) {
                final follow = await api.lookup(peer.peer, next.reviewId);
                if (follow.phase == 'completed') {
                  expect(follow.result?.toLowerCase(), contains('orange'));
                  expect(follow.approval, next.digest);
                  return true;
                }
                expect(follow.phase, 'running');
                await Future<void>.delayed(const Duration(milliseconds: 280));
              }
              return false;
            }
            return true;
          }
          expect(result.phase, 'running');
          await Future<void>.delayed(const Duration(milliseconds: 280));
        }
        return false;
      });
      expect(done, isTrue);
      debugPrint('CHECK_CODEX_DEVICE exact=true result=true');
      return;
    }
    if (const {'answer', 'missed', 'hidden', 'erase'}.contains(stage)) {
      final peer = (await devices())!.single.peer;
      final handle = host.handle;
      Future<List<OwnedTask>> rows() async =>
          (await t.runAsync(() => listOwnedTasks(handle: handle, peer: peer)))!;
      Future<void> submit(String question) async {
        await t.enterText(find.byType(TextField).last, question);
        await tap('预览发送内容');
        await tap('仅批准本次发送');
      }

      final proof = File('$root/task');
      if (stage == 'answer') {
        final seed = Random.secure().nextInt(1 << 30);
        final marker = 'ORANGE_$seed';
        await submit(
          'Repeat this exact verification token without commentary: $marker',
        );
        final deadline = DateTime.now().add(const Duration(seconds: 130));
        while (find.textContaining(marker).evaluate().isEmpty) {
          if (DateTime.now().isAfter(deadline)) {
            fail('confirmed answer timeout');
          }
          await tap('查询原任务');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 200)),
          );
        }
        final row = (await rows()).single;
        expect(row.phase, 'completed');
        proof.writeAsStringSync(row.id, flush: true);
        debugPrint('CHECK_ANSWER verified=true approvedOnce=true');
      } else {
        final original = proof.readAsStringSync();
        Future<OwnedTask> item() async =>
            (await rows()).singleWhere((r) => r.id == original);
        if (stage == 'missed') {
          expect((await item()).phase, 'completed');
          await submit('disconnected submission fixture');
          final missing = (await rows()).singleWhere(
            (r) => r.phase == 'unconfirmed',
          );
          final denied = await t.runAsync(() async {
            await expectLater(
              forgetOwnedTask(handle: handle, peer: peer, id: missing.id),
              throwsA(
                isA<BridgeError>().having(
                  (e) => e.code,
                  'code',
                  'OWNED_CHANGED',
                ),
              ),
            );
            return true;
          });
          expect(denied, isTrue);
        }
        expect(
          (await rows()).where((v) => v.phase == 'unconfirmed'),
          hasLength(1),
        );
        expect(find.textContaining('尚未收到回执'), findsOneWidget);
        switch (stage) {
          case 'missed':
            await tap('删除回答');
            await tap('确认');
            expect((await item()).phase, 'delete_pending');
            expect(find.text('再次请求删除'), findsOneWidget);
            debugPrint(
              'CHECK_MISSED sendUnconfirmed=true unconfirmedDeleteDenied=true deletePending=true',
            );
          case 'hidden':
            final read = await t.runAsync(
              () => inspectOwnedTask(handle: handle, peer: peer, id: original),
            );
            expect(read!.phase, 'delete_pending');
            expect(read.result, isNull);
            expect(read.expiresUnix, isNull);
            final query = find.byKey(ValueKey('owned-query-$original'));
            await t.ensureVisible(query);
            await t.pumpAndSettle();
            await t.tap(query);
            await t.pump();
            await settle();
            expect(find.byKey(const ValueKey('device-answer')), findsNothing);
            expect(find.textContaining('删除尚未确认'), findsOneWidget);
            await tap('再次请求删除');
            await tap('返回');
            expect((await item()).phase, 'delete_pending');
            debugPrint('CHECK_HIDDEN payloadBlocked=true declinedRetry=true');
          case 'erase':
            await tap('再次请求删除');
            expect(find.textContaining('编号保留以防重复执行'), findsOneWidget);
            await tap('确认');
            expect((await item()).phase, 'deleted');
            expect(find.byKey(ValueKey('owned-query-$original')), findsNothing);
            await tap('撤销配对');
            await tap('确认');
            expect(find.text('已撤销设备配对。'), findsOneWidget);
            debugPrint(
              'CHECK_ERASE explicitlyApproved=true deleted=true revoked=true',
            );
        }
      }
      await t.pumpWidget(const SizedBox.shrink());
      return;
    }
    await tap('联网核对设备');
    expect(find.byKey(const ValueKey('owned-identity-report')), findsOneWidget);
    switch (stage) {
      case 'pair':
        expect(find.textContaining('已核对设备身份'), findsOneWidget);
        expect(find.textContaining('核对耗时'), findsOneWidget);
        expect((await devices())!.single.state, 'ready');
        debugPrint('CHECK_PAIRED explicit=true credentials=true identity=true');
      case 'offline':
        expect(find.textContaining('未能建立可信连接'), findsOneWidget);
        expect((await devices())!.single.state, 'ready');
        await tap('撤销配对');
        await tap('确认');
        expect((await devices())!.single.state, 'revoking');
        expect(find.text('预览发送内容'), findsNothing);
        debugPrint(
          'CHECK_OFFLINE connectFailed=true pending=true blocked=true',
        );
      case 'return':
        expect(find.textContaining('仍保留配对'), findsOneWidget);
        expect(find.textContaining('已核对设备身份'), findsNothing);
        expect((await devices())!.single.state, 'revoke_required');
        expect(find.text('预览发送内容'), findsNothing);
        await tap('联网核对设备');
        expect((await devices())!.single.state, 'revoke_required');
        await tap('撤销配对');
        await tap('确认');
        expect(await devices(), isEmpty);
        debugPrint('CHECK_RECOVERY rechecked=2 reenabled=false revoked=true');
      case 'denied':
        expect(find.textContaining('本机配对已失效'), findsOneWidget);
        expect(find.text(endpoint), findsNothing);
        expect(find.text('预览发送内容'), findsNothing);
        expect(await devices(), isEmpty);
        debugPrint('CHECK_DENIED remoteRevocation=true hidden=true');
      default:
        fail('invalid stage');
    }
    await t.pumpWidget(const SizedBox.shrink());
  });
}
