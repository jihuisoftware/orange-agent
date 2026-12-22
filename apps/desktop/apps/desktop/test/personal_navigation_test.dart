import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_navigation.dart';

void main() {
  testWidgets(
    'shortcuts and menu reach an offscreen task without losing draft text',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 380));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final editor = TextEditingController();
      addTearDown(editor.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.macOS),
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
              child: PersonalNavigation(
                showModels: false,
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      const SectionTarget(
                        PersonalSection.workspace,
                        child: Text('选择目录'),
                      ),
                      const SizedBox(height: 800),
                      SectionTarget(
                        PersonalSection.task,
                        child: TextField(controller: editor),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(TextField).hitTestable(), findsNothing);
      await tester.tap(find.text('快速导航'));
      await tester.pumpAndSettle();
      expect(find.text('模型'), findsNothing);
      await tester.tap(find.text('任务'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField).hitTestable(), findsOneWidget);
      await tester.enterText(find.byType(TextField), '未提交的任务');
      await tester.pump();
      Future<void> jump(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();
      }

      await jump(LogicalKeyboardKey.digit2);
      expect(find.text('选择目录').hitTestable(), findsOneWidget);
      await jump(LogicalKeyboardKey.digit1);
      expect(find.byType(TextField).hitTestable(), findsOneWidget);
      expect(editor.text, '未提交的任务');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue,
      );
    },
  );
  testWidgets(
    'non-Apple shortcuts jump to the model panel and the old host is detached',
    (tester) async {
      Widget app(String host) => MaterialApp(
        theme: ThemeData(platform: TargetPlatform.windows),
        home: Scaffold(
          body: PersonalNavigation(
            key: ValueKey(host),
            showModels: true,
            child: SingleChildScrollView(
              child: Column(
                children: [
                  SectionTarget(PersonalSection.task, child: Text('任务 $host')),
                  const SizedBox(height: 1200),
                  SectionTarget(
                    PersonalSection.models,
                    child: Text('本地模型 $host'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(app('first'));
      await tester.pumpAndSettle();
      expect(find.text('本地模型 first').hitTestable(), findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.text('本地模型 first').hitTestable(), findsOneWidget);
      await tester.pumpWidget(app('second'));
      await tester.pumpAndSettle();
      expect(find.text('本地模型 first'), findsNothing);
      expect(find.text('任务 second').hitTestable(), findsOneWidget);
      await tester.tap(find.text('快速导航'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('navigate-models')));
      await tester.pumpAndSettle();
      expect(find.text('本地模型 second').hitTestable(), findsOneWidget);
    },
  );
}
