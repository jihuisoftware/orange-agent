import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_model_picker.dart';

const digest =
    '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db';
const local = StudioModelOption(
  localModelId: 'present',
  modelSha256: digest,
  contextTokens: 4096,
  availability: 'idle',
  recommended: true,
);
StudioModelOption paired(
  String peer, {
  String state = 'idle',
  String backend = 'cpu-llama.cpp',
  int context = 4096,
  bool recommended = false,
}) => StudioModelOption(
  modelSha256: digest,
  contextTokens: context,
  availability: state,
  recommended: recommended,
  latencyMs: 23,
  device: OwnedDevice(
    peer: peer,
    device: '$peer-host',
    backend: backend,
    modelSha256: digest,
    endpoint: 'https://192.168.1.21:43138',
    state: 'ready',
  ),
);
Finder key(String name) => find.byKey(ValueKey(name));
Future<void> open(
  WidgetTester t,
  StudioDirectoryLoader load,
  ValueChanged<Object?> capture,
) async {
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async => capture(
              await showDialog<Object>(
                context: context,
                builder: (_) => StudioModelPicker(
                  localName: '通用 0.5B',
                  selected: null,
                  localConnected: true,
                  localCompatible: true,
                  localSettings: true,
                  sharedTasks: true,
                  load: load,
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.text('open'));
  await t.pumpAndSettle();
}

void main() {
  testWidgets(
    'public scope is explicit and never probes external models on open',
    (t) async {
      final reads = <bool>[];
      Object? chosen;
      await open(t, (include) async {
        reads.add(include);
        return [local];
      }, (v) => chosen = v);
      await t.ensureVisible(key('studio-public-models'));
      await t.tap(key('studio-public-models'));
      await t.pumpAndSettle();
      expect(chosen, ModelSetup.publicTask);
      expect(reads, [false]);
    },
  );
  testWidgets('opening a separate shared task keeps discovery local', (
    t,
  ) async {
    final reads = <bool>[];
    Object? action;
    await open(t, (include) async {
      reads.add(include);
      return [local];
    }, (v) => action = v);
    await t.ensureVisible(key('studio-shared-models'));
    await t.tap(key('studio-shared-models'));
    await t.pumpAndSettle();
    expect(action, ModelSetup.sharedTask);
    expect(reads, [false]);
  });
  testWidgets(
    'local-only first, grouped equivalent routes and explicit device selection',
    (t) async {
      final scopes = <bool>[];
      Object? picked;
      final gpu = paired('a');
      await open(t, (include) async {
        scopes.add(include);
        return [
          local,
          if (include) ...[
            gpu,
            paired('b', state: 'busy'),
            paired('c', context: 8192),
          ],
        ];
      }, (value) => picked = value);
      expect(scopes, [false]);
      expect(key('studio-local-model'), findsOneWidget);
      await t.tap(key('studio-owned-scope'));
      await t.pumpAndSettle();
      expect(scopes, [false, true]);
      expect(find.text('3 个位置 · 选择具体设备'), findsOneWidget);
      expect(key('studio-device-c-$digest'), findsOneWidget);
      await t.tap(key('model-group-$digest-4096'));
      await t.pumpAndSettle();
      expect(
        t.widget<ListTile>(key('studio-device-b-$digest')).enabled,
        isFalse,
      );
      final choice = key('studio-device-a-$digest');
      await t.ensureVisible(choice);
      await t.pumpAndSettle();
      await t.tap(choice);
      await t.pumpAndSettle();
      expect(picked, gpu);
    },
  );
  testWidgets('closing remote scope ignores an outstanding remote response', (
    t,
  ) async {
    final pending = Completer<List<StudioModelOption>>();
    Object? picked;
    await open(
      t,
      (include) => include ? pending.future : Future.value([local]),
      (v) => picked = v,
    );
    await t.tap(key('studio-owned-scope'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(key('studio-recommend'), findsNothing);
    await t.tap(key('studio-owned-scope'));
    await t.pumpAndSettle();
    pending.complete([paired('stale', recommended: true)]);
    await t.pumpAndSettle();
    expect(key('studio-device-stale-$digest'), findsNothing);
    await t.tap(key('studio-recommend'));
    await t.pumpAndSettle();
    expect(picked, local);
  });
  testWidgets('only a manual paired GPU choice can wait', (t) async {
    final gpu = paired(
      'wait',
      state: 'owner_wait',
      backend: 'nvidia-llama.cpp',
    );
    final options = [gpu, paired('cpu', state: 'owner_wait')];
    Object? picked;
    await open(t, (_) async => options, (choice) => picked = choice);
    await t.tap(key('studio-owned-scope'));
    await t.pumpAndSettle();
    expect(t.widget<ListTile>(key('studio-recommend')).enabled, isFalse);
    await t.tap(key('model-group-$digest-4096'));
    await t.pumpAndSettle();
    expect(
      t.widget<ListTile>(key('studio-device-cpu-$digest')).enabled,
      isFalse,
    );
    final tile = key('studio-device-wait-$digest');
    expect(t.widget<ListTile>(tile).enabled, isTrue);
    await t.ensureVisible(tile);
    await t.pumpAndSettle();
    await t.tap(tile);
    await t.pumpAndSettle();
    expect(picked, gpu);
  });
  testWidgets('no idle route cannot become an automatic pick', (t) async {
    await open(
      t,
      (_) async => [paired('bad', state: 'memory_low')],
      (_) => fail('unavailable route selected'),
    );
    await t.tap(key('studio-owned-scope'));
    await t.pumpAndSettle();
    expect(t.widget<ListTile>(key('studio-recommend')).enabled, isFalse);
    expect(
      t.widget<ListTile>(key('studio-device-bad-$digest')).enabled,
      isFalse,
    );
  });
}
