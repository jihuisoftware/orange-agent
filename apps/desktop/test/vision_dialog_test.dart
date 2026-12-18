import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Uint16List;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/vision_dialog.dart';
import 'package:orange_desktop/local_image_text.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/src/rust/api/personal_media.dart';
import 'package:orange_desktop/src/rust/api/vision.dart';

class VisionApi implements RustLibApi {
  final image = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKElEQVR4nO3NsQ0AAAzCMP5/un0CNkuZ41wybXsHAAAAAAAAAAAAxR4yw/wuPL6QkAAAAABJRU5ErkJggg==',
  );
  final output = Completer<VisionReply>();
  bool installed = true, changed = false;
  int sent = 0, canceled = 0;
  AttachmentPreview get info => AttachmentPreview(
    bytes: image.length,
    mediaType: 'image/png',
    sha256: '12' * 32,
    width: 32,
    height: 32,
    rate: 0,
    channels: 0,
    durationMs: 0,
    peaks: Uint16List(0),
    characters: 0,
  );
  @override
  Future<List<VisionAsset>> crateApiVisionVisionAssets({
    required String handle,
  }) async => [
    for (final k in ['model', 'projector'])
      VisionAsset(
        kind: k,
        filename: '$k.gguf',
        bytes: 424000000,
        sha256: '12' * 32,
        state: installed ? 'verified' : 'absent',
      ),
  ];
  @override
  Future<AttachmentPreview> crateApiPersonalMediaInspectLocalMedia({
    required String fileType,
    required List<int> content,
  }) async {
    expect(fileType, 'png');
    expect(content, image);
    return info;
  }

  @override
  Future<VisionPreview> crateApiVisionReviewVision({
    required String handle,
    required List<int> bytes,
    required String question,
  }) async => VisionPreview(
    ticket: 'one',
    image: info,
    question: changed ? 'another' : question,
    digest: 'review',
  );
  @override
  Future<void> crateApiVisionCancelVision({
    required String handle,
    required String ticket,
  }) async {
    expect(ticket, 'one');
    canceled++;
  }

  @override
  Future<VisionReply> crateApiVisionAnswerVision({
    required String handle,
    required String ticket,
    required String digest,
    required List<int> bytes,
    required String question,
  }) async {
    expect(bytes, image);
    expect(digest, 'review');
    expect(question, 'Color?');
    sent++;
    return output.future;
  }

  void finish({bool foreign = false}) => output.complete(
    VisionReply(
      text: 'Red.',
      inputTokens: 150,
      outputTokens: 2,
      imageSha256: foreign ? 'ff' * 32 : info.sha256,
    ),
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Finder key(String label) => find.byKey(ValueKey('vision-$label'));
  Future<void> tap(WidgetTester t, String name) async {
    final f = key(name);
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await t.pump();
    await t.pump(const Duration(milliseconds: 60));
  }

  Future<VisionApi> setup(
    WidgetTester t, {
    bool ready = true,
    bool mac = false,
  }) async {
    final api = VisionApi()..installed = ready;
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    const channel = MethodChannel('orange_agent/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'selectVisionSnapshot');
      expect(call.arguments, ['png', 'jpg', 'jpeg']);
      return {'extension': 'png', 'content': api.image};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        theme: mac ? ThemeData(platform: TargetPlatform.macOS) : null,
        home: const Scaffold(body: VisionDialog(handle: 'owner')),
      ),
    );
    await t.pumpAndSettle();
    if (ready) {
      await tap(t, 'pick');
      await t.enterText(key('question'), 'Color?');
      await t.pump();
    }
    return api;
  }

  for (final mode in [
    'read',
    'empty',
    'digest',
    'id',
    'oversize',
    'native-error',
    'cancel',
    'inactive',
    'timeout',
  ]) {
    testWidgets('text extraction without model assets: $mode', (t) async {
      final api = await setup(t, ready: false, mac: true);
      final calls = <String>[];
      final result = Completer<Map<String, Object>>();
      String? id;
      const channel = MethodChannel('orange_agent/image_text');
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        final input = call.arguments as Map;
        if (call.method == 'cancel') {
          expect(input, {'id': id});
          return true;
        }
        expect(call.method, 'recognize');
        expect(input.keys, unorderedEquals(['id', 'content', 'sha256']));
        expect(input['content'], api.image);
        expect(input['sha256'], api.info.sha256);
        id = input['id'] as String;
        if (mode == 'native-error') {
          throw PlatformException(code: 'OCR_UNAVAILABLE', message: 'private');
        }
        return result.future;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tap(t, 'text-mode');
      await t.pumpAndSettle();
      await tap(t, 'pick');
      await t.pumpAndSettle();
      expect(key('question'), findsNothing);
      expect(calls, isEmpty);
      await tap(t, 'extract');
      expect(calls, ['recognize']);
      if (mode == 'cancel') await tap(t, 'cancel');
      if (mode == 'inactive') {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      if (mode == 'timeout') {
        await t.pump(const Duration(seconds: 8));
        await t.pump();
        expect(find.textContaining('首次识别可能需要几十秒'), findsOneWidget);
        await t.pump(const Duration(seconds: 83));
      }
      if (['inactive', 'timeout', 'cancel'].contains(mode)) {
        expect(calls, ['recognize', 'cancel']);
      }
      result.complete({
        'id': mode == 'id' ? 'stale' : id!,
        'sha256': mode == 'digest' ? '00' * 32 : api.info.sha256,
        'lines': switch (mode) {
          'empty' => <String>[],
          'oversize' => ['橙' * 12000],
          _ => ['private', '个人工作台'],
        },
        'regions': mode == 'empty'
            ? []
            : [
                [0, .1, .8, .2, .9],
                [.2, .5, 1, .9, .6],
              ],
      });
      await t.pumpAndSettle();
      if (mode == 'read') {
        expect(
          t.widget<SelectableText>(key('extracted')).data,
          'private\n个人工作台',
        );
        expect(find.textContaining('1 行置信度较低'), findsOneWidget);
        await t.pump(const Duration(minutes: 5));
        await t.pumpAndSettle();
        expect(key('extract'), findsNothing);
      }
      if (mode == 'empty') {
        expect(find.textContaining('未识别到文字'), findsOneWidget);
      }
      if ([
        'id',
        'digest',
        'oversize',
        'native-error',
        'timeout',
      ].contains(mode)) {
        expect(key('note'), findsOneWidget);
      }
      expect(find.textContaining('private'), findsNothing);
      expect(key('extracted'), findsNothing);
      expect(api.sent, 0);
    });
  }

  test('line comparison preserves amounts, boundaries, case and ordering', () {
    final sample = ImageText([
      for (final line in ['首行', 'Invoice 123.05', 'Tax 5%', '合计 6 000 元'])
        (
          text: line,
          bounds: const Rect.fromLTRB(.1, .1, .9, .2),
          uncertain: false,
        ),
    ]);
    expect(sample.match(' Invoice 123.05\n Tax 5% '), (first: 1, last: 2));
    expect(sample.match('合计 6 000 元'), (first: 3, last: 3));
    for (final s in [
      '',
      'Invoice 123',
      '123.05',
      'invoice 123.05',
      'Invoice 12305',
      'Invoice -123.05',
      'Tax 5',
      '合计 6000 元',
      '首行 Tax 5%',
      'Tax 5% Invoice 123.05',
    ]) {
      expect(sample.match(s), isNull, reason: s);
    }
  });

  testWidgets('switching to extraction revokes the reviewed question first', (
    t,
  ) async {
    final a = await setup(t, mac: true);
    await tap(t, 'preview');
    expect(key('send'), findsOneWidget);
    await tap(t, 'use-text');
    await t.pumpAndSettle();
    expect(key('send'), findsNothing);
    expect(key('extract'), findsOneWidget);
    expect(key('extracted'), findsNothing);
    expect(find.text('Color?'), findsNothing);
    expect(a.canceled, 1);
    expect(a.sent, 0);
    await t.pump(const Duration(minutes: 2));
    expect(key('extract'), findsOneWidget);
    await tap(t, 'clear');
  });

  testWidgets('narrow comparison keeps a visible way to clear both outputs', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final a = await setup(t, mac: true);
    const channel = MethodChannel('orange_agent/image_text');
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'recognize');
      return {
        'id': (call.arguments as Map)['id'],
        'sha256': a.info.sha256,
        'lines': ['样例 48217'],
        'regions': [
          [.2, .3, .7, .4, .4],
        ],
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tap(t, 'preview');
    await tap(t, 'send');
    a.finish();
    await t.pumpAndSettle();
    await tap(t, 'compare');
    await t.pumpAndSettle();
    expect(key('difference'), findsOneWidget);
    expect(key('line-0'), findsOneWidget);
    expect(t.takeException(), isNull);
    await tap(t, 'clear');
    expect(key('extracted'), findsNothing);
    expect(key('answer'), findsNothing);
    expect(a.sent, 1);
  });

  for (final mode in [
    'different',
    'same',
    'expired',
    'cancel',
    'switch',
    'hidden',
    'invalid-digest',
    'empty',
    'nan',
    'extra',
    'inverted',
    'outside',
    'wrong-id',
    'failure',
  ]) {
    testWidgets('check only the approved answer snapshot $mode', (t) async {
      final a = await setup(t, mac: true);
      const channel = MethodChannel('orange_agent/image_text');
      final messenger = t.binding.defaultBinaryMessenger;
      final reading = Completer<Map<String, Object>>();
      final calls = <String>[];
      String? id;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        final fields = call.arguments as Map;
        if (call.method == 'cancel') {
          expect(fields, {'id': id});
          return true;
        }
        expect(fields.keys, unorderedEquals(['id', 'content', 'sha256']));
        expect(fields['content'], a.image);
        expect(fields['sha256'], a.info.sha256);
        id = fields['id'] as String;
        if (mode == 'failure') {
          throw PlatformException(code: 'OCR_BUSY', message: 'private source');
        }
        return reading.future;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tap(t, 'preview');
      await tap(t, 'send');
      a.finish();
      await t.pumpAndSettle();
      expect(a.sent, 1);
      expect(calls, isEmpty);
      expect(t.widget<SelectableText>(key('answer')).data, 'Red.');
      expect(find.textContaining('可能误读'), findsOneWidget);
      await t.pump(const Duration(minutes: 4, seconds: 50));
      await tap(t, 'compare');
      expect(calls, ['recognize']);
      expect(
        key('ask-again'),
        mode == 'failure' ? findsOneWidget : findsNothing,
      );
      if (mode == 'cancel') await tap(t, 'cancel');
      if (mode == 'expired') await t.pump(const Duration(seconds: 11));
      if (mode == 'hidden') {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      if (mode == 'switch') {
        await t.pumpWidget(
          MaterialApp(
            theme: ThemeData(platform: TargetPlatform.macOS),
            home: const Scaffold(body: VisionDialog(handle: 'replacement')),
          ),
        );
        await t.pump();
      }
      reading.complete({
        'id': mode == 'wrong-id' ? 'stale' : id!,
        'sha256': mode == 'invalid-digest' ? 'ff' * 32 : a.info.sha256,
        'lines': mode == 'empty'
            ? <String>[]
            : ['private source', mode == 'same' ? 'Red.' : 'Read.'],
        'regions': mode == 'empty'
            ? []
            : [
                [.1, .1, .9, .2, .9],
                switch (mode) {
                  'nan' => [.2, .3, .7, .4, double.nan],
                  'inverted' => [.6, .3, .1, .4, .9],
                  'outside' => [.1, .3, 1.1, .4, .9],
                  _ => [.2, .3, .7, .4, .65],
                },
                if (mode == 'extra') [.1, .2, .4, .3, .9],
              ],
      });
      await t.pumpAndSettle();
      expect(a.sent, 1);
      if (['expired', 'cancel', 'switch', 'hidden'].contains(mode)) {
        expect(calls, ['recognize', 'cancel']);
        expect(key('answer'), findsNothing);
        expect(key('extracted'), findsNothing);
        expect(find.text('private source'), findsNothing);
        return;
      }
      expect(t.widget<SelectableText>(key('answer')).data, 'Red.');
      if (mode == 'different' || mode == 'same') {
        final same = mode == 'same';
        expect(key(same ? 'overlap' : 'difference'), findsOneWidget);
        expect(key(same ? 'difference' : 'overlap'), findsNothing);
        expect(key('compare'), findsNothing);
        expect(key('extracted'), findsOneWidget);
        expect(key(same ? 'line-1' : 'line-0'), findsOneWidget);
        await tap(t, same ? 'line-prev' : 'line-next');
        expect(key(same ? 'line-0' : 'line-1'), findsOneWidget);
        if (!same) {
          expect(t.widget<Text>(key('line-position')).data, contains('置信度较低'));
          await tap(t, 'ask-again');
          expect(key('question'), findsOneWidget);
          expect(key('answer'), findsNothing);
          expect(key('extracted'), findsNothing);
          expect(find.text('private source'), findsNothing);
          expect(calls, ['recognize']);
          return;
        }
      } else {
        expect(key('extracted'), findsNothing);
        expect(key('overlap'), findsNothing);
        expect(key('difference'), findsNothing);
        expect(find.textContaining('private source'), findsNothing);
        if (mode == 'empty') {
          expect(find.textContaining('无法核对模型回答'), findsOneWidget);
        } else {
          expect(key('note'), findsOneWidget);
        }
      }
      await t.pump(const Duration(seconds: 11));
      expect(key('answer'), findsNothing);
      expect(key('extracted'), findsNothing);
      expect(key('line-image'), findsNothing);
      expect(calls, ['recognize']);
    });
  }

  testWidgets('both assets are required and download is opt-in', (t) async {
    final a = await setup(t, ready: false);
    expect(key('pick'), findsNothing);
    expect(key('import-projector'), findsOneWidget);
    final button = find.text('从 ModelScope 下载').first;
    await t.ensureVisible(button);
    await t.pumpAndSettle();
    await t.tap(button);
    await t.pumpAndSettle();
    expect(find.text('确认下载'), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(a.sent, 0);
  });
  testWidgets(
    'question is measured as UTF-8; preview expires without sending',
    (t) async {
      final a = await setup(t);
      await t.enterText(key('question'), '橙' * 171);
      await t.pump();
      expect(t.widget<FilledButton>(key('preview')).onPressed, isNull);
      await t.enterText(key('question'), 'Color?');
      await t.pump();
      await tap(t, 'preview');
      expect(a.sent, 0);
      await t.pump(const Duration(minutes: 2));
      expect(key('send'), findsNothing);
      expect(a.canceled, 1);
    },
  );
  testWidgets('a changed preview cannot be approved', (t) async {
    final a = await setup(t);
    a.changed = true;
    await tap(t, 'preview');
    expect(a.canceled, 1);
    expect(key('send'), findsNothing);
    expect(a.sent, 0);
  });
  for (final mode in [
    'close',
    'cancel',
    'hide',
    'foreign',
    'clear',
    'success',
  ]) {
    testWidgets('image output isolation $mode', (t) async {
      final a = await setup(t);
      await tap(t, 'preview');
      expect(a.sent, 0);
      if (mode == 'clear') {
        await tap(t, 'clear');
        expect(a.canceled, 1);
        expect(a.sent, 0);
        return;
      }
      await tap(t, 'send');
      expect(a.sent, 1);
      if (mode == 'cancel') await tap(t, 'cancel');
      if (mode == 'close') await t.pumpWidget(const SizedBox());
      if (mode == 'hide') {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pump();
      }
      a.finish(foreign: mode == 'foreign');
      await t.pumpAndSettle();
      if (mode == 'success') {
        expect(key('answer'), findsOneWidget);
        await t.pump(const Duration(minutes: 5));
      } else if (mode != 'foreign') {
        expect(a.canceled, 1);
      }
      expect(key('answer'), findsNothing);
      expect(find.text('Red.'), findsNothing);
    });
  }
}
