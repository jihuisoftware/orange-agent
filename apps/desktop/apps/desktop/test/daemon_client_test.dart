import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/daemon_client.dart';
import 'package:orange_desktop/daemon_receipts.dart';

class Service {
  final requests = <String>[];
  String instance = 'service-one';
  final firstWatch = Completer<String>();
  bool lost = false;
  bool hasReceipt = true;
  bool carryJob = false;
  String? done;
  int unavailable = 0;

  Future<String> call(String profile, String? id, String payload) async {
    final command = jsonDecode(payload) as Map;
    final op = command['op'] as String;
    requests.add(op);
    if (op == 'status' && unavailable-- > 0) throw StateError('offline');
    if (op == 'changes') {
      if (!firstWatch.isCompleted) return firstWatch.future;
      return Completer<String>().future;
    }
    if (op == 'confirm') {
      lost = true;
      throw StateError('lost acknowledgement');
    }
    final value = switch (op) {
      'status' => {
        'sequence': '1',
        'owned': false,
        'local': {'state': 'attached'},
        'jobs': [
          if (done != null)
            {
              'id': 'complete',
              'phase': 'done',
              'device': false,
              'codex': false,
              'limit': 256,
            },
          if (carryJob && lost && instance == 'service-two')
            {
              'id': 'job-one',
              'phase': 'paused',
              'issue': 'APPROVAL_EXPIRED',
              'device': false,
              'priority': false,
              'codex': false,
            },
        ],
      },
      'answer' => {'job': command['job'], 'answer': done},
      'models' => [
        {
          'target': 'local-${"a" * 64}',
          'name': 'test',
          'available': true,
          'directory': {
            'model_sha256': 'a' * 64,
            'context_tokens': 4096,
            'availability': 'idle',
            'recommended': true,
          },
        },
      ],
      'preview' => {
        ...command,
        'name': 'test',
        'ticket': 'secret',
        if (carryJob) 'job': 'job-one',
      },
      'preview_renewal' => {
        'job': command['job'],
        'name': 'test',
        'target': 'local-model',
        'text': 'review original',
        'ticket': 'new-ticket',
        'priority': false,
        'codex': false,
        'expires_unix': (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 70)
            .toString(),
        'limit': 256,
      },
      'approve_renewal' => {'job': command['job']},
      'receipt' => {'job': hasReceipt && lost ? 'job-one' : null},
      _ => throw StateError('unexpected command $op'),
    };
    return jsonEncode({
      'version': 1,
      'instance': instance,
      'value': value,
      'error': null,
    });
  }
}

void main() {
  testWidgets(
    'health expands from the private status without dispatching, waking a model or listing peers',
    (t) async {
      final service = Service();
      await t.pumpWidget(
        MaterialApp(
          home: DaemonClient(profile: 'temporary', call: service.call),
        ),
      );
      await t.pumpAndSettle();
      expect(find.textContaining('已连接外部本机模型'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('daemon-health')));
      await t.pumpAndSettle();
      expect(find.textContaining('后台协作未开启'), findsOneWidget);
      expect(service.requests, ['status', 'changes']);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'export re-reads the accepted daemon answer and discards a changed selection',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      const channel = MethodChannel('orange_agent/platform');
      final service = Service()..done = 'one committed answer';
      final methods = <String>[];
      var changed = false;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        methods.add(call.method);
        if (call.method == 'chooseMissionDestination') {
          if (changed) service.done = 'different text';
          return 'selected-once';
        }
        final args = call.arguments as Map;
        expect(args['token'], 'selected-once');
        if (call.method == 'savePersonalAttachment') {
          expect(
            utf8.decode(args['content'] as Uint8List),
            'one committed answer',
          );
          return true;
        }
        expect(call.method, 'discardPersonalAttachmentDestination');
        return null;
      });
      try {
        await t.pumpWidget(
          MaterialApp(
            home: DaemonClient(profile: 'temporary', call: service.call),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(find.text('查看回答'));
        await t.pumpAndSettle();
        final save = find.byKey(const ValueKey('service-answer-docx'));
        for (final replace in [false, true]) {
          changed = replace;
          await t.ensureVisible(save);
          await t.tap(save);
          await t.pumpAndSettle();
        }
        expect(methods, [
          'chooseMissionDestination',
          'savePersonalAttachment',
          'chooseMissionDestination',
          'discardPersonalAttachmentDestination',
        ]);
        expect(service.requests.where((r) => r == 'answer'), hasLength(5));
        expect(find.byType(SelectableText), findsNothing);
        expect(service.requests, isNot(contains('confirm')));
      } finally {
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        await t.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
  test(
    'a directory link cannot redirect a receipt read, reservation or clearing',
    () {
      final tmp = Directory.systemTemp.createTempSync('oa-receipt-link-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final owner = Directory('${tmp.path}/client')..createSync();
      final other = Directory('${tmp.path}/other')..createSync();
      final book = DaemonReceipts('${owner.path}/', 'profile');
      final tag = book.reserve('task');
      final entries = Directory('${owner.path}/daemon-pending-v1');
      entries.renameSync('${other.path}/markers');
      Link(entries.path).createSync('${other.path}/markers');
      final denies = throwsA(isA<FileSystemException>());
      expect(book.pending, denies);
      expect(() => book.reserve('new'), denies);
      expect(() => book.clear(tag), denies);
      expect(Directory('${other.path}/markers').listSync(), hasLength(1));
      final rootLink = Link('${tmp.path}/linked')..createSync(other.path);
      final redirected = DaemonReceipts('${rootLink.path}///', 'profile');
      expect(() => redirected.reserve('new'), denies);
      expect(other.listSync(), hasLength(1));
    },
  );

  Future<void> show(
    WidgetTester t,
    Service s, {
    Directory? root,
    String profile = 'test-profile',
  }) async {
    await t.binding.setSurfaceSize(const Size(900, 920));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        home: DaemonClient(
          profile: profile,
          call: s.call,
          receiptDirectory: root == null ? null : () async => root.path,
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> submit(WidgetTester t) async {
    await t.tap(find.text('本机模型'));
    await t.pumpAndSettle();
    await t.tap(find.byType(DropdownButton<String>));
    await t.pumpAndSettle();
    await t.tap(find.text('test').hitTestable().last);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'hello');
    await t.pump();
    await t.tap(find.text('核对目标与正文'));
    await t.pumpAndSettle();
    await t.tap(find.text('仅批准这次后台执行'));
    await t.pumpAndSettle();
  }

  testWidgets(
    'studio handoff reads the exact draft once and never submits or imports again on reconnect',
    (t) async {
      final service = Service();
      var reads = 0;
      var live = true;
      await t.binding.setSurfaceSize(const Size(960, 960));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        MaterialApp(
          home: DaemonClient(
            profile: 'preview-profile',
            call: service.call,
            standalone: false,
            prepareDraft: true,
            workbench: (history) {
              expect(history, isFalse);
              reads++;
              return (
                text: 'project note',
                count: 0,
                current: () => live,
                verify: () async => live,
              );
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(reads, 1);
      expect(service.requests, ['status', 'changes']);
      expect(find.textContaining('已带入工作台草稿'), findsOneWidget);
      await t.tap(find.text('本机模型'));
      await t.pumpAndSettle();
      await t.tap(find.byType(DropdownButton<String>));
      await t.pumpAndSettle();
      await t.tap(find.text('test').hitTestable().last);
      await t.pumpAndSettle();
      expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text,
        'project note',
      );
      live = false;
      await t.tap(find.text('核对目标与正文'));
      await t.pumpAndSettle();
      expect(find.textContaining('来源或权限已变化'), findsOneWidget);
      expect(service.requests, isNot(contains('preview')));
      live = true;
      await t.tap(find.byTooltip('重新连接'));
      await t.pumpAndSettle();
      expect(reads, 1);
      expect(service.requests, isNot(contains('confirm')));
      expect(find.textContaining('已带入工作台草稿'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'lost confirmation survives a closed client without retaining an approval or switching profiles',
    (t) async {
      final base = Directory.systemTemp.createTempSync('oa-receipt-');
      addTearDown(() => base.deleteSync(recursive: true));
      final service = Service()
        ..hasReceipt = false
        ..carryJob = true;
      await show(t, service, root: base);
      await submit(t);
      expect(service.requests.where((op) => op == 'confirm'), hasLength(1));
      await t.pumpWidget(const SizedBox());
      final marker = base.listSync(recursive: true).whereType<File>().single;
      expect(marker.lengthSync(), 0);
      expect(
        marker.uri.pathSegments.last,
        matches(RegExp(r'^[0-9a-f]{64}\.[0-9a-f]{64}$')),
      );
      expect(DaemonReceipts(base.path, 'different').pending(), isNull);
      service.instance = 'service-two';
      await show(t, service, root: base, profile: 'different');
      expect(find.textContaining('已找回原任务'), findsNothing);
      expect(marker.existsSync(), isTrue);
      await t.pumpWidget(const SizedBox());
      service.instance = 'service-three';
      await show(t, service, root: base);
      expect(find.textContaining('上次关闭前未收到回执'), findsOneWidget);
      expect(find.text('核对原提交'), findsNothing);
      expect(find.text('hello'), findsNothing);
      await t.pumpWidget(const SizedBox());
      service.instance = 'service-two';
      await show(t, service, root: base);
      expect(find.textContaining('已找回原任务 job-one'), findsOneWidget);
      expect(marker.existsSync(), isFalse);
      expect(service.requests.where((op) => op == 'confirm'), hasLength(1));
      expect(service.requests.where((op) => op == 'receipt'), hasLength(1));
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a conflicting marker appearing after connect stops confirmation',
    (t) async {
      final base = Directory.systemTemp.createTempSync('oa-collision-');
      addTearDown(() => base.deleteSync(recursive: true));
      final service = Service()..carryJob = true;
      final records = DaemonReceipts(base.path, 'test-profile');
      await show(t, service, root: base);
      final existing = records.reserve('different-job');
      await submit(t);
      expect(service.requests, isNot(contains('confirm')));
      expect(records.pending(), existing);
      expect(find.textContaining('已暂停新提交'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('read-only reconnect uses backoff and stops when disposed', (
    t,
  ) async {
    final service = Service()..unavailable = 1;
    await show(t, service);
    expect(service.requests, ['status']);
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(service.requests, ['status', 'status', 'changes']);
    service.firstWatch.completeError(StateError('disconnect'));
    await t.pump();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 2));
    expect(service.requests, ['status', 'status', 'changes']);
  });
  testWidgets('lost commit acknowledgement is looked up, never replayed', (
    t,
  ) async {
    final service = Service();
    await show(t, service);
    await submit(t);
    expect(service.requests.where((v) => v == 'confirm'), hasLength(1));
    expect(service.requests.last, 'receipt');
    expect(find.textContaining('已找回原任务 job-one'), findsOneWidget);
    expect(find.text('hello'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'restart reconciles the reserved job id and only a fresh review can resume it',
    (t) async {
      final service = Service()
        ..hasReceipt = false
        ..carryJob = true;
      await show(t, service);
      await submit(t);
      expect(find.textContaining('原任务编号 job-one'), findsOneWidget);
      service.instance = 'service-two';
      service.firstWatch.completeError(StateError('disconnect'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      expect(find.textContaining('已找回原任务 job-one'), findsOneWidget);
      expect(service.requests.where((op) => op == 'receipt'), hasLength(1));
      expect(service.requests.where((op) => op == 'confirm'), hasLength(1));
      await t.tap(find.byKey(const ValueKey('daemon-renew-job-one')));
      await t.pumpAndSettle();
      expect(find.text('review original'), findsOneWidget);
      expect(service.requests.last, 'preview_renewal');
      await t.tap(find.text('批准原任务重新排队'));
      await t.pumpAndSettle();
      expect(service.requests.last, 'approve_renewal');
      expect(service.requests.where((op) => op == 'confirm'), hasLength(1));
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'a changed service never receives an old ticket or restores a review',
    (t) async {
      final service = Service()..hasReceipt = false;
      await show(t, service);
      await submit(t);
      expect(find.textContaining('上次提交结果待核对'), findsOneWidget);
      service.instance = 'service-two';
      service.firstWatch.completeError(StateError('disconnect'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      await t.pump();
      expect(service.requests.where((v) => v == 'receipt'), hasLength(1));
      expect(service.requests.where((v) => v == 'confirm'), hasLength(1));
      expect(find.text('核对原提交'), findsNothing);
      expect(find.text('仅批准这次后台执行'), findsNothing);
      expect(find.text('清除草稿并结束核对'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
}
