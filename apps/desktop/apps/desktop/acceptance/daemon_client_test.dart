import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/daemon_client.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  final profile = Platform.environment['OA_AGENTD_PROFILE']!;
  setUpAll(
    () => RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['OA_AGENTD_BRIDGE']!,
      ),
    ),
  );
  test('desktop cannot shut down service', () async {
    await expectLater(
      agentdRequest(profile: profile, commandJson: '{"op":"shutdown"}'),
      throwsA(
        isA<BridgeError>().having((e) => e.code, 'code', 'IPC_COMMAND_DENIED'),
      ),
    );
  });
  testWidgets(
    'reconnect, read persisted response and review without submitting',
    (t) async {
      await t.binding.setSurfaceSize(const Size(900, 920));
      addTearDown(() => t.binding.setSurfaceSize(null));
      Future<void> waitFor(Finder f) async {
        for (int i = 0; i < 80; i++) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 40));
          if (f.evaluate().isNotEmpty) return;
        }
        expect(f, findsOneWidget);
      }

      Future<void> click(String text) async {
        final f = find.text(text);
        await waitFor(f);
        await t.tap(f);
        await t.pump();
      }

      await t.pumpWidget(MaterialApp(home: DaemonClient(profile: profile)));
      await click('查看回答');
      await waitFor(find.byType(SelectableText));
      final response = t
          .widget<SelectableText>(find.byType(SelectableText))
          .data!;
      expect(response.toLowerCase(), contains('orange'));
      await click('本机模型');
      await waitFor(find.byType(DropdownButton<String>));
      await t.tap(find.byType(DropdownButton<String>));
      await t.pump(const Duration(milliseconds: 500));
      await t.tap(find.byType(DropdownMenuItem<String>).last);
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), 'review only');
      await click('核对目标与正文');
      await waitFor(find.text('仅批准这次后台执行'));
      await click('返回修改');
      await waitFor(find.byType(TextField));
      expect(find.text('review only'), findsOneWidget);
      await t.tap(find.byTooltip('重新连接'));
      await waitFor(find.text('查看回答'));
      expect(find.text('查看回答'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
}
