import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Uint16List;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/vision_dialog.dart';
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
        'uncertain': mode == 'empty' ? 0 : 1,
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
