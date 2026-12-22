import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_task_watch.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';

OwnedTask receipt(String phase, {String proof = 'proof'}) =>
    OwnedTask(id: 'id', peer: 'peer', phase: phase, approval: proof);

const offline = BridgeError(code: 'OWNED_UNCONFIRMED', correlationId: 'test');
void main() {
  testWidgets('waiting GPU is polled without another submission', (t) async {
    final states = <String>[];
    final watch = OwnedTaskWatch(
      read: (peer, id) async {
        expectSync([peer, id], ['peer', 'id']);
        return receipt(['waiting_gpu', 'running', 'completed'][states.length]);
      },
      onReceipt: (r) => states.add(r.phase),
      onError: (_, _) => fail('unexpected failure'),
    );
    watch.start(receipt('waiting_gpu'));
    await t.pump();
    await t.pump(const Duration(seconds: 2));
    await t.pump(const Duration(seconds: 2));
    expect(states, ['waiting_gpu', 'running', 'completed']);
    watch.stop();
  });
  testWidgets('lost connection only reads the same task until completion', (
    t,
  ) async {
    var calls = 0;
    final phases = <String>[];
    final waits = <int>[];
    final watch = OwnedTaskWatch(
      read: (peer, id) async {
        expectSync([peer, id], ['peer', 'id']);
        if (++calls <= 2) throw offline;
        return receipt(calls == 3 ? 'running' : 'completed');
      },
      onReceipt: (r) => phases.add(r.phase),
      onError: (e, d) => waits.add(d!.inSeconds),
    );
    watch.start(receipt('unknown'));
    await t.pump();
    for (final seconds in [1, 2, 2, 30]) {
      await t.pump(Duration(seconds: seconds));
    }
    expectSync(calls, 4);
    expectSync(waits, [1, 2]);
    expectSync(phases, ['running', 'completed']);
    expectSync(watch.id, isNull);
  });

  testWidgets('closed panel discards late answers and scheduled retries', (
    t,
  ) async {
    final pending = Completer<OwnedTask>();
    var calls = 0;
    final watch = OwnedTaskWatch(
      read: (p, i) async {
        if (++calls == 1) return pending.future;
        throw offline;
      },
      onReceipt: (_) => fail('late answer'),
      onError: (e, d) => expectSync(d, isNotNull),
    );
    watch.start(receipt('running'));
    watch.stop();
    pending.complete(receipt('completed'));
    await t.pump();
    watch.start(receipt('running'));
    await t.pump();
    watch.stop();
    await t.pump(const Duration(minutes: 1));
    expectSync(calls, 2);
  });

  testWidgets('denial, changed proof and terminal unknown stop immediately', (
    t,
  ) async {
    var calls = 0;
    final watch = OwnedTaskWatch(
      read: (p, i) async {
        if (++calls == 1) {
          throw const BridgeError(code: 'OWNED_DENIED', correlationId: 'x');
        }
        if (calls == 2) return receipt('completed', proof: 'changed');
        return receipt('unknown');
      },
      onReceipt: (r) => expectSync(r.phase, 'unknown'),
      onError: (error, delay) => expectSync(delay, isNull),
    );
    for (var i = 1; i <= 3; i++) {
      watch.start(receipt('running'));
      await t.pump();
      expectSync(watch.id, isNull);
      await t.pump(const Duration(minutes: 2));
      expectSync(calls, i);
    }
  });

  testWidgets('continuous failures stop after five retries', (t) async {
    var calls = 0;
    final watch = OwnedTaskWatch(
      read: (p, i) async {
        calls++;
        throw offline;
      },
      onReceipt: (_) => fail('unexpected result'),
      onError: (_, d) =>
          expectSync(d?.inSeconds, calls == 6 ? null : 1 << (calls - 1)),
    );
    watch.start(receipt('running'));
    await t.pump();
    for (var i = 0; i < 7; i++) {
      await t.pump(const Duration(seconds: 30));
    }
    expectSync(calls, 6);
    expectSync(watch.id, isNull);
  });
}
