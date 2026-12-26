import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/daemon_client.dart';

class Service {
  final requests = <String>[];
  String instance = 'service-one';
  final firstWatch = Completer<String>();
  bool lost = false;
  bool hasReceipt = true;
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
        'jobs': [],
      },
      'models' => [
        {'target': 'local-model', 'name': 'test', 'available': true},
      ],
      'preview' => {...command, 'name': 'test', 'ticket': 'secret'},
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
  Future<void> show(WidgetTester t, Service s) async {
    await t.binding.setSurfaceSize(const Size(900, 920));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        home: DaemonClient(profile: 'test-profile', call: s.call),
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
