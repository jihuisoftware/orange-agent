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
  int? freeMib,
}) => StudioModelOption(
  modelSha256: digest,
  contextTokens: context,
  availability: state,
  recommended: recommended,
  latencyMs: 23,
  freeMib: freeMib,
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
  ValueChanged<Object?> capture, {
  bool waitForCatalog = true,
  OwnedDevice? preferred,
}) async {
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
                  projectName: 'sample',
                  preferred: preferred,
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
  if (waitForCatalog) {
    await t.pumpAndSettle();
  } else {
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
  }
}

void main() {
  testWidgets(
    'public orders require a separate action after loading paired devices',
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
      expect(reads, [true, false]);
    },
  );
  testWidgets('shared orders do not reload the paired device catalog', (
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
    expect(reads, [true, false]);
  });
  testWidgets(
    'paired devices are visible by default and selection stays explicit',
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
      expect(scopes, [true, false]);
      expect(t.widget<SwitchListTile>(key('studio-owned-scope')).value, isTrue);
      expect(picked, isNull);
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
  testWidgets('local-only hides devices until the picker is reopened', (
    t,
  ) async {
    final scopes = <bool>[];
    await open(t, (include) async {
      scopes.add(include);
      return [local, if (include) paired('gpu', context: 8192)];
    }, (v) => expect(v, isNull));
    final gpu = key('studio-device-gpu-$digest');
    expect(gpu, findsOneWidget);
    await t.tap(key('studio-owned-scope'));
    await t.pumpAndSettle();
    expect(gpu, findsNothing);
    expect(key('studio-local-model'), findsOneWidget);
    await t.tap(find.byTooltip('关闭'));
    await t.pumpAndSettle();
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(scopes, [true, false, false, true, false]);
    expect(gpu, findsOneWidget);
  });
  testWidgets('closing remote scope ignores an outstanding remote response', (
    t,
  ) async {
    final pending = Completer<List<StudioModelOption>>();
    Object? picked;
    await open(
      t,
      (include) => include ? pending.future : Future.value([local]),
      (v) => picked = v,
      waitForCatalog: false,
    );
    expect(key('studio-local-model'), findsOneWidget);
    expect(find.text('正在查询已配对设备…'), findsOneWidget);
    await t.tap(key('studio-owned-scope'));
    await t.pumpAndSettle();
    pending.complete([paired('stale', recommended: true)]);
    await t.pumpAndSettle();
    expect(key('studio-device-stale-$digest'), findsNothing);
    await t.tap(key('studio-recommend'));
    await t.pumpAndSettle();
    expect(picked, local);
  });
  testWidgets('a slow device never blocks choosing this Mac', (t) async {
    final pending = Completer<List<StudioModelOption>>();
    Object? picked;
    await open(
      t,
      (include) => include ? pending.future : Future.value([local]),
      (v) => picked = v,
      waitForCatalog: false,
    );
    await t.pump();
    await t.tap(key('studio-local-model'));
    await t.pumpAndSettle();
    pending.complete([paired('late')]);
    await t.pumpAndSettle();
    expect(picked, local);
  });
  testWidgets('project pin is explicit and independent of the active session', (
    t,
  ) async {
    final gpu = paired(
      'card',
      backend: 'nvidia-llama.cpp',
      context: 8192,
      freeMib: 11500,
    );
    Object? result;
    await open(
      t,
      (include) async => [local, if (include) gpu],
      (v) => result = v,
    );
    expect(find.textContaining('11500 MiB'), findsOneWidget);
    final pin = key('studio-pin-card-$digest');
    await t.ensureVisible(pin);
    await t.pumpAndSettle();
    await t.tap(pin);
    await t.pumpAndSettle();
    expect((result as ProjectModelChoice).device, gpu.device);
    await open(
      t,
      (include) async => [local, if (include) gpu],
      (v) => result = v,
      preferred: gpu.device,
    );
    expect(find.textContaining('项目首选 ·'), findsOneWidget);
    await t.tap(find.text('取消首选'));
    await t.pumpAndSettle();
    expect((result as ProjectModelChoice).device, isNull);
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
    expect(t.widget<ListTile>(key('studio-recommend')).enabled, isFalse);
    expect(
      t.widget<ListTile>(key('studio-device-bad-$digest')).enabled,
      isFalse,
    );
  });
}
