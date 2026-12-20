import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_navigation.dart';

void main() {
  testWidgets(
    'private page is disposed, draft survives switching and resizing',
    (t) async {
      await t.binding.setSurfaceSize(const Size(1180, 650));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: PersonalNavigation(
              workbench: true,
              showModels: true,
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    TaskDestination(),
                    WorkbenchPage(
                      PersonalSection.task,
                      child: SectionTarget(
                        PersonalSection.task,
                        child: TextField(key: ValueKey('draft')),
                      ),
                    ),
                    WorkbenchPage(
                      PersonalSection.devices,
                      child: SectionTarget(
                        PersonalSection.devices,
                        child: TextField(key: ValueKey('private')),
                      ),
                    ),
                    WorkbenchPage(
                      PersonalSection.models,
                      child: SectionTarget(
                        PersonalSection.models,
                        child: Text('选择模型'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      Finder key(String id) => find.byKey(ValueKey(id));
      Future<void> tap(String id) async {
        await t.tap(key(id));
        await t.pumpAndSettle();
      }

      await t.enterText(key('draft'), '留在本机');
      expect(key('private'), findsNothing);
      await tap('destination-devices');
      expect(find.text('留在本机'), findsNothing);
      await t.enterText(key('private'), '设备专用');
      await tap('side-models');
      expect(find.text('选择模型'), findsOneWidget);
      expect(find.text('设备专用', skipOffstage: false), findsNothing);
      await t.binding.setSurfaceSize(const Size(800, 600));
      await t.pumpAndSettle();
      await tap('session-tools');
      await tap('navigate-task');
      expect(find.text('留在本机'), findsOneWidget);
      await t.binding.setSurfaceSize(const Size(520, 600));
      await t.pumpAndSettle();
      expect(find.text('留在本机'), findsOneWidget);
      await t.tap(find.text('快速导航'));
      await t.pumpAndSettle();
      expect(find.byType(PopupMenuItem<PersonalSection>), findsNWidgets(4));
      await tap('navigate-devices');
      expect(key('private'), findsOneWidget);
      expect(find.text('设备专用'), findsNothing);
    },
  );
}
