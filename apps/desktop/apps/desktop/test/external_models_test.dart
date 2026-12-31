import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/external_models.dart';
import 'package:orange_desktop/provider_manager.dart';
import 'package:orange_desktop/studio_context.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/api/gateway.dart';

import 'chat_routes_test.dart' show ExternalFixture;

class SavedFixture extends ExternalFixture {
  int bindings = 0;
  @override
  Future<void> bindSaved(String provider, TextRoute route, String key) async {
    expect(key, 'temporary-token');
    expect(route.id, ExternalFixture.target.id);
    expect(route.identity, ExternalFixture.target.identity);
    expect(route.contextTokens, 4096);
    bindings++;
  }

  @override
  Future<LoopbackReview> prepareExternal({
    required String provider,
    required String routeId,
    required String record,
    required String revision,
    required bool goal,
    required StudioContext selection,
  }) => reviewService(routeId, 'approved text', selection.outputLimit);
  @override
  Future<TextReceipt> submitExternal(LoopbackReview review, String key) =>
      sendHttps(review, review.route.endpoint, key);
}

void main() {
  testWidgets(
    'migration retry is explicit and cannot overwrite locked settings',
    (t) async {
      final channel = const MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final ops = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        ops.add(args['op'] as String);
        if (ops.length == 1) throw PlatformException(code: 'PROVIDER_UNLOCK');
        return {'revision': 'migrated', 'preferred': '', 'providers': []};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final locked = ProviderBook('fixture', {
        'needsMigration': true,
        'revision': '',
        'preferred': '',
        'providers': [],
      });
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ProviderManager(ExternalFixture(), locked)),
        ),
      );
      expect(ops, isEmpty);
      expect(find.text('添加提供商'), findsNothing);
      await t.tap(find.text('重试迁移'));
      await t.pumpAndSettle();
      expect(ops, ['migrate']);
      expect(find.text('添加提供商'), findsNothing);
      await t.tap(find.text('重试迁移'));
      await t.pumpAndSettle();
      expect(ops, ['migrate', 'migrate']);
      expect(find.text('添加提供商'), findsOneWidget);
    },
  );
  const channel = MethodChannel('orange_agent/platform');
  const scope = 'fixture-profile';
  Map<String, Object> provider() => {
    'id': 'id',
    'name': 'Example',
    'origin': 'https://api.example.org',
    'models': {'https-test': 'sample'},
    'protocol': 'chat_completions',
    'limit': 256,
    'protected': true,
  };
  ProviderBook book() => ProviderBook(scope, {
    'revision': 'rev',
    'preferred': 'https:id:https-test',
    'providers': [provider()],
  });
  test('saved model restores only its own bounded consecutive turns', () {
    final saved = book();
    final model = saved.find(saved.preferred)!;
    expect(model.matches(ExternalFixture.target), isTrue);
    final choices = TurnChoices()
      ..recentSource = model.id
      ..externalLimit = model.provider.limit
      ..useRecentDevice(true);
    StudioTurn turn(String source) => StudioTurn(
      question: 'a',
      answer: 'b',
      usage: StudioUsage(
        selection: StudioContext(
          ordinals: Uint32List(0),
          protocol: source,
          outputLimit: 256,
        ),
        elapsedMs: 1,
      ),
    );
    final history = [turn('https:other:https-test'), turn(model.id)];
    final plan = choices.plan(history, 'next', remote: true);
    expect(plan.selection.ordinals, [2]);
    expect(plan.selection.outputLimit, 256);
    choices.useRecentDevice(false);
    expect(
      choices.plan(history, 'next', remote: true).selection.ordinals,
      isEmpty,
    );
  });
  test('long external prompt and selected history respect the model and retain isolation', () {
    final model = book().models.single;
    final opts = TurnChoices()
      ..externalLimit = 8192
      ..externalContext = 65536
      ..recentSource = model.id
      ..useRecentDevice(true);
    final history = List.generate(
      14,
      (i) => StudioTurn(
        question: '第$i轮',
        answer: '报告内容🟠' * 1200,
        usage: StudioUsage(
          selection: StudioContext(
            ordinals: Uint32List(0),
            protocol: model.id,
            outputLimit: 512,
          ),
          elapsedMs: 3,
        ),
      ),
    );
    final prompt = '请对照资料' * 400;
    final planned = opts.plan(history, prompt, remote: true);
    expect(planned.selection.ordinals, List.generate(14, (i) => i + 1));
    expect(planned.valid, isTrue);
    expect(opts.inputLimit, 65536 - 8192 - 128);
    expect(opts.plan(history, '橙' * 22000, remote: true).valid, isFalse);
    opts.useRecentDevice(false);
    expect(
      opts.plan(history, prompt, remote: true).selection.ordinals,
      isEmpty,
    );
    expect(TurnChoices().plan([], prompt).valid, isFalse);
    expect(opts.plan(history, prompt, background: true).valid, isFalse);
  });
  test('declared context reserves actual input, explicit smaller caps never increase', () {
    final options = TurnChoices()
      ..externalContext = 8192
      ..externalLimit = 8191
      ..outputLimit = 8191;
    final short = options.plan([], 'ok', remote: true);
    expect(short.valid, isTrue);
    expect(short.selection.outputLimit, 4096);
    final long = options.plan([], 'a' * 6000, remote: true);
    expect(long.valid, isTrue);
    expect(long.selection.outputLimit, 2048);
    options.outputLimit = 1024;
    expect(options.limitFor('hi'), 1024);
    expect(options.plan([], 'a' * 10000, remote: true).valid, isFalse);
  });
  test(
    'legacy provider caps, per-model ceilings and selected lower budgets',
    () {
      final old = ProviderInfo({...provider(), 'limit': 512});
      final flash = SavedModel(old, 'https-test')..preset = 393216;
      expect(flash.provider.legacyMax, isTrue);
      expect(flash.maxOutput, 393216);
      expect(flash.goalLimit, 8192);
      final a = ProviderInfo({
        ...provider(),
        'limit': 0,
        'models': {'a': 'fast', 'b': 'long'},
        'outputCaps': {'a': 1024, 'b': 65536},
      });
      for (final (route, cap) in [('a', 1024), ('b', 65536)]) {
        final model = SavedModel(a, route);
        final choices = TurnChoices()
          ..externalLimit = model.maxOutput
          ..recentSource = model.id;
        expect(
          choices.plan([], 'example', remote: true).selection.outputLimit,
          cap,
        );
        choices.outputLimit = 256;
        expect(choices.limitFor('example'), 256);
        choices.outputLimit = 0;
        expect(choices.limitFor('example'), cap);
      }
      final b = ProviderInfo({
        ...provider(),
        'limit': 512,
        'outputCaps': {'https-test': 393216},
      });
      expect(SavedModel(b, 'https-test').maxOutput, 512);
      final opts = TurnChoices()
        ..externalLimit = flash.maxOutput
        ..recentSource = flash.id;
      expect(
        opts.plan([], 'example', remote: true).selection.outputLimit,
        393216,
      );
      opts.outputLimit = 393216;
      expect(opts.plan([], 'example', remote: true).valid, isTrue);
      expect(
        opts.plan([], 'example', background: true).selection.outputLimit,
        512,
      );
      expect(TurnChoices().supportedLimits.contains(393216), isFalse);
    },
  );
  testWidgets(
    'a single tap sends, legacy discovery runs once, goal still asks',
    (t) async {
      final api = SavedFixture();
      final saved = ProviderBook(scope, {
        'revision': 'rev',
        'preferred': '',
        'providers': [provider()],
      }, handle: api.handle);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final ops = <String>[];
      Map? snapshot;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final data = call.arguments as Map;
        ops.add(data['op'] as String);
        if (data['op'] == 'cache') {
          snapshot = data['snapshot'] as Map;
          return true;
        }
        expect(data['op'], 'resolve');
        return {...data, 'token': 'temporary-token', 'snapshot': snapshot};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      late BuildContext ctx;
      late Future<bool> result;
      Future<bool> send(bool goal) => runExternalWork(
        context: ctx,
        api: api,
        book: saved,
        model: saved.models.single,
        record: 'session',
        revision: 'revision',
        goal: goal,
        selection: StudioContext(
          protocol: 'chat_completions',
          ordinals: Uint32List(0),
          outputLimit: 256,
        ),
        active: () => true,
      );
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              ctx = context;
              return Scaffold(
                body: Row(
                  children: [
                    TextButton(
                      onPressed: () {
                        result = send(false);
                      },
                      child: const Text('send'),
                    ),
                    TextButton(
                      onPressed: () {
                        result = send(true);
                      },
                      child: const Text('step'),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );
      for (final n in [1, 2]) {
        await t.tap(find.text('send'));
        await t.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(await result, isTrue);
        expect(api.posts, n);
        expect(api.bindings, n);
        expect(api.loads, 1);
      }
      expect(ops, ['resolve', 'cache', 'resolve']);
      await t.tap(find.text('step'));
      final goal = result;
      await t.pumpAndSettle();
      expect(find.text('核对外部任务步骤'), findsOneWidget);
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(await goal, isFalse);
      expect(api.posts, 2);
      expect(api.discarded, ['one']);
    },
  );
  testWidgets(
    'discovery, save, change default and delete do not generate a reply',
    (t) async {
      await t.binding.setSurfaceSize(const Size(960, 980));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final api = ExternalFixture();
      final calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        expect(args['scope'], scope);
        final op = args['op'] as String;
        calls.add(op);
        if (op == 'save') {
          expect(args['token'], 'temporary-token');
          expect(args['origin'], 'https://api.example.org');
          expect(args['models'], {'https-test': 'sample'});
          expect(args['outputCaps'], {'https-test': 256});
          expect(args['limit'], 0);
        } else {
          expect(args.containsKey('token'), isFalse);
        }
        return {
          'revision': 'rev',
          'preferred': args['model'] ?? '',
          'providers': [if (op != 'delete') provider()],
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final empty = ProviderBook(scope, {
        'revision': '',
        'preferred': '',
        'providers': [],
      });
      await t.pumpWidget(
        MaterialApp(home: Scaffold(body: ProviderManager(api, empty))),
      );
      Future<void> press(Finder f) async {
        await t.ensureVisible(f);
        await t.tap(f);
        await t.pumpAndSettle();
      }

      await press(find.text('添加提供商'));
      await t.enterText(
        find.byType(TextField).at(1),
        'https://api.example.org/v1',
      );
      final key = find.byKey(const ValueKey('provider-key'));
      expect(t.widget<TextField>(key).obscureText, isTrue);
      await t.enterText(key, 'temporary-token');
      await press(find.text('授权读取模型列表'));
      expect(api.loads, 1);
      expect(calls, isEmpty);
      await press(find.text('保存常用模型'));
      await press(find.byTooltip('设为默认'));
      expect(find.byTooltip('取消默认'), findsOneWidget);
      await press(find.byTooltip('编辑或刷新'));
      expect(find.textContaining('使用已保存的令牌'), findsOneWidget);
      await t.enterText(
        find.byType(TextField).at(1),
        'https://other.example.org',
      );
      await t.pumpAndSettle();
      expect(t.widget<TextField>(key).controller!.text, isEmpty);
      await press(find.text('取消'));
      await press(find.byTooltip('删除提供商'));
      await press(find.text('删除'));
      expect(find.text('sample'), findsNothing);
      expect(calls, ['save', 'default', 'delete']);
      expect(api.posts, 0);
    },
  );
}
