import 'dart:typed_data';
import 'dart:convert';

import 'package:orange_desktop/owned_model.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_context.dart';

void main() {
  test('automatic output never increases a queue or tool grant', () {
    final choices = TurnChoices()
      ..recentSource = 'owned:peer:${LocalWeights.nine}';
    expect(choices.plan([], '你好').selection.outputLimit, 2048);
    expect(choices.plan([], '请给出简短说明').selection.outputLimit, 512);
    expect(choices.plan([], '详细说明算法').selection.outputLimit, 4096);
    expect(choices.plan([], '完整教程').selection.outputLimit, 8192);
    expect(
      choices.plan([], '完整教程', background: true).selection.outputLimit,
      256,
    );
    choices.outputLimit = 8192;
    expect(choices.plan([], '你好', background: true).selection.outputLimit, 512);
    expect(choices.plan([], '你好').valid, isTrue);
    expect(
      (TurnChoices(
        localContextTokens: 4096,
      )..protocol = 'responses').limitFor('教程'),
      512,
    );
  });
  test('only explicit continuation uses bounded partial text and never selects it as history', () {
    final partial = StudioTurn(
      question: '原问题' * 400,
      answer: '${"🟠" * 7000}末尾',
      usage: StudioUsage(
        selection: StudioContext(
          ordinals: Uint32List(0),
          protocol: 'partial:owned:peer:nine',
          outputLimit: 256,
        ),
        elapsedMs: 100,
      ),
    );
    final next = continuationText(partial);
    expect(utf8.encode(next).length, lessThanOrEqualTo(3000));
    expect(next, endsWith('末尾'));
    expect(next, contains('原问题'));
    expect(next, isNot(contains('�')));
    final opts = TurnChoices();
    expect(opts.plan([partial], 'ok').selection.ordinals, isEmpty);
    opts.manual = {1};
    expect(opts.plan([partial], 'ok').valid, isFalse);
  });
  test('leaving a session does not persist implicit defaults or a changed running model', () {
    final choices = TurnChoices();
    StudioPreferences prefs(String local) => StudioPreferences(
      localProfile: local,
      outputLimit: choices.outputLimit,
      protocol: choices.protocol,
      recentDevice: false,
    );
    final original = prefs('current');
    bool changed(StudioPreferences? saved, {String selected = 'current'}) =>
        choices.preferencesChanged(
          saved,
          prefs('coder'),
          selectedLocal: selected,
        );
    expect(changed(null), isFalse);
    expect(changed(original), isFalse);
    choices.manual = {1};
    expect(changed(null), isFalse);
    expect(changed(original), isFalse);
    expect(changed(null, selected: 'coder'), isTrue);
    expect(changed(original, selected: 'coder'), isTrue);
    choices.outputLimit = 128;
    expect(changed(null), isTrue);
    expect(changed(original), isTrue);
    expect(changed(prefs('coder')), isFalse);
    choices.outputLimit = TurnChoices.defaultOutputLimit;
    choices.protocol = 'responses';
    expect(changed(null), isTrue);
    expect(changed(original), isTrue);
  });
  test('automatic device context stays within a contiguous peer and model', () {
    StudioTurn turn(String source) => StudioTurn(
      question: 'q',
      answer: 'a',
      usage: StudioUsage(
        selection: StudioContext(
          protocol: source,
          ordinals: Uint32List(0),
          outputLimit: 64,
        ),
        elapsedMs: 1,
      ),
    );
    final choices = TurnChoices()..recentSource = 'owned:a:9b';
    final turns = [
      turn('owned:a:9b'),
      turn('chat_completions'),
      turn('owned:a:9b'),
      turn('owned:a:9b'),
    ];
    expect(choices.plan(turns, 'next').selection.ordinals, isEmpty);
    choices.useRecentDevice(true);
    expect(choices.plan(turns, 'next').selection.ordinals, [3, 4]);
    expect(
      choices.plan([...turns, turn('owned:b:9b')], 'next').selection.ordinals,
      isEmpty,
    );
    expect(
      choices.plan([...turns, turn('owned:a:05b')], 'next').selection.ordinals,
      isEmpty,
    );
    choices.useRecentDevice(false);
    expect(choices.plan(turns, 'next').selection.ordinals, isEmpty);
  });

  final turns = List.generate(
    12,
    (i) => StudioTurn(question: 'q$i', answer: 'a$i'),
  );
  test('fixed constraints survive twelve turns and reserve bytes first', () {
    var options = TurnChoices();
    options.togglePin(turns.take(1).toList(), 1);
    for (int length = 2; length <= turns.length; length++) {
      final rows = turns.take(length).toList();
      options = TurnChoices()..inheritPins(options, rows);
      final next = options.plan(rows, '接着改');
      expect(next.valid, isTrue);
      expect(next.selection.ordinals.first, 1);
      expect(next.selection.ordinals.last, length);
      expect(next.selection.ordinals.length, lessThanOrEqualTo(8));
    }
    expect(options.plan(turns, '写定稿').selection.ordinals, [
      1,
      6,
      7,
      8,
      9,
      10,
      11,
      12,
    ]);
    options.localContextTokens = 770;
    final over = options.plan(turns, '写定稿');
    expect(over.selection.ordinals, [1]);
    expect(over.valid, isFalse);
    final changed = [...turns]
      ..[0] = const StudioTurn(question: 'other', answer: 'other');
    expect(options.plan(changed, '').valid, isFalse);
    expect(options.plan(changed, '').selection.ordinals, isEmpty);
    expect((TurnChoices()..inheritPins(options, changed)).pins, isEmpty);
    options.useRecentDevice(false);
    expect(options.pins, isEmpty);
    expect(options.plan(turns, '写定稿').selection.ordinals, isEmpty);
  });

  test(
    'paired pins require continuous consent on the exact peer and model',
    () {
      const a = 'owned:a:9b';
      const b = 'owned:b:9b';
      StudioTurn row(String peer) => StudioTurn(
        question: 'q',
        answer: 'a',
        usage: StudioUsage(
          elapsedMs: 1,
          selection: StudioContext(
            protocol: peer,
            outputLimit: 256,
            ordinals: Uint32List(0),
          ),
        ),
      );
      final rows = [row(a), row(b), ...List.generate(10, (_) => row(a))];
      final options = TurnChoices()..recentSource = a;
      options.togglePin(rows, 3);
      expect(options.pins, isEmpty);
      options.useRecentDevice(true);
      options.togglePin(rows, 1);
      expect(options.pins, isEmpty);
      options.togglePin(rows, 3);
      expect(options.plan(rows, 'next').selection.ordinals, [
        3,
        6,
        7,
        8,
        9,
        10,
        11,
        12,
      ]);
      expect(options.plan([...rows, row(b)], 'next').valid, isFalse);
      final switched = TurnChoices()
        ..recentSource = b
        ..useRecentDevice(true);
      switched.inheritPins(options, rows);
      expect(switched.pins, isEmpty);
      options.useRecentDevice(false);
      expect(options.pins, isEmpty);
    },
  );
  test('output reserve shrinks the local window, never silently drops a manual pick', () {
    final options = TurnChoices(localContextTokens: 1024)..outputLimit = 64;
    final rows = [
      for (int i = 1; i <= 3; i++) StudioTurn(question: '橙', answer: 'a' * 100),
    ];
    expect(options.inputLimit, 512);
    expect(options.plan(rows, 'hi').selection.ordinals, [1, 2, 3]);
    options.outputLimit = 256;
    expect(options.inputLimit, 320);
    expect(options.plan(rows, 'hi').selection.ordinals, [3]);
    options.manual = {1, 3};
    final draft = options.plan(rows, 'hi');
    expect(draft.selection.ordinals, [1, 3]);
    expect(draft.valid, isFalse);
    options.localContextTokens = 8192;
    expect(options.inputLimit, 3000);
    options.localContextTokens = 1024;
    options.recentSource = 'owned:a:9b';
    expect(options.inputLimit, 3000);
    expect(omittedHistory(12, [1, 4, 5, 9, 11]), '2–3、6–8、10、12');
  });

  testWidgets(
    'preview shows exact selected pairs and identifies omitted ranges',
    (t) async {
      final options = TurnChoices(localContextTokens: 4096)..manual = {2};
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ContextPicker(
              turns: turns,
              draft: '  next  ',
              options: options,
              onUpdate: () {},
              onClose: () {},
            ),
          ),
        ),
      );
      expect(find.text('未引用第 1、3–12 轮'), findsOneWidget);
      final panel = find.byKey(const ValueKey('studio-context-preview'));
      await t.tap(panel);
      await t.pumpAndSettle();
      final texts = t.widgetList<SelectableText>(
        find.descendant(of: panel, matching: find.byType(SelectableText)),
      );
      expect(texts.map((t) => t.data), ['问：q1\n答：a1', 'next']);
    },
  );
  test(
    'automatic selection stops at the first gap and never fragments UTF-8',
    () {
      final choices = TurnChoices();
      expect(choices.plan(turns, 'next').selection.ordinals, [
        5,
        6,
        7,
        8,
        9,
        10,
        11,
        12,
      ]);
      final rows = [
        turns.first,
        StudioTurn(question: 'q', answer: '李' * 1000),
        turns.last,
      ];
      final plan = choices.plan(rows, '橙');
      expect(plan.selection.ordinals, [3]);
      expect(plan.bytes, 3 + 3 + 3 + 64);
      choices.manual = {3, 1};
      expect(choices.plan(rows, 'x').selection.ordinals, [1, 3]);
      expect(choices.plan(rows, '橙' * 990).valid, isFalse);
      choices.manual = {};
      expect(choices.plan(rows, '橙' * 1000).valid, isTrue);
      expect(choices.plan(rows, '橙' * 1001).valid, isFalse);
    },
  );
  test(
    'manual selection rejects a shortened history and oversized batches',
    () {
      final choices = TurnChoices()..manual = {12};
      expect(
        () => choices.plan(turns.take(11).toList(), 'test'),
        throwsFormatException,
      );
      choices.manual = {for (int i = 1; i <= 9; i++) i};
      expect(choices.plan(turns, 'test').valid, isFalse);
    },
  );
  testWidgets(
    'narrow context settings allow removing and restoring the selected turns',
    (t) async {
      final choices = TurnChoices();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 275,
              height: 390,
              child: StatefulBuilder(
                builder: (context, setState) => ContextPicker(
                  turns: turns,
                  draft: 'hello',
                  options: choices,
                  onUpdate: () => setState(() {}),
                  onClose: () {},
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(Finder f) async {
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pumpAndSettle();
      }

      await t.scrollUntilVisible(
        find.byKey(const ValueKey('studio-pin-turn-1')),
        80,
      );
      await tap(find.byKey(const ValueKey('studio-pin-turn-1')));
      expect(choices.pins, [1]);
      expect(choices.plan(turns, 'hello').selection.ordinals, [
        1,
        6,
        7,
        8,
        9,
        10,
        11,
        12,
      ]);
      await t.scrollUntilVisible(find.text('不引用历史'), -80);
      await tap(find.text('不引用历史'));
      expect(choices.pins, isEmpty);
      expect(choices.manual, isEmpty);
      // Removing the pin summary shrinks the list above the first turn.
      t.state<ScrollableState>(find.byType(Scrollable)).position.jumpTo(0);
      await t.pumpAndSettle();
      await t.scrollUntilVisible(
        find.byKey(const ValueKey('studio-pick-12')),
        80,
      );
      await tap(find.byKey(const ValueKey('studio-pick-12')));
      expect(choices.manual, {12});
      await t.scrollUntilVisible(find.text('自动选最近几轮'), -90);
      await tap(find.text('自动选最近几轮'));
      expect(choices.manual, isNull);
      expect(t.takeException(), isNull);
    },
  );
}
