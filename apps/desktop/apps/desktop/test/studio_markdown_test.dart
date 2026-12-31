import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/studio_markdown.dart';

void main() {
  testWidgets('tables render horizontally and copy as spreadsheet cells', (
    t,
  ) async {
    String? copied;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
      if (c.method == 'Clipboard.setData') copied = c.arguments['text'];
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await t.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 260,
            child: StudioMarkdown('| 产品 | 数量 |\n| --- | ---: |\n| 橙子 | 12 |'),
          ),
        ),
      ),
    );
    expect(find.byType(Table), findsOneWidget);
    await t.tap(find.text('复制表格'));
    await t.pump();
    expect(copied, '产品\t数量\n橙子\t12');
    expect(t.takeException(), isNull);
  });
  testWidgets('formatted text, fenced copy and inert external references', (
    t,
  ) async {
    String? copied;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = call.arguments['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await t.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: StudioMarkdown(
              '## 说明\n\n**重点** 和 `inline`\n\n- 第一项\n- 第二项\n\n```rust\nlet x = 1 < 2;\n```\n\n![remote](https://example.invalid/test.png) [link](file:///not-opened)',
            ),
          ),
        ),
      ),
    );
    expect(find.byType(Image), findsNothing);
    expect(find.text('rust'), findsOneWidget);
    expect(find.byTooltip('复制代码'), findsOneWidget);
    await t.tap(find.byTooltip('复制代码'));
    await t.pump();
    expect(copied, 'let x = 1 < 2;');
    expect(t.takeException(), isNull);
  });
}
