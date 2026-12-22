import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_answer_guard.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';

OwnedTask receipt({
  String peer = 'a',
  String id = 'original',
  String proof = 'proof',
  String text = 'private',
  String expires = '4102444800',
}) => OwnedTask(
  peer: peer,
  id: id,
  approval: proof,
  phase: 'completed',
  result: text,
  expiresUnix: expires,
);

void main() {
  const interval = Duration(seconds: 5);
  testWidgets('confirmed reads never extend the two minute display', (t) async {
    final hidden = <String>[];
    int reads = 0;
    final guard = OwnedAnswerGuard(
      read: (peer, id) async {
        expectSync([peer, id], ['a', 'original']);
        reads++;
        return receipt();
      },
      onHidden: hidden.add,
    );
    guard.show(receipt());
    for (var i = 0; i < 23; i++) {
      await t.pump(interval);
      expect(
        guard.value,
        receipt(),
        reason: 'tick $i, reads $reads, hidden $hidden',
      );
    }
    await t.pump(interval);
    expect(guard.value, isNull);
    expect(reads, 23);
    expect(hidden, [OwnedAnswerGuard.elapsed]);
  });
  testWidgets('changed receipt or lost connection cannot remain visible', (
    t,
  ) async {
    for (final r in [
      receipt(peer: 'b'),
      receipt(id: 'another'),
      receipt(text: 'changed'),
      receipt(proof: 'wrong'),
      receipt(expires: '4102444801'),
      null,
    ]) {
      final hidden = <String>[];
      int reads = 0;
      final guard = OwnedAnswerGuard(
        read: (_, _) async {
          reads++;
          if (r == null) throw StateError('offline');
          return r;
        },
        onHidden: hidden.add,
      );
      guard.show(receipt());
      await t.pump(interval);
      expect(guard.value, isNull);
      await t.pump(const Duration(minutes: 3));
      expect(reads, 1);
      expect(hidden, [OwnedAnswerGuard.changed]);
    }
  });
  testWidgets('membership is checked before and after remote inspection', (
    t,
  ) async {
    for (final earlier in [true, false]) {
      final hidden = <String>[];
      var calls = 0, reads = 0;
      final guard = OwnedAnswerGuard(
        read: (_, _) async {
          reads++;
          return receipt();
        },
        onHidden: hidden.add,
      );
      guard.show(receipt(), allowed: () async => ++calls == 1 && !earlier);
      await t.pump(interval);
      expect(guard.value, isNull);
      expect(hidden, [OwnedAnswerGuard.changed]);
      expect(reads, earlier ? 0 : 1);
    }
  });
  testWidgets(
    'late response does not displace another answer or start new reads',
    (t) async {
      final pending = Completer<OwnedTask>();
      final hidden = <String>[];
      var reads = 0;
      final guard = OwnedAnswerGuard(
        read: (_, _) {
          reads++;
          return pending.future;
        },
        onHidden: hidden.add,
      );
      guard.show(receipt());
      await t.pump(interval);
      await t.pump(interval);
      expect(guard.value, isNull);
      expect(hidden, [OwnedAnswerGuard.changed]);
      guard.show(receipt(id: 'second'));
      pending.complete(receipt());
      await t.pump();
      expect(guard.value?.id, 'second');
      guard.clear();
      await t.pump(const Duration(minutes: 3));
      expect(reads, 1);
      expect(hidden, hasLength(1));
    },
  );
  testWidgets(
    'a waiting action sees failure after user hides a pending answer',
    (t) async {
      final pending = Completer<OwnedTask>();
      final guard = OwnedAnswerGuard(
        read: (_, _) => pending.future,
        onHidden: (_) => fail('unexpected callback'),
      );
      guard.show(receipt());
      await t.pump(interval);
      guard.clear();
      bool? allowed;
      unawaited(
        guard.settle(receipt()).then((v) {
          allowed = v;
        }),
      );
      await t.pump();
      expect(allowed, isNull);
      pending.completeError(StateError('denied'));
      await t.pump();
      expect(allowed, isFalse);
      expect(guard.value, isNull);
    },
  );
  test('expired or absent answer never appears', () {
    final guard = OwnedAnswerGuard(
      read: (_, _) => throw StateError('unexpected read'),
      onHidden: (_) => fail('unexpected callback'),
    );
    for (final invalid in [
      receipt(expires: '1'),
      receipt(expires: 'x'),
      receipt(text: ''),
    ]) {
      expect(() => guard.show(invalid), throwsFormatException);
      expect(guard.value, isNull);
    }
  });
}
