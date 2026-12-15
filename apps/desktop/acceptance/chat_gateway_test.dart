// Real bridge against a private local socket or an explicitly supplied test peer.
// Never reuse the application profile. The caller owns the disposable pairing.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/text_goal.dart';
import 'package:orange_desktop/chat_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/owned_node.dart' as owned;
import 'package:orange_desktop/src/rust/frb_generated.dart';

class SocketGateway extends ChatGateway {
  SocketGateway(super.handle, this.model);
  final host.ModelConnectionView model;
  @override
  Future<host.ModelConnectionView> localModel() async => model;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_CHAT_FIXTURE']!;
  final remote = env['ORANGE_CHAT_LAN'] == 'yes';
  late host.HostView session;
  late ChatGateway gateway;
  String? peer;
  setUpAll(() async {
    expect(
      root,
      matches(RegExp(r'^/private/tmp/oa-chat-test-[a-zA-Z0-9_-]+$')),
    );
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_CHAT_BRIDGE']!),
    );
    session = await host.initializeHost(
      applicationDataDirectory: '$root/client',
    );
    final handle = session.handle;
    if (remote) {
      final text = File('$root/pair.json').readAsStringSync();
      final offer = jsonDecode(text);
      expect(offer['device'], env['ORANGE_CHAT_DEVICE']);
      expect(offer['endpoint'], env['ORANGE_CHAT_ENDPOINT']);
      final r = await owned.reviewOwnedPair(handle: handle, offerJson: text);
      expect(r.backend, 'nvidia-llama.cpp');
      peer = r.peer;
      await owned.confirmOwnedAction(
        handle: handle,
        reviewId: r.reviewId,
        digest: r.digest,
      );
      gateway = ChatGateway(handle);
    } else {
      final model = await host.connectLocalModel(
        handle: handle,
        selectedDirectory: '$root/client/service',
      );
      gateway = SocketGateway(handle, model);
    }
  });
  tearDownAll(() async {
    try {
      if (peer != null) {
        await owned.revokeOwnedDevice(handle: session.handle, peer: peer!);
        expect(await gateway.devices(), isEmpty);
      }
    } finally {
      await host.closeHost(handle: session.handle);
      RustLib.dispose();
    }
  });
  testWidgets(
    'second question references the first turn without repeating the code',
    (t) async {
      t.view.physicalSize = const Size(800, 632);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final field = find.byKey(const ValueKey('chat-prompt'));
      Future<void> wait(Finder finder) async {
        final clock = Stopwatch()..start();
        while (finder.evaluate().isEmpty) {
          if (clock.elapsed.inSeconds > 60) {
            fail('Timed out waiting for $finder');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 80)),
          );
          await t.pump(const Duration(milliseconds: 100));
        }
      }

      Future<void> tap(Finder finder) async {
        await wait(finder);
        await t.ensureVisible(finder);
        await t.pumpAndSettle();
        await t.tap(finder);
        await t.pump();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: ChatPanel(gateway: gateway)),
          ),
        ),
      );
      final token = 'ORANGE_${Random.secure().nextInt(1000000)}';
      if (remote) await tap(find.byKey(ValueKey('chat-peer-$peer')));
      for (final i in [0, 1]) {
        if (remote && i == 1) await tap(find.text('引用这台设备上的上文'));
        final q = i == 0
            ? 'Repeat this exact code and nothing else: $token'
            : 'Repeat the exact code from the previous answer and nothing else.';
        await t.enterText(field, q);
        await tap(find.text(remote ? '预览本次发送' : '在本机发送'));
        if (remote) {
          final payload = find.byKey(const ValueKey('chat-payload'));
          await wait(payload);
          expect(t.widget<SelectableText>(payload).data, contains(token));
          final tasks = await t.runAsync(
            () => owned.listOwnedTasks(handle: session.handle, peer: peer!),
          );
          expect(tasks, hasLength(i));
          await tap(find.text('仅批准本次并跟踪回答'));
        }
        await wait(field);
        final text = t
            .widgetList<SelectableText>(find.byType(SelectableText))
            .map((w) => w.data)
            .toList();
        if (text.length != (i + 1) * 2) {
          debugPrint(
            t
                .widgetList<Text>(find.byType(Text))
                .map((w) => w.data)
                .whereType<String>()
                .where((e) => e.length < 66)
                .join(' | '),
          );
        }
        expect(text, hasLength((i + 1) * 2));
        expect(text.last, contains(token));
        expect(find.textContaining('本轮引用 $i 轮'), findsOneWidget);
      }
      await tap(find.text('新对话'));
      expect(find.byType(SelectableText), findsNothing);
      await t.pumpWidget(const SizedBox());
      debugPrint('CHAT_TWO_TURNS remote=$remote previousCodeRecovered=true');
    },
  );

  if (!remote) {
    test(
      'local 0.5B plans then executes only explicitly approved writing steps',
      () async {
        final goal = TextGoal(gateway);
        addTearDown(goal.dispose);
        await goal.plan(
          'Write one short welcome sentence for Orange Agent.',
          'Orange',
        );
        expect(goal.phase, GoalPhase.review);
        expect(goal.proposal, isNotEmpty);
        expect(goal.outputs, isEmpty);
        await goal.run(
          'Write a greeting for Orange Agent.\nReturn a final one-sentence greeting for Orange Agent.',
        );
        expect(goal.outputs, hasLength(2));
        expect(goal.phase, GoalPhase.check);
        expect(goal.verified, isTrue);
        goal.accept();
        expect(goal.phase, GoalPhase.accepted);
        debugPrint(
          'TEXT_GOAL modelPlanned=true approvedSteps=2 keywordVerified=true',
        );
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}
