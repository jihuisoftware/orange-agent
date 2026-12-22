import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:orange_desktop/ordered_quote_dialog.dart';

void main() {
  testWidgets(
    'only distinct workspace-relative paths can be submitted in original order',
    (tester) async {
      List<String>? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                selected = await showDialog<List<String>>(
                  context: context,
                  builder: (_) => const OrderedQuoteDialog(),
                );
              },
              child: const Text('引用'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('引用'));
      await tester.pumpAndSettle();
      for (final text in [
        '',
        'a.txt\na.txt',
        '../a.txt',
        '/a.txt',
        'a\nb\nc\nd\ne',
      ]) {
        await tester.enterText(find.byType(TextField), text);
        await tester.pump();
        expect(
          tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull,
        );
      }
      await tester.enterText(find.byType(TextField), 'z/b.txt\na.txt');
      await tester.pump();
      await tester.tap(find.text('开始引用'));
      await tester.pumpAndSettle();
      expect(selected, ['z/b.txt', 'a.txt']);
    },
  );
}
