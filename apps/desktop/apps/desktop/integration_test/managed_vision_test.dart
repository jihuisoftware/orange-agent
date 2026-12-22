import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/vision.dart';

import 'package:orange_desktop/vision_dialog.dart';
import 'package:orange_desktop/image_text_panel.dart';
import 'package:orange_desktop/weight_cache_dialog.dart';
import 'package:orange_desktop/src/rust/api/resources.dart';

import 'owned_model_fixture.dart';
import 'reopen_host.dart';

Future<void> readExcerpt(WidgetTester t, String handle, Uint8List bytes) async {
  const platform = MethodChannel('orange_agent/platform');
  final messenger = t.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(platform, (call) async {
    if (call.method != 'selectVisionSnapshot') {
      throw StateError('unexpected file access');
    }
    return {'extension': 'png', 'content': bytes};
  });
  Finder key(String name) => find.byKey(ValueKey('vision-$name'));
  Future<void> waitFor(String name) async {
    final deadline = DateTime.now().add(const Duration(seconds: 100));
    while (key(name).evaluate().isEmpty) {
      if (key('note').evaluate().isNotEmpty) {
        fail(t.widget<Text>(key('note')).data ?? 'OCR failed');
      }
      if (DateTime.now().isAfter(deadline)) fail('missing text step $name');
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.ensureVisible(key(name));
    await t.pumpAndSettle();
  }

  Future<void> tap(String name) async {
    await waitFor(name);
    await t.tap(key(name));
    await t.pump();
  }

  try {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: VisionDialog(handle: handle)),
      ),
    );
    await waitFor('import-model');
    await tap('text-mode');
    await tap('pick');
    await waitFor('extract');
    expect(key('extracted'), findsNothing);
    expect(key('question'), findsNothing);
    final watch = Stopwatch()..start();
    await tap('extract');
    await waitFor('extracted');
    watch.stop();
    debugPrint('OCR_WINDOW elapsed_ms=${watch.elapsedMilliseconds}');
    final contents = t.widget<SelectableText>(key('extracted')).data!;
    expect(
      contents.toLowerCase().replaceAll(RegExp(r'\s+'), ' '),
      contains('a powdery surface is closely explored'),
    );
    await tap('clear');
    expect(key('extracted'), findsNothing);
    expect(key('extract'), findsNothing);
  } finally {
    messenger.setMockMethodCallHandler(platform, null);
    await t.pumpWidget(const SizedBox());
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());
  testWidgets('real packaged vision on private socket and no transcript', (
    t,
  ) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold()));
    const channel = MethodChannel('orange_agent/platform');
    final env = (await channel.invokeMapMethod<String, dynamic>(
      'modelServiceEnvironment',
    ))!;
    final dir = env['contentsDirectory'] as String;
    final root = await managedFixtureState();
    final ipc = await Directory.systemTemp.createTemp('ov');
    String? handle;
    Object? primary;
    try {
      final h = (await reopenHost(root.path)).handle;
      handle = h;
      await configureModelService(
        handle: h,
        contentsDirectory: dir,
        ipcDirectory: ipc.path,
        osVersion: env['osVersion'] as String,
      );
      final path =
          '$dir/Frameworks/App.framework/Resources/flutter_assets/assets/vision';
      final assets = await visionAssets(handle: h);
      expect(assets.map((v) => v.state), ['absent', 'absent']);
      // Only the file dialog is substituted. The channel to macOS Vision is live.
      await readExcerpt(t, h, File('$path/excerpt.png').readAsBytesSync());
      expect((await visionAssets(handle: h)).map((v) => v.state), [
        'absent',
        'absent',
      ]);
      expect(ipc.listSync().where((e) => e.path.endsWith('.sock')), isEmpty);
      debugPrint(
        'OCR_UI picker=fixture native=true excerptExact=true assets=0 cleared=true',
      );
      for (final a in assets) {
        final op = 'fixture-${a.kind}';
        try {
          await importVisionAsset(
            handle: h,
            operationId: op,
            kind: a.kind,
            selectedFile: File('$path/${a.kind}.gguf')
                .resolveSymbolicLinksSync(),
          );
        } finally {
          await closeModelImport(handle: h, operationId: op);
        }
      }
      expect((await visionAssets(handle: h)).map((v) => v.state), [
        'verified',
        'verified',
      ]);
      debugPrint('VISION_IMPORT verified=2');
      const question =
          'What is the main color in this image? Answer with one color word.';
      Uint8List color(String name) => File('$path/$name.png').readAsBytesSync();
      Future<VisionPreview> prepare(String name) =>
          reviewVision(handle: h, bytes: color(name), question: question);
      Future<VisionReply> send(VisionPreview item, String name) => answerVision(
        handle: h,
        ticket: item.ticket,
        digest: item.digest,
        bytes: color(name),
        question: question,
      );
      Matcher denied(String code) =>
          throwsA(isA<BridgeError>().having((e) => e.code, 'code', code));
      final changed = await prepare('red');
      await expectLater(send(changed, 'blue'), denied('VISION_STALE'));
      await expectLater(send(changed, 'red'), denied('VISION_STALE'));
      final withdrawn = await prepare('red');
      await cancelVision(handle: h, ticket: withdrawn.ticket);
      await expectLater(send(withdrawn, 'red'), denied('VISION_STALE'));
      debugPrint(
        'VISION_BIND changedDenied=true withdrawn=true replayDenied=true',
      );
      for (final name in ['red', 'blue', 'green']) {
        final p = await prepare(name);
        final answer = await send(p, name);
        expect(
          answer.text.toLowerCase().replaceAll(RegExp(r'[^a-z]'), ''),
          name,
        );
        expect(answer.imageSha256, p.image.sha256);
        expect(answer.inputTokens, greaterThan(1));
        expect(answer.outputTokens, greaterThan(0));
        expect(ipc.listSync().where((e) => e.path.endsWith('.sock')), isEmpty);
        await expectLater(send(p, name), denied('VISION_STALE'));
        debugPrint(
          'VISION_IMAGE $name input=${answer.inputTokens} output=${answer.outputTokens} reaped=true',
        );
      }
      Future<String> readImage(String name, String input) async {
        final p = await reviewVision(
          handle: h,
          bytes: color(name),
          question: input,
        );
        final reply = await answerVision(
          handle: h,
          ticket: p.ticket,
          digest: p.digest,
          bytes: color(name),
          question: input,
        );
        expect(reply.imageSha256, p.image.sha256);
        return reply.text
            .toLowerCase()
            .replaceAll(RegExp('[^a-z]+'), ' ')
            .trim();
      }

      final page = await readImage(
        'page',
        'What is the name of this newspaper? Answer only with the name.',
      );
      expect(page, contains('new york times'));
      final small = await readImage(
        'excerpt',
        'What is the title printed in large letters at the top?',
      );
      final exact = small.contains('a powdery surface is closely explored');
      debugPrint('VISION_SAMPLE newspaper=true excerptExact=$exact');

      Future<WeightRemoval> removal() =>
          reviewWeightRemoval(handle: h, kind: 'projector', temporary: false);
      Future<String> apply(WeightRemoval p) =>
          confirmWeightRemoval(handle: h, ticket: p.ticket, digest: p.digest);
      final beforeRun = await removal();
      final stop = await prepare('green');
      final run = expectLater(send(stop, 'green'), denied('VISION_CANCELLED'));
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!ipc.listSync().any((e) => e.path.endsWith('.sock'))) {
        if (DateTime.now().isAfter(deadline)) fail('no active socket');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await expectLater(apply(beforeRun), denied('MODEL_CACHE_BUSY'));
      await expectLater(removal(), denied('MODEL_CACHE_BUSY'));
      await cancelVision(handle: h, ticket: stop.ticket);
      await run;
      await expectLater(apply(beforeRun), denied('WEIGHT_REVIEW_CHANGED'));
      expect(File('${ipc.path}/vision-child-v1.lock').lengthSync(), 0);
      expect(File('${ipc.path}/vision-owner-v1.json').existsSync(), isFalse);
      debugPrint(
        'VISION_BUSY cleanupRejected=true approvalConsumed=true lockCleared=true',
      );
      expect(ipc.listSync().where((e) => e.path.endsWith('.sock')), isEmpty);
      // Only the OS file chooser is replaced. The snapshot came from the production
      // native reader. The UI, FRB, cache, sandboxed backend and cleanup are real.
      var selected = 'page';
      var picks = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'selectVisionSnapshot') {
          throw StateError('unexpected platform operation');
        }
        picks++;
        return {'extension': 'png', 'content': color(selected)};
      });
      try {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(body: VisionDialog(handle: h)),
          ),
        );
        Finder key(String name) => find.byKey(ValueKey('vision-$name'));
        Future<void> view(String name) async {
          final limit = DateTime.now().add(const Duration(seconds: 100));
          while (key(name).evaluate().isEmpty) {
            if (key('note').evaluate().isNotEmpty) {
              fail(t.widget<Text>(key('note')).data ?? 'vision failure');
            }
            if (DateTime.now().isAfter(limit)) {
              fail('missing vision step $name');
            }
            await t.pump(const Duration(milliseconds: 60));
          }
          await t.ensureVisible(key(name));
          await t.pumpAndSettle();
        }

        Future<void> tap(String name) async {
          await view(name);
          await t.tap(key(name));
          await t.pump();
        }

        await tap('pick');
        await view('question');
        await t.enterText(
          key('question'),
          'Read the large headline. Answer in six words or less.',
        );
        await t.pump();
        await tap('preview');
        await view('send');
        expect(ipc.listSync().where((e) => e.path.endsWith('.sock')), isEmpty);
        await tap('send');
        await view('answer');
        final headline = t
            .widget<SelectableText>(key('answer'))
            .data!
            .toLowerCase()
            .trim();
        expect(headline, contains('men walk on moon'));
        await tap('clear');
        expect(key('answer'), findsNothing);
        expect(key('question'), findsNothing);
        debugPrint(
          'VISION_UI picker=fixture previewInert=true headline=true cleared=true',
        );

        // Reproduce the small-print case through the user-facing dialog.
        // Keep the model answer and the independently approved OCR separate.
        selected = 'excerpt';
        await tap('pick');
        await view('question');
        await t.enterText(
          key('question'),
          'What is the title printed in large letters at the top?',
        );
        await t.pump();
        await tap('preview');
        expect(key('extracted'), findsNothing);
        await tap('send');
        await view('answer');
        final rawAnswer = t.widget<SelectableText>(key('answer')).data!;
        expect(rawAnswer.trim(), isNotEmpty);
        expect(key('extracted'), findsNothing);
        expect(key('line-image'), findsNothing);
        await tap('compare');
        await view('line-image');
        final recognized = t.widget<SelectableText>(key('extracted')).data!;
        expect(
          recognized.toLowerCase().replaceAll(RegExp(r'\s+'), ' '),
          contains('a powdery surface is closely explored'),
        );
        final normalized = rawAnswer.trim().replaceAll(RegExp(r'\s+'), ' ');
        final matches = recognized.split('\n');
        final same = [
          for (var i = 0; i < matches.length; i++)
            for (var j = i; j < matches.length; j++)
              matches
                  .sublist(i, j + 1)
                  .join(' ')
                  .trim()
                  .replaceAll(RegExp(r'\s+'), ' '),
        ].contains(normalized);
        expect(key(same ? 'overlap' : 'difference'), findsOneWidget);
        expect(key(same ? 'difference' : 'overlap'), findsNothing);
        expect(t.widget<SelectableText>(key('answer')).data, rawAnswer);
        expect(key('compare'), findsNothing);
        expect(picks, 2);
        await tap('line-zoom');
        expect(find.text('放大此行'), findsOneWidget);
        await tap('clear');
        expect(key('answer'), findsNothing);
        expect(key('extracted'), findsNothing);
        expect(key('line-image'), findsNothing);
        debugPrint(
          'VISION_COMPARE originalRetained=true ocrExact=true lines=true cleared=true fullLineMatch=$same',
        );

        // Switch away from an approved preview before any model invocation.
        selected = 'bilingual';
        await tap('pick');
        await view('question');
        await t.enterText(key('question'), '逐字读取两行和编号');
        await t.pump();
        await tap('preview');
        await tap('use-text');
        expect(key('send'), findsNothing);
        expect(key('extracted'), findsNothing);
        expect(find.text('逐字读取两行和编号'), findsNothing);
        await tap('extract');
        await view('line-image');
        final panel = t.widget<ImageTextPanel>(find.byType(ImageTextPanel));
        expect(
          panel.result.text.replaceAll(RegExp(r'\s+'), ''),
          '个人工作台62459Orange48217',
        );
        expect(panel.result.lines.first.bounds.bottom, lessThan(.5));
        expect(panel.result.lines.last.bounds.top, greaterThan(.5));
        expect(key('line-0'), findsOneWidget);
        await tap('line-next');
        expect(key('line-1'), findsOneWidget);
        await tap('line-prev');
        expect(key('line-0'), findsOneWidget);
        expect(key('answer'), findsNothing);
        expect(ipc.listSync().where((e) => e.path.endsWith('.sock')), isEmpty);
        expect(picks, 3);
        await tap('clear');
        expect(key('extracted'), findsNothing);
        expect(key('line-image'), findsNothing);
        debugPrint(
          'VISION_TEXT switched=true bilingual=true noModel=true cleared=true',
        );
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        await t.pumpWidget(const SizedBox());
      }
      final cache = await weightCacheItems(handle: h);
      expect(cache, hasLength(4));
      expect(
        cache.singleWhere((a) => a.kind == 'projector').installedBytes,
        '108783360',
      );
      final abandoned = await removal();
      await cancelWeightRemoval(handle: h, ticket: abandoned.ticket);
      await expectLater(apply(abandoned), denied('WEIGHT_REVIEW_CHANGED'));
      final stale = await prepare('red');
      int refreshed = 0;
      Future<void> tapCache(String id) async {
        final target = find.byKey(ValueKey(id));
        final limit = DateTime.now().add(const Duration(seconds: 10));
        while (target.evaluate().isEmpty) {
          if (DateTime.now().isAfter(limit)) {
            fail('missing $id');
          }
          await t.pump(const Duration(milliseconds: 60));
        }
        await t.ensureVisible(target);
        await t.pumpAndSettle();
        await t.tap(target);
        await t.pump();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WeightCacheDialog(
              handle: h,
              onChanged: () async {
                refreshed++;
              },
            ),
          ),
        ),
      );
      await tapCache('remove-projector');
      await tapCache('weight-keep');
      expect(refreshed, 0);
      await tapCache('remove-projector');
      await tapCache('weight-approve');
      await t.pumpAndSettle();
      expect(refreshed, 1);
      expect(find.byKey(const ValueKey('remove-projector')), findsNothing);
      expect(find.byKey(const ValueKey('remove-model')), findsOneWidget);
      expect(find.textContaining('已移除'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      expect((await visionAssets(handle: h)).map((a) => a.state), [
        'verified',
        'absent',
      ]);
      final original = File('$path/projector.gguf');
      expect(original.lengthSync(), 108783360);
      try {
        await importVisionAsset(
          handle: h,
          operationId: 'reinstall-projection',
          kind: 'projector',
          selectedFile: original.resolveSymbolicLinksSync(),
        );
      } finally {
        await closeModelImport(handle: h, operationId: 'reinstall-projection');
      }
      await expectLater(send(stale, 'red'), denied('VISION_STALE'));
      expect(
        (await send(await prepare('red'), 'red')).text.toLowerCase(),
        contains('red'),
      );
      debugPrint(
        'WEIGHT_NATIVE removed=108783360 retainedModel=true sourcePreserved=true staleDenied=true reimport=true',
      );
      for (final file
          in root
              .listSync(recursive: true, followLinks: false)
              .whereType<File>()) {
        if (file.path.endsWith('.gguf')) continue;
        final bytes = file.readAsBytesSync();
        final raw = String.fromCharCodes(bytes);
        for (final marker in [
          question,
          'Read the large headline',
          'men walk on moon',
          'What is the name of this newspaper',
          'title printed in large letters',
          'a powdery surface',
          'is closely explored',
          '62459',
          'Orange 48217',
          '逐字读取两行和编号',
        ]) {
          expect(raw.toLowerCase().contains(marker.toLowerCase()), isFalse);
        }
        expect(
          raw.contains(String.fromCharCodes(color('page').take(128))),
          isFalse,
        );
        for (final fixture in ['excerpt', 'bilingual']) {
          expect(
            raw.contains(String.fromCharCodes(color(fixture).take(128))),
            isFalse,
          );
        }
      }
      debugPrint(
        'VISION_NATIVE correct=3 canceled=true sockets=0 promptPersisted=false',
      );
    } catch (e) {
      primary = e;
      debugPrint('VISION_FAILED ${failureFacts(e)}');
      rethrow;
    } finally {
      await cleanupAfter(primary, () => confirmedCleanup(handle, [root, ipc]));
    }
  });
  if (const bool.fromEnvironment('ORANGE_VISION_LIVE_PROJECTOR')) {
    testWidgets(
      'live ModelScope projector transfer into empty application cache',
      (t) async {
        await t.pumpWidget(const MaterialApp(home: Scaffold()));
        final env = (await const MethodChannel('orange_agent/platform')
            .invokeMapMethod<String, dynamic>('modelServiceEnvironment'))!;
        final state = await managedFixtureState();
        final ipc = await Directory.systemTemp.createTemp('ov');
        String? handle;
        Object? primary;
        try {
          final h = (await reopenHost(state.path)).handle;
          handle = h;
          await configureModelService(
            handle: h,
            contentsDirectory: env['contentsDirectory'] as String,
            ipcDirectory: ipc.path,
            osVersion: env['osVersion'] as String,
          );
          expect((await visionAssets(handle: h)).map((v) => v.state), [
            'absent',
            'absent',
          ]);
          const op = 'native-vision-download';
          try {
            await downloadVisionAsset(
              handle: h,
              operationId: op,
              kind: 'projector',
              source: 'modelscope',
            );
          } finally {
            await closeModelDownload(handle: h, operationId: op);
          }
          expect((await visionAssets(handle: h)).map((v) => v.state), [
            'absent',
            'verified',
          ]);
          debugPrint(
            'VISION_DOWNLOAD source=modelscope projectorVerified=true modelDownloaded=false',
          );
        } catch (e) {
          primary = e;
          debugPrint('VISION_TRANSFER_FAILED ${failureFacts(e)}');
          rethrow;
        } finally {
          await cleanupAfter(
            primary,
            () => confirmedCleanup(handle, [state, ipc]),
          );
        }
      },
    );
  }
}
