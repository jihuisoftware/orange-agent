import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/owned_path.dart';
import 'package:orange_desktop/studio_routing.dart';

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
  String digest = LocalWeights.small,
  int latency = 23,
  String state = 'idle',
  String backend = 'cpu-llama.cpp',
  int context = 4096,
  bool recommended = false,
  int? freeMib,
  String? pathLabel,
  String? networkReview,
}) => StudioModelOption(
  pathLabel: pathLabel,
  networkReview: networkReview,
  modelSha256: digest,
  contextTokens: context,
  availability: state,
  recommended: recommended,
  latencyMs: latency,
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
  ModelNeed need = const ModelNeed(),
  OwnedDevice? preferred,
  OwnedDevice? selected,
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
                  need: need,
                  localName: '通用 0.5B',
                  selected: selected,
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
  test('same outbound policy as Rust on raw and quoted selections', () {
    final samples = jsonDecode(
      File('../../config/personal-text-privacy.json').readAsStringSync(),
    ) as Map;
    for (final category in ['local', 'ordinary']) {
      for (final input in (samples[category] as List).cast<String>()) {
        for (final value in [
          input,
          jsonEncode([input]),
        ]) {
          expect(
            ModelNeed.requiresLocal(value),
            category == 'local',
            reason: value,
          );
        }
      }
    }
    expect(ModelNeed.marked('提示 ${ModelNeed.localMarker}临时笔记'), isTrue);
    expect(ModelNeed.localHeader('  【仅本机】原文'), isTrue);
    expect(ModelNeed.localHeader('引用 [仅本机]'), isFalse);
  });
  test(
    'a composer binds the reviewed route, not the last adaptive transport',
    () {
      final pin = 'a' * 64;
      final rebound = 'b' * 64;
      const relay = 'https://relay.example.invalid';
      NetworkLink link({
        String? observed,
        bool direct = false,
        String state = 'active',
      }) => NetworkLink(
        peer: 'gpu',
        requestId: 'registration',
        caller: 'owner',
        state: state,
        directActive: direct,
        directNode: direct ? '10.1.2.3' : null,
        adaptiveNode: direct ? null : '10.1.2.3',
        relay: relay,
        observedPath: observed,
        reviewDigest: pin,
      );
      OwnedReview preview(String? digest, String label) => OwnedReview(
        reviewId: 'request',
        digest: 'payload',
        device: 'gpu-host',
        peer: 'gpu',
        modelSha256: LocalWeights.nine,
        backend: 'nvidia-llama.cpp',
        endpoint: 'https://192.168.1.21:43138',
        expiresUnix: '4000000000',
        networkReview: digest,
        pathLabel: label,
      );
      const label = '自动直连或指定中继 · $relay';
      final selected = OwnedPath.fromOption(
        paired(
          'gpu',
          digest: LocalWeights.nine,
          pathLabel: label,
          networkReview: pin,
        ),
      )!;
      final send = preview(pin, label);
      expect(selected.accepts(send), isTrue);
      for (final observed in ['relay', 'direct']) {
        expect(
          OwnedPath.fromLink('gpu', link(observed: observed))!.accepts(send),
          isTrue,
        );
      }
      expect(send.destination, contains(relay));
      expect(
        OwnedPath.fromLink('gpu', link(direct: true))!.label,
        '私网直连 · 10.1.2.3',
      );
      expect(OwnedPath.fromLink('other', link()), isNull);
      expect(OwnedPath.fromLink('gpu', link(state: 'revoking')), isNull);
      expect(OwnedPath.fromLink('gpu', null)!.accepts(send), isFalse);
      expect(selected.accepts(preview(null, '局域网')), isFalse);
      expect(selected.accepts(preview(rebound, label)), isFalse);
      expect(selected.accepts(preview(pin, '私网直连 · 10.1.2.3')), isFalse);
    },
  );

  ModelNeed forText(String text, {bool history = false}) => ModelNeed.fromTurn(
    text,
    [const StudioTurn(question: '[仅本机] 这段不外发', answer: 'ok')],
    StudioContext(
      ordinals: Uint32List.fromList(history ? [1] : []),
      protocol: 'chat_completions',
      outputLimit: 256,
    ),
    100,
    true,
  );
  test('local-only markers survive chat labels and pasted excerpts without hiding ordinary text', () {
    for (final value in [
      '用户：[仅本机] 草稿',
      'quoted "[Local-Only] draft"',
      '请复核\nAuthorization: Bearer sample',
      '密码：示例',
    ]) {
      expect(forText(value).localOnly, isTrue);
    }
    expect(forText('普通问题').localOnly, isFalse);
    expect(forText('普通问题', history: true).localOnly, isTrue);
  });
  test(
    'routing accounts for the user pin, task, load, context and latency',
    () {
      final gpu = paired(
        'gpu',
        digest: LocalWeights.nine,
        backend: 'nvidia-llama.cpp',
        freeMib: 11500,
      );
      final limited = paired(
        'small-gpu',
        digest: LocalWeights.nine,
        freeMib: 4096,
      );
      final short = paired('short', context: 256);
      const coder = StudioModelOption(
        localModelId: 'code',
        modelSha256: LocalWeights.coder,
        contextTokens: 4096,
        availability: 'idle',
        recommended: false,
      );
      final items = [short, limited, local, gpu];
      final normal = forText('你好');
      expect(normal.suggest(items, RoutePreference.task, null), local);
      expect(normal.suggest(items, RoutePreference.task, gpu.device), gpu);
      expect(normal.suggest(items, RoutePreference.quality, null), gpu);
      expect(forText('分析系统架构').suggest(items, RoutePreference.task, null), gpu);
      expect(
        forText('分析系统架构').suggest(items, RoutePreference.local, null),
        local,
      );
      expect(
        forText('修复单元测试').suggest([gpu, coder], RoutePreference.task, null),
        coder,
      );
      expect(
        normal.suggest([short, limited], RoutePreference.quality, null),
        isNull,
      );
      final fast = paired('fast', latency: 2);
      expect(normal.suggest([gpu, fast], RoutePreference.latency, null), fast);
      for (final need in [
        forText('密码：测试内容'),
        forText('answer', history: true),
        forText('[local-only] code'),
      ]) {
        expect(need.suggest(items, RoutePreference.quality, gpu.device), local);
        expect(need.suggest([gpu], RoutePreference.task, gpu.device), isNull);
      }
    },
  );
  testWidgets(
    'local-only drafts do not probe other devices or offer paid routes',
    (t) async {
      final reads = <bool>[];
      await open(
        t,
        (include) async {
          reads.add(include);
          return [local, paired('unexpected')];
        },
        (_) {},
        need: forText('[仅本机] 草稿'),
      );
      expect(reads, [false]);
      expect(key('studio-owned-scope'), findsNothing);
      expect(key('studio-public-models'), findsNothing);
      expect(key('model-center'), findsNothing);
      expect(find.textContaining('其他设备'), findsNothing);
      expect(key('studio-local-model'), findsOneWidget);
    },
  );

  testWidgets(
    'an offline selected device stays selected without a paid fallback',
    (t) async {
      final gpu = paired('original', state: 'unreachable');
      final choices = <Object?>[];
      await open(
        t,
        (owned) async => [local, if (owned) gpu],
        choices.add,
        selected: gpu.device,
      );
      expect(key('studio-current-unavailable'), findsOneWidget);
      expect(find.textContaining('仍保留原选择'), findsOneWidget);
      expect(find.textContaining('仅用沙盒余额'), findsOneWidget);
      expect(find.textContaining('不带入会话历史'), findsOneWidget);
      await t.tap(find.byTooltip('刷新可用性'));
      await t.pumpAndSettle();
      expect(choices, isEmpty);
      await t.tap(find.byTooltip('关闭'));
      await t.pumpAndSettle();
      expect(choices, [null]);
    },
  );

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
  test('directory selection fails closed for incomplete routes, mismatched backends and short contexts', () {
    const need = ModelNeed(bytes: 200, output: 256);
    final badRoute = paired(
      'relay',
      pathLabel: '指定中继',
      networkReview: 'missing',
    );
    final wrongBackend = paired(
      'cpu',
      digest: LocalWeights.nine,
      freeMib: 16000,
    );
    final short = paired('short', context: 512);
    expect(isOwnedNine(wrongBackend.device), isFalse);
    for (final item in [badRoute, wrongBackend, short]) {
      expect(need.restriction(item), isNotNull);
      expect(need.suggest([item], RoutePreference.task, item.device), isNull);
    }
  });

  testWidgets(
    'blocked project preference stays visible without allowing selection or silent fallback',
    (t) async {
      final low = paired(
        'gpu',
        digest: LocalWeights.nine,
        backend: 'nvidia-llama.cpp',
        freeMib: 10499,
      );
      Object? selected;
      await open(
        t,
        (_) async => [local, low],
        (v) => selected = v,
        preferred: low.device,
      );
      expect(key('studio-preferred-skipped'), findsOneWidget);
      final row = key('studio-device-gpu-${LocalWeights.nine}');
      expect(t.widget<ListTile>(row).enabled, isFalse);
      expect(t.widget<ListTile>(row).onTap, isNull);
      expect(t.widget<ListTile>(key('studio-recommend')).enabled, isTrue);
      expect(selected, isNull);
      await t.tap(key('studio-recommend'));
      await t.pumpAndSettle();
      expect(selected, local);
    },
  );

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
