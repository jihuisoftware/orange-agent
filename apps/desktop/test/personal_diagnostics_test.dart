import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_diagnostics.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

const sensitive = 'PRIVATE /Users/secret/task?signature=raw&token=12345';
const host = HostView(
  handle: sensitive,
  contractVersion: 'desktop-host.v1',
  runtimeVersion: '0.1.0',
  runtimeSourceCommit: '0123456789abcdef0123456789abcdef01234567',
  availableReadTools: [sensitive],
  availableEditTools: [sensitive],
);
ModelServiceView state(String phase, {String? failure}) => ModelServiceView(
  phase: phase,
  modelName: sensitive,
  modelBytes: '491400032',
  installed: true,
  instanceId: sensitive,
  failure: failure,
);

void main() {
  test('diagnostic input is allowlisted and the local service history stays bounded', () {
    final history = PersonalDiagnostics();
    for (var i = 0; i < 14; i++) {
      history.observe(state('idle'));
      history.observe(state('ready'));
    }
    history.observe(state('failed', failure: 'MODEL_BACKEND_EXITED'));
    history.observe(state(sensitive, failure: sensitive));
    history.observe(state(sensitive, failure: sensitive));
    final text = history.snapshot(host);
    expect(text, isNot(contains('PRIVATE')));
    final report = jsonDecode(text) as Map<String, dynamic>;
    expect(report['runtime_revision'], host.runtimeSourceCommit);
    expect(report['read_tools'], 1);
    expect(report['model_events'], hasLength(20));
    expect(report['model_events'][18]['failure'], 'MODEL_BACKEND_EXITED');
    expect(report['model_events'][19], {
      'installed': true,
      'failure': 'unknown',
      'phase': 'unknown',
    });
    const forged = HostView(
      handle: sensitive,
      contractVersion: sensitive,
      runtimeVersion: sensitive,
      runtimeSourceCommit: sensitive,
      availableReadTools: [],
      availableEditTools: [],
    );
    expect(history.snapshot(forged), isNot(contains('PRIVATE')));
  });

  testWidgets(
    'preview is immutable, cancel never exports, and system cancellation is not success',
    (tester) async {
      final history = PersonalDiagnostics()..observe(state('idle'));
      final exports = <String>[];
      const channel = MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'diagnosticVersions') {
          return {
            'desktop_version': '0.1.0',
            'os_version': sensitive,
            'unknown': sensitive,
          };
        }
        expect(call.method, 'savePersonalDiagnostics');
        exports.add(call.arguments as String);
        return false;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiagnosticPreviewButton(host: host, diagnostics: history),
          ),
        ),
      );
      await tester.tap(find.text('预览本机诊断'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(exports, isEmpty);
      await tester.tap(find.text('预览本机诊断'));
      await tester.pumpAndSettle();
      final text = tester
          .widget<SelectableText>(find.byType(SelectableText))
          .data!;
      expect(
        text,
        history.snapshot(
          host,
          versions: Platform.isMacOS ? {'desktop_version': '0.1.0'} : null,
        ),
      );
      expect(text, isNot(contains('PRIVATE')));
      history.observe(state('ready'));
      if (Platform.isMacOS) {
        await tester.tap(find.text('另存为 JSON'));
        await tester.pumpAndSettle();
        expect(exports, [text]);
        expect(find.text('本机诊断已保存'), findsNothing);
      } else {
        expect(find.text('另存为 JSON'), findsNothing);
      }
    },
  );
}
