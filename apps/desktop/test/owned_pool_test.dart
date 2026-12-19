import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/node_availability.dart';
import 'package:orange_desktop/owned_pool.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';

void main() {
  testWidgets(
    'GPU capacity exposes a numeric percentage and preserves the MiB reading',
    (t) async {
      for (final free in [0, 16003, 16384]) {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: NodeMemory(
                reading: PoolObservation(
                  modelSha256: "primary",
                  peer: 'gpu',
                  revision: '1',
                  state: free < 2048 ? 'memory_low' : 'idle',
                  latencyMs: 3,
                  observation: 'snapshot',
                  freeMib: free,
                  totalMib: 16384,
                  minimumMib: 2048,
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(find.text('可用显存 $free / 16384 MiB'), findsOneWidget);
        final bar = find.byType(LinearProgressIndicator);
        expect(
          t.getSemantics(bar).value,
          (free / 16384 * 100).round().toString(),
        );
        expect(t.takeException(), isNull);
      }
    },
  );
  PoolMember member(
    String peer, {
    bool gpu = false,
    bool included = true,
    String state = 'ready',
  }) => PoolMember(
    device: OwnedDevice(
      modelSha256:
          '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
      device: peer,
      peer: peer,
      state: state,
      backend: gpu ? 'nvidia-llama.cpp' : 'cpu-llama.cpp',
      endpoint: 'https://127.0.0.1:1234',
    ),
    revision: 'v1',
    included: included,
    label: peer,
  );
  PoolObservation check(
    String peer,
    int latency, {
    String revision = 'v1',
    int deadline = 101,
    String state = 'idle',
  }) => PoolObservation(
    modelSha256: member(peer).device.modelSha256,
    peer: peer,
    revision: revision,
    observation: 'opaque',
    state: state,
    latencyMs: latency,
    expiresUnix: deadline.toString(),
  );
  test(
    'matching only the requested model never substitutes the paired profile',
    () {
      final members = [member('gpu', gpu: true), member('cpu')];
      final primary = [check('gpu', 3), check('cpu', 2)];
      const nine = PoolObservation(
        modelSha256: 'nine',
        peer: 'gpu',
        revision: 'v1',
        state: 'memory_low',
        observation: 'b',
        latencyMs: 3,
      );
      final readings = [...primary, nine];
      expect(poolReadings(members, readings, null).length, 2);
      final limited = poolReadings(members, readings, 'nine');
      expect(limited.keys, ['gpu']);
      expect(rankPool(members, limited, '', 100), isEmpty);
      expect(poolReadings(members, primary, 'nine'), isEmpty);
      expect(poolReadings(members, [...readings, nine], 'nine'), isEmpty);
    },
  );
  test(
    'preserves explicit preference but excludes stale or unavailable members',
    () {
      final members = [
        member('gpu', gpu: true),
        member('cpu'),
        member('retired', state: 'revoking'),
        member('excluded', included: false),
        member('stale'),
      ];
      final checks = {
        'cpu': check('cpu', 8),
        'gpu': check('gpu', 11),
        'retired': check('retired', 1),
        'excluded': check('excluded', 0),
        'stale': check('stale', 0, revision: 'previous'),
      };
      List<String> ranking(String preference) => rankPool(
        members,
        checks,
        preference,
        100,
      ).map((m) => m.device.peer).toList();
      expect(ranking(''), ['cpu', 'gpu']);
      expect(ranking('nvidia-llama.cpp'), ['gpu', 'cpu']);
      checks['gpu'] = check('gpu', 0, deadline: 100);
      expect(ranking('nvidia-llama.cpp'), ['cpu']);
      for (final status in [
        'busy',
        'paused',
        'scheduled',
        'unreachable',
        'unsupported',
        'quarantined',
        'closing',
        'other',
      ]) {
        checks['cpu'] = check('cpu', 1, state: status);
        expect(ranking('cpu-llama.cpp'), isEmpty);
      }
    },
  );
}
