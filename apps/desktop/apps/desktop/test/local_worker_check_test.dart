import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/local_worker_check.dart';
import 'package:orange_desktop/personal_supply_panel.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class _Offline implements RustLibApi {
  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async {
    throw StateError('offline');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const channel = MethodChannel('orange_agent/platform');
  final mac = TargetPlatformVariant.only(TargetPlatform.macOS);
  final button = find.byKey(const ValueKey('inspect-local-worker'));
  final archive = find.byKey(const ValueKey('inspect-personal-archive'));
  final field = find.byKey(const ValueKey('local-worker-pid'));
  final passed = find.textContaining('所选文件与 Worker 开发版');
  const valid = {
    'state': 'verified',
    'revision': 'aa67e9201201',
    'process': 'notRequested',
  };
  late Future<Object?> Function(String value) respond;
  final sent = <String>[];
  final packages = <Object?>[];
  setUp(() {
    sent.clear();
    packages.clear();
    respond = (_) async => valid;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'inspectPersonalArchive') {
        packages.add(call.arguments);
        return respond(call.arguments as String);
      }
      expect(call.method, 'inspectLocalWorker');
      sent.add(call.arguments as String);
      return respond(sent.last);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  });

  Future<void> load(
    WidgetTester tester, {
    bool panel = false,
    String host = 'host',
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: panel
                ? PersonalSupplyPanel(handle: host)
                : const LocalWorkerCheck(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets('archive never sends a PID or grants executable approval', (
    tester,
  ) async {
    await load(tester);
    await tap(tester, find.text('同时核验进程'));
    await tester.enterText(field, '234');
    final reply = {
      'state': 'archiveVerified',
      'revision': '123abc123abc',
      'digest': 'a' * 64,
    };
    respond = (_) async => reply;
    await tap(tester, archive);
    expect(packages, ['']);
    expect(sent, isEmpty);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.textContaining('服务包与桌面版本匹配'), findsOneWidget);
    expect(passed, findsNothing);
    await tap(tester, find.text('取消进程核验'));
    await tap(tester, button);
    expect(passed, findsNothing);
    expect(find.textContaining('服务包与桌面版本匹配'), findsNothing);
  }, variant: mac);

  testWidgets(
    'archive refuses worker reports, bad metadata and stale completions',
    (tester) async {
      await load(tester);
      final reply = {
        'state': 'archiveVerified',
        'revision': '123abc123abc',
        'digest': 'a' * 64,
      };
      for (final bad in [
        valid,
        {'state': 'mismatch'},
        {...reply, 'digest': 'a' * 63},
        {...reply, 'revision': 'unexpected'},
        {...reply, 'path': 'private-name'},
      ]) {
        respond = (_) async => bad;
        await tap(tester, archive);
        expect(find.textContaining('服务包与桌面版本匹配'), findsNothing);
        expect(find.textContaining('private-name'), findsNothing);
      }
      final late = Completer<Object?>();
      respond = (_) => late.future;
      await tap(tester, archive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      late.complete(reply);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.textContaining('服务包与桌面版本匹配'), findsNothing);
      expect(sent, isEmpty);
    },
    variant: mac,
  );

  testWidgets(
    'works offline without user authority, resets on host replacement and collapse',
    (tester) async {
      RustLib.initMock(api: _Offline());
      addTearDown(RustLib.dispose);
      await load(tester, panel: true);
      expect(button, findsNothing);
      await tap(tester, find.text('个人供给设备'));
      expect(find.textContaining('无法核对供给服务地址'), findsOneWidget);
      expect(sent, isEmpty);
      await tap(tester, button);
      expect(sent, ['']);
      expect(passed, findsOneWidget);
      expect(find.textContaining('未检查进程'), findsOneWidget);
      expect(find.textContaining('接单通道就绪'), findsNothing);
      await load(tester, panel: true, host: 'new');
      expect(passed, findsNothing);
      await tap(tester, button);
      expect(passed, findsOneWidget);
      await tap(tester, find.text('个人供给设备'));
      await tap(tester, find.text('个人供给设备'));
      expect(passed, findsNothing);
    },
    variant: mac,
  );

  testWidgets('optional canonical PID, visible observation expires', (
    tester,
  ) async {
    await load(tester);
    await tap(tester, find.text('同时核验进程'));
    for (final invalid in ['', '1', '007', '-1', 'abc', '2147483648', ' 3']) {
      await tester.enterText(field, invalid);
      await tap(tester, button);
      expect(sent, isEmpty);
    }
    respond = (_) async => {...valid, 'process': 'matched'};
    await tester.enterText(field, '234');
    await tap(tester, button);
    expect(sent, ['234']);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.textContaining('核验时，指定进程'), findsOneWidget);
    await tester.enterText(field, '235');
    await tester.pump();
    expect(passed, findsNothing);
    respond = (_) async => {...valid, 'process': 'unknown'};
    await tap(tester, button);
    expect(find.textContaining('未能确认匹配的进程'), findsOneWidget);
    await tester.pump(const Duration(seconds: 61));
    await tester.pump();
    expect(passed, findsNothing);
  }, variant: mac);

  testWidgets(
    'new selection invalidates success and unsafe reports cannot claim a process',
    (tester) async {
      await load(tester);
      await tap(tester, button);
      expect(passed, findsOneWidget);
      for (final response in [
        null,
        {'state': 'unsafe'},
        {'state': 'changed'},
        {'state': 'mismatch'},
        {...valid, 'path': 'private-path'},
        {...valid, 'process': 'matched'},
        {...valid, 'revision': 'private-path'},
      ]) {
        respond = (_) async => response;
        await tap(tester, button);
        expect(passed, findsNothing);
        expect(find.textContaining('private-path'), findsNothing);
      }
      respond = (_) async =>
          throw PlatformException(code: 'ERROR', message: 'private-path');
      await tap(tester, button);
      expect(find.textContaining('private-path'), findsNothing);
      expect(passed, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: mac,
  );

  testWidgets(
    'one picker at a time, late result does not survive backgrounding',
    (tester) async {
      final reply = Completer<Object?>();
      respond = (_) => reply.future;
      await load(tester);
      await tap(tester, button);
      await tap(tester, button);
      expect(sent, ['']);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      reply.complete(valid);
      await tester.pumpAndSettle();
      expect(passed, findsNothing);
      expect(find.text('选择并核验程序'), findsOneWidget);
    },
    variant: mac,
  );

  testWidgets('no unsupported process control on other targets', (
    tester,
  ) async {
    await load(tester);
    expect(button, findsNothing);
    expect(sent, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
