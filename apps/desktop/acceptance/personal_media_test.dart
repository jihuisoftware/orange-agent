import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_media_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_MEDIA_WORK']!);
  late host.HostView session;
  File file(String name) => File('${tmp.path}/$name');
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_MEDIA_BRIDGE']!,
      ),
    );
    session = await host.initializeHost(
      applicationDataDirectory: file('host').path,
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: session.handle);
    RustLib.dispose();
  });
  testWidgets(
    'personal media explicit consent, incoming preview, exact native file and logical deletion',
    (t) async {
      t.view.physicalSize = const Size(1100, 1900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      var ext = 'txt';
      String? saveDigest;
      const channel = MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'openPersonalJobLogin':
            final url = call.arguments as String;
            expect(url.contains('om1.'), isFalse);
            file('url.pending').writeAsStringSync(url, flush: true);
            file('url.pending').renameSync(file('url').path);
            return true;
          case 'selectPersonalAttachment':
            expect(call.arguments, contains(ext));
            final bytes = file('selected.$ext').readAsBytesSync();
            return {'content': bytes, 'extension': ext};
          case 'choosePersonalAttachmentDestination':
            expect(call.arguments['extension'], ext);
            saveDigest = call.arguments['sha256'] as String;
            return 'private-$ext';
          case 'savePersonalAttachment':
            expect(call.arguments['token'], 'private-$ext');
            final bytes = call.arguments['content'] as Uint8List;
            expect(bytes, file('sample.$ext').readAsBytesSync());
            file('received.$ext').writeAsBytesSync(bytes, flush: true);
            file('digest.$ext.pending')
                .writeAsStringSync(saveDigest!, flush: true);
            file('digest.$ext.pending').renameSync(file('digest.$ext').path);
            final deadline = DateTime.now().add(const Duration(seconds: 15));
            while (!file('saved.$ext.ok').existsSync()) {
              if (DateTime.now().isAfter(deadline)) {
                fail('Native save was not confirmed');
              }
              await Future<void>.delayed(const Duration(milliseconds: 40));
            }
            return file('saved.$ext').existsSync() &&
                file('saved.$ext').lengthSync() == bytes.length;
          default:
            throw StateError('Unexpected native operation');
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Finder key(String tag) => find.byKey(ValueKey('media-$tag'));
      Future<void> until(bool Function() check, String stage) async {
        final end = DateTime.now().add(const Duration(seconds: 30));
        while (!check()) {
          if (DateTime.now().isAfter(end)) fail('timeout at $stage');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 35)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> wait(Finder f) =>
          until(() => f.evaluate().isNotEmpty, f.toString());
      Future<void> tap(Finder f) async {
        await wait(f);
        await until(
          () => find.byType(LinearProgressIndicator).evaluate().isEmpty,
          'idle',
        );
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
      }

      Future<void> barrier(String name) async {
        file(name).createSync();
        await until(() => file('$name.ok').existsSync(), name);
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PersonalMediaPanel(handle: session.handle),
            ),
          ),
        ),
      );
      await tap(find.text('个人附件'));
      await wait(key('ca'));
      await t.enterText(key('ca'), file('ca.pem').readAsStringSync());
      await tap(key('login'));
      await wait(key('proof'));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      await until(() => file('confirmation').existsSync(), 'approval');
      final proof = jsonDecode(file('confirmation').readAsStringSync());
      file('confirmation').deleteSync();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(find.textContaining(proof['grant'] as String), findsOneWidget);
      await t.enterText(key('proof'), proof['proof'] as String);
      await tap(find.text('确认附件管理配对'));
      await wait(key('pick'));
      for (final format in ['txt', 'png', 'wav']) {
        ext = format;
        await tap(key('pick'));
        await wait(find.text('本机预览 · 尚未上传'));
        await wait(key('upload'));
        if (ext == 'txt') expect(find.text('个人文档 🍊\n'), findsOneWidget);
        if (ext == 'png') expect(find.text('2 × 1 像素'), findsOneWidget);
        if (ext == 'wav') {
          expect(find.textContaining('16000 Hz'), findsOneWidget);
        }
        await barrier('reviewed-$ext');
        await tap(key('upload'));
        await wait(find.text('上传已确认，附件可用。'));
        await barrier('uploaded-$ext');
        await tap(find.text('预览'));
        await wait(find.text('关闭预览'));
        if (ext == 'txt') expect(find.text('个人文档 🍊\n'), findsOneWidget);
        await tap(find.text('关闭预览'));
        await tap(find.text('另存为'));
        await wait(find.text('副本已保存，未自动打开。'));
        await barrier('export-$ext');
        await tap(find.text('删除'));
        await wait(key('confirm-delete'));
        await barrier('deleting-$ext');
        await tap(key('confirm-delete'));
        await wait(find.text('原版本已逻辑删除，不能再下载。'));
        await barrier('deleted-$ext');
        expect(find.text('暂无个人附件。'), findsOneWidget);
        debugPrint('VERIFIED personal attachment $ext');
      }
      await tap(key('pick'));
      await wait(key('upload'));
      await barrier('withdraw');
      await t.pump(const Duration(seconds: 11));
      await wait(find.text('登录并管理个人附件'));
      expect(key('upload'), findsNothing);
      expect(find.text('本机预览 · 尚未上传'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
      debugPrint(
        'VERIFIED pending attachment cleared on withdrawal, no automatic open',
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
