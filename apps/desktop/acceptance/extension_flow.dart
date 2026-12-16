import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_order_panel.dart';

import 'extensions_ui.dart' show terminalCode;

const privateMarker = 'DO_NOT_FORWARD_78491';
final extensionPort = int.tryParse(
  Platform.environment['OA_COMPUTE_PORT'] ?? '',
);

Future<void> selectToolText(
  WidgetTester t,
  String excerpt,
  String task,
  String destination, {
  bool installed = false,
}) async {
  final port = extensionPort!;
  Finder key(String k) => find.byKey(ValueKey(k));
  Future<void> wait(Finder f) async {
    final end = DateTime.now().add(const Duration(seconds: 18));
    while (f.evaluate().isEmpty ||
        find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
      if (DateTime.now().isAfter(end)) {
        final note = t
            .widgetList<Text>(find.byKey(const ValueKey('mcp-note')))
            .firstOrNull;
        fail('Extension control unavailable $f, notice=${note?.data}');
      }
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> tap(Finder f) async {
    await wait(f);
    FocusManager.instance.primaryFocus?.unfocus();
    await t.pumpAndSettle();
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pump();
  }

  final plugin = key('plugin-markdown_tasks-$port');
  if (!installed) {
    await wait(key('mcp-port'));
    if (destination == 'market') {
      final root = Platform.environment['ORANGE_ORDER_WORK']!;
      await t.enterText(key('mcp-pair-code'), terminalCode(root, 'pair-order'));
      await tap(key('mcp-pair'));
      await wait(key('paired-status'));
      expect(key('mcp-pair-code'), findsNothing);
    } else {
      await t.enterText(key('mcp-port'), port.toString());
      await tap(find.text('读取工具目录'));
    }
    await tap(key('inspect-markdown_tasks'));
    await tap(find.text('确认安装此工具'));
    await tap(plugin);
    await tap(find.text('启用此版本'));
    await tap(plugin);
    await wait(key('mcp-text'));
    await t.enterText(
      key('mcp-text'),
      '- [ ] $privateMarker\n- [ ] $excerpt\n- [x] not selected',
    );
    await tap(find.text('预览本次调用'));
    await tap(find.text('仅批准本次调用'));
    await wait(key('mcp-answer'));
    expect(
      t.widget<SelectableText>(key('mcp-answer')).data,
      contains(privateMarker),
    );
  }
  await tap(key('extension-compute'));
  await wait(key('compute-source'));
  final source = t.widget<TextField>(key('compute-source'));
  expect(source.readOnly, isTrue);
  final raw = source.controller!.text;
  final at = raw.indexOf(excerpt);
  expect(at, greaterThanOrEqualTo(0));
  await t.enterText(key('compute-task'), task);
  await t.pump();
  final button = key('compute-$destination');
  expect(t.widget<OutlinedButton>(button).onPressed, isNull);
  source.controller!.selection = TextSelection(
    baseOffset: at,
    extentOffset: at + excerpt.length,
  );
  await t.pump();
  expect(t.widget<SelectableText>(key('compute-excerpt')).data, excerpt);
  expect(t.widget<OutlinedButton>(button).onPressed, isNotNull);
  if (destination == 'market') {
    expect(
      t
          .state<PersonalOrderPanelState>(find.byType(PersonalOrderPanel))
          .extensionProblem,
      isNull,
      reason: t
          .widgetList<SelectableText>(key('order-notice'))
          .firstOrNull
          ?.data,
    );
  }
  await tap(button);
  await wait(key('compute-exact'));
  final sent = t.widget<SelectableText>(key('compute-exact')).data!;
  expect(sent, contains(excerpt));
  expect(sent, contains(task));
  expect(sent, isNot(contains(privateMarker)));
  expect(sent, isNot(contains('not selected')));
}
