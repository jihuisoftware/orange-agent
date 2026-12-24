import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/personal_identity.dart' show SharedTaskSource;
import 'package:orange_desktop/chat_reference.dart';
import 'package:orange_desktop/chat_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/gateway.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';

const device = OwnedDevice(
  modelSha256: 'model',
  device: 'fingerprint',
  peer: 'one',
  endpoint: 'https://192.168.1.2:43138',
  backend: 'nvidia-llama.cpp',
  state: 'ready',
);
OwnedTask previous({String phase = 'completed', String? answer = 'apple'}) =>
    OwnedTask(
      id: 'task',
      peer: 'one',
      approval: 'digest',
      phase: phase,
      result: answer,
      expiresUnix: '4102444800',
    );
OwnedReview review(String wire) => OwnedReview(
  reviewId: 'new',
  digest: 'proof',
  peer: 'one',
  device: device.device,
  endpoint: device.endpoint,
  backend: device.backend,
  modelSha256: 'model',
  expiresUnix: '4102444800',
  question: wire,
);

class Fixture extends ChatGateway {
  Fixture() : super('test');
  int sent = 0, lookups = 0, cancelled = 0;
  @override
  Future<OwnedReview> codexDevicePreview(
    OwnedDevice d,
    ChatInput input, {
    required int limit,
  }) async {
    expect(input.history, isEmpty);
    expect(input.wire, input.question);
    codexTurns.add(input.wire);
    return OwnedReview(
      reviewId: "device-preview",
      digest: "proof",
      peer: d.peer,
      device: d.device,
      endpoint: d.endpoint,
      backend: d.backend,
      modelSha256: d.modelSha256,
      expiresUnix: "4102444800",
      question: input.wire,
      outputLimit: limit,
    );
  }

  @override
  Future<void> discard(String id) async {}

  var result = previous();
  final answer = Completer<String>();
  ChatInput? localInput;
  bool allowCodex = false;
  final codexTurns = <String>[];
  @override
  bool get codexPreview => allowCodex;
  @override
  Future<TextReceipt> codexLocal(
    String id,
    String model,
    String question,
    String protocol,
    int limit,
  ) async {
    codexTurns.add(question);
    return TextReceipt(
      route: TextRoute(
        id: 'route',
        location: 'managed',
        protocol: protocol,
        model: 'model',
        backend: 'llama.cpp',
        endpoint: 'private-ipc',
        identity: model,
        maxOutput: 512,
        needsApproval: false,
        permitsReferences: false,
      ),
      requestId: id,
      text: 'Local answer',
      outputLimit: limit,
      elapsedMs: 12,
    );
  }

  @override
  Future<List<TextRoute>> routes() async => [];
  @override
  Future<List<OwnedDevice>> devices() async => [device];
  @override
  Future<ModelConnectionView> localModel() async => const ModelConnectionView(
    modelId: 'local',
    displayName: 'model',
    contextTokens: 4096,
    verification: 'test',
  );
  @override
  Future<String> prepareLocal() async => 'req';
  @override
  Future<String> local(String id, String model, ChatInput value) {
    localInput = value;
    return answer.future;
  }

  @override
  Future<TextReceipt> localRouted(
    String id,
    String model,
    ChatInput value,
    String protocol,
    int limit,
  ) async => TextReceipt(
    route: TextRoute(
      id: 'route',
      location: 'managed',
      protocol: protocol,
      model: 'model',
      backend: 'llama.cpp',
      endpoint: 'private-ipc',
      identity: model,
      maxOutput: 512,
      needsApproval: false,
      permitsReferences: true,
    ),
    requestId: id,
    text: await local(id, model, value),
    outputLimit: limit,
    elapsedMs: 10,
  );

  @override
  Future<void> cancelLocal(String id) async {
    cancelled++;
  }

  @override
  Future<OwnedTask> lookup(String peer, String id) async {
    lookups++;
    return result;
  }

  @override
  Future<void> submit(OwnedReview review) async {
    sent++;
  }
}

void main() {
  test('local compaction keeps the opening question and respects byte and source boundaries', () {
    final turns = List.generate(
      20,
      (i) => ChatTurn('local', '约束$i：${"橙🍊" * 16}', '回答$i：${"a" * 140}'),
    );
    final r = ChatInput.compose(
      'local',
      turns,
      '再问',
      remote: false,
      includeHistory: true,
      compact: true,
    );
    expect(r.excerpts.first, contains('约束0'));
    expect(r.history.last.question, turns.last.question);
    expect(r.excerpts.length + r.history.length + r.omitted, 20);
    expect(
      utf8.encode(r.wire).length +
          r.history.fold<int>(
            0,
            (n, t) =>
                n +
                utf8.encode(t.question).length +
                utf8.encode(t.answer).length +
                64,
          ),
      lessThanOrEqualTo(3000),
    );
    expect(r.wire, isNot(contains('�')));
    final off = ChatInput.compose(
      'local',
      turns,
      '再问',
      remote: false,
      includeHistory: false,
      compact: true,
    );
    expect(off.wire, '再问');
    expect(off.excerpts, isEmpty);
    turns[0] = const ChatTurn('other', 'private', 'secret');
    expect(
      () => ChatInput.compose(
        'local',
        turns,
        'question',
        remote: false,
        includeHistory: true,
        compact: true,
      ),
      throwsFormatException,
    );
  });

  test('keeps newest complete rounds and refuses cross-device history', () {
    final turns = List.generate(20, (i) => ChatTurn('local', 'q$i', 'a$i'));
    final c = ChatInput.compose(
      'local',
      turns,
      'last',
      remote: false,
      includeHistory: true,
    );
    expect(c.history.length, 8);
    expect(c.history.first.question, 'q12');
    expect(c.omitted, 12);
    expect(
      () => ChatInput.compose(
        'one',
        turns,
        'x',
        remote: true,
        includeHistory: true,
      ),
      throwsFormatException,
    );
    expect(
      () => ChatInput.compose(
        'one',
        [],
        'x',
        remote: true,
        includeHistory: false,
        localReference: 'private document',
      ),
      throwsFormatException,
    );
    expect(
      () => ChatInput.compose(
        'local',
        [],
        '橙' * 1001,
        remote: false,
        includeHistory: false,
      ),
      throwsFormatException,
    );
    expect(
      () => ChatInput.compose(
        'local',
        [ChatTurn('local', 'q', 'x' * 2999)],
        'q',
        remote: false,
        includeHistory: true,
      ),
      throwsFormatException,
    );
  });
  test(
    'remote history is opt-in, reviewed, revalidated, never silently replaced',
    () async {
      final api = Fixture();
      final t = [ChatTurn('one', 'fruit', 'apple', receipt: previous())];
      final c = ChatInput.compose(
        'one',
        t,
        'which?',
        remote: true,
        includeHistory: true,
      );
      expect(c.wire, contains('apple'));
      expect(
        ChatInput.compose(
          'one',
          t,
          'which?',
          remote: true,
          includeHistory: false,
        ).wire,
        'which?',
      );
      var callbacks = 0;
      Future<void> run({String? body, bool Function()? active}) => api.confirm(
        device,
        review(body ?? c.wire),
        c,
        active ?? () => true,
        onSubmit: () {
          callbacks++;
        },
      );
      await expectLater(run(body: 'altered'), throwsFormatException);
      expect(api.lookups, 0);
      api.result = previous(phase: 'deleted', answer: null);
      await expectLater(run(), throwsFormatException);
      api.result = previous(answer: 'altered');
      await expectLater(run(), throwsFormatException);
      api.result = previous();
      await expectLater(
        run(active: () => api.lookups == 2),
        throwsFormatException,
      );
      expect(api.sent, 0);
      expect(callbacks, 0);
      await run();
      expect(api.sent, 1);
      expect(callbacks, 1);
    },
  );

  Future<void> open(WidgetTester t, Fixture api, ChatReference ref) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ChatPanel(gateway: api, memory: () => ref),
          ),
        ),
      ),
    );
    await t.pump();
    await t.tap(find.text('引用已打开的个人记忆'));
    await t.pumpAndSettle();
    expect(find.text('my memory'), findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('chat-prompt')), 'What code?');
  }

  Future<void> send(WidgetTester t) async {
    final f = find.text('在本机发送');
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await t.pump();
  }

  testWidgets('Codex shared destination does not send the draft', (t) async {
    final api = Fixture()..allowCodex = true;
    final choices = <(SharedTaskSource, bool)>[];
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ChatPanel(
              gateway: api,
              onSharedTask: (source, codex) => choices.add((source, codex)),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      await t.pumpAndSettle();
    }

    await tap(find.byKey(const ValueKey('chat-codex-preview')));
    await t.enterText(find.byKey(const ValueKey('chat-prompt')), 'local draft');
    await tap(find.byKey(const ValueKey('chat-shared-compute')));
    await tap(find.text('公共算力 · 前往下单'));
    expect(choices, [(SharedTaskSource.public, true)]);
    expect(api.sent, 0);
    expect(api.codexTurns, isEmpty);
    expect(find.text('local draft'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('Codex on an owned device stops at the exact reviewed prompt', (
    t,
  ) async {
    final api = Fixture()..allowCodex = true;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: ChatPanel(gateway: api)),
        ),
      ),
    );
    await t.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await t.ensureVisible(finder);
      await t.pumpAndSettle();
      await t.tap(finder);
      await t.pumpAndSettle();
    }

    await tap(find.byKey(const ValueKey('chat-peer-one')));
    await tap(find.byKey(const ValueKey('chat-codex-preview')));
    await t.enterText(
      find.byKey(const ValueKey('chat-prompt')),
      'private question',
    );
    await tap(find.text('预览本次发送'));
    expect(find.byKey(const ValueKey('chat-payload')), findsOneWidget);
    expect(api.codexTurns, ['private question']);
    expect(api.sent, 0);
    expect(api.localInput, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('opt-in Codex turns send only the current local question', (
    t,
  ) async {
    final api = Fixture()..allowCodex = true;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: ChatPanel(gateway: api)),
        ),
      ),
    );
    await t.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('chat-codex-preview'));
    expect(t.widget<SwitchListTile>(toggle).value, isFalse);
    await t.ensureVisible(toggle);
    await t.tap(toggle);
    await t.pumpAndSettle();
    expect(t.widget<SwitchListTile>(toggle).value, isTrue);
    for (final text in ['First prompt', 'Second prompt']) {
      await t.enterText(find.byKey(const ValueKey('chat-prompt')), text);
      await send(t);
      await t.pumpAndSettle();
    }
    expect(api.codexTurns, ['First prompt', 'Second prompt']);
    expect(api.sent, 0);
    expect(api.localInput, isNull);
    expect(find.text('引用本机上文'), findsNothing);
    expect(t.widget<SwitchListTile>(toggle).onChanged, isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('revocation while generating prevents display and reuse', (
    t,
  ) async {
    final api = Fixture();
    var grant = true;
    await open(
      t,
      api,
      ChatReference('my memory', 'private ref', () async => grant),
    );
    await send(t);
    expect(api.localInput?.wire, contains('private ref'));
    grant = false;
    api.answer.complete('sensitive answer');
    await t.pump();
    await t.pump();
    expect(find.textContaining('已清除'), findsOneWidget);
    expect(find.text('sensitive answer'), findsNothing);
    expect(find.text('my memory'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('switching to an owned peer clears private draft and reference', (
    t,
  ) async {
    final api = Fixture();
    await open(
      t,
      api,
      ChatReference('my memory', 'private ref', () async => true),
    );
    await t.tap(find.byKey(const ValueKey('chat-peer-one')));
    await t.pumpAndSettle();
    expect(find.text('my memory'), findsNothing);
    expect(find.text('What code?'), findsNothing);
    expect(api.sent, 0);
    expect(api.lookups, 0);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('cancel fences a late completion and clears the pending wait', (
    t,
  ) async {
    final api = Fixture();
    await open(
      t,
      api,
      ChatReference('my memory', 'private ref', () async => true),
    );
    await send(t);
    final stop = find.text('停止等待');
    await t.ensureVisible(stop);
    await t.pump();
    await t.tap(stop);
    await t.pump();
    api.answer.complete('late answer');
    await t.pump();
    expect(api.cancelled, 1);
    expect(find.text('late answer'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
