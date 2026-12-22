import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/resources.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/weight_cache_dialog.dart';

class CacheApi implements RustLibApi {
  int reviews = 0, confirmed = 0, canceled = 0, refreshed = 0;
  bool partial = false, drift = false, held = false;
  String? ready = '108783360', start = '4096';
  Completer<void>? delay;
  @override
  Future<List<WeightCacheItem>> crateApiResourcesWeightCacheItems({
    required String handle,
  }) async => [
    WeightCacheItem(
      kind: 'projector',
      filename: 'vision.gguf',
      sha256: 'ab' * 32,
      installedBytes: ready,
      partialBytes: start,
    ),
    WeightCacheItem(
      kind: 'general',
      filename: 'text.gguf',
      sha256: 'cd' * 32,
      installedBytes: '420000000',
    ),
  ];
  @override
  Future<WeightRemoval> crateApiResourcesReviewWeightRemoval({
    required String handle,
    required String kind,
    required bool temporary,
  }) async {
    expect(kind, 'projector');
    reviews++;
    partial = temporary;
    if (delay != null) await delay!.future;
    return WeightRemoval(
      ticket: 'one',
      digest: 'f1',
      filename: 'vision.gguf',
      sha256: 'ab' * 32,
      temporary: temporary,
      bytes: drift ? '2' : (temporary ? start! : ready!),
      files: 1,
    );
  }

  @override
  Future<void> crateApiResourcesCancelWeightRemoval({
    required String handle,
    required String ticket,
  }) async {
    expect(ticket, 'one');
    canceled++;
  }

  @override
  Future<String> crateApiResourcesConfirmWeightRemoval({
    required String handle,
    required String ticket,
    required String digest,
  }) async {
    expect(ticket, 'one');
    expect(digest, 'f1');
    confirmed++;
    if (held) {
      throw const BridgeError(code: 'MODEL_CACHE_BUSY', correlationId: 'test');
    }
    final result = partial ? start! : ready!;
    if (partial) {
      start = null;
    } else {
      ready = null;
    }
    return result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Finder key(String id) => find.byKey(ValueKey(id));
  Future<CacheApi> start(WidgetTester t) async {
    final api = CacheApi();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeightCacheDialog(
            handle: 'local',
            onChanged: () async {
              api.refreshed++;
            },
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    return api;
  }

  Future<void> tap(WidgetTester t, String id) async {
    await t.ensureVisible(key(id));
    await t.pump();
    await t.tap(key(id));
    await t.pumpAndSettle();
  }

  for (final partial in [false, true]) {
    testWidgets('select only the confirmed target temporary=$partial', (
      t,
    ) async {
      final api = await start(t);
      await tap(t, partial ? 'partial-projector' : 'remove-projector');
      expect(api.confirmed, 0);
      expect(api.partial, partial);
      expect(
        find.textContaining(partial ? '4096 字节' : '108783360 字节'),
        findsOneWidget,
      );
      await tap(t, 'weight-approve');
      expect(api.refreshed, 1);
      expect(api.confirmed, 1);
      expect(
        key(partial ? 'partial-projector' : 'remove-projector'),
        findsNothing,
      );
      expect(
        key(partial ? 'remove-projector' : 'partial-projector'),
        findsOneWidget,
      );
      expect(key('remove-general'), findsOneWidget);
    });
  }
  for (final mode in [
    'close',
    'cancel',
    'expire',
    'changed',
    'background',
    'late',
    'busy',
  ]) {
    testWidgets('no false cache removal on $mode', (t) async {
      final api = await start(t);
      if (mode == 'late') api.delay = Completer<void>();
      api.drift = mode == 'changed';
      api.held = mode == 'busy';
      if (mode == 'late') {
        await t.tap(key('remove-projector'));
        await t.pump();
        await t.pumpWidget(const SizedBox());
        api.delay!.complete();
        await t.pump();
      } else {
        await tap(t, 'remove-projector');
        switch (mode) {
          case 'cancel':
            await tap(t, 'weight-keep');
          case 'close':
            await t.pumpWidget(const SizedBox());
          case 'expire':
            await t.pump(const Duration(seconds: 91));
          case 'background':
            t.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            await t.pump();
            t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          case 'busy':
            await tap(t, 'weight-approve');
          case 'changed':
            expect(find.textContaining('缓存发生变化'), findsOneWidget);
        }
      }
      await t.pumpAndSettle();
      expect(key('weight-approve'), findsNothing);
      expect(find.textContaining('已移除'), findsNothing);
      expect(api.ready, '108783360');
      expect(api.start, '4096');
      expect(api.canceled, mode == 'busy' ? 0 : 1);
      expect(api.confirmed, mode == 'busy' ? 1 : 0);
    });
  }
}
