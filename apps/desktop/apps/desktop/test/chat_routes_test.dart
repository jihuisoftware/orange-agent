import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_panel.dart';
import 'package:orange_desktop/chat_routes.dart';
import 'package:orange_desktop/src/rust/api/gateway.dart';

import 'chat_gateway_test.dart' show Fixture;

const service = TextRoute(
  id: 'chosen',
  location: 'loopback',
  protocol: 'ollama_chat',
  model: 'orange-fixture',
  backend: 'Ollama',
  endpoint: 'http://127.0.0.1:11434',
  identity: 'only-local',
  maxOutput: 512,
  needsApproval: true,
  permitsReferences: false,
);

class Services extends Fixture {
  int loads = 0, reviews = 0, posts = 0;
  final discarded = <String>[];
  final completion = Completer<TextReceipt>();
  @override
  Future<List<TextRoute>> discover(int port, String protocol) async {
    expect(port, 11434);
    expect(protocol, 'ollama_chat');
    loads++;
    return [service];
  }

  @override
  Future<LoopbackReview> reviewService(
    String route,
    String question,
    int limit,
  ) async {
    expect(route, 'chosen');
    expect(question, 'isolated prompt');
    return LoopbackReview(
      route: service,
      requestId: 'review-${++reviews}',
      question: question,
      outputLimit: limit,
      expiresUnix: '4102444800',
      digest: 'proof',
    );
  }

  @override
  Future<TextReceipt> sendService(LoopbackReview review) {
    posts++;
    return completion.future;
  }

  @override
  Future<void> stopService(String id) async {
    discarded.add(id);
  }
}

class ExternalFixture extends Services {
  static const target = TextRoute(
    id: 'https-test',
    location: 'https',
    protocol: 'chat_completions',
    model: 'sample',
    backend: 'test',
    endpoint: 'https://api.example.org',
    identity: 'test',
    maxOutput: 256,
    contextTokens: 4096,
    needsApproval: true,
    permitsReferences: false,
  );
  @override
  Future<List<TextRoute>> discoverHttps(
    String origin,
    String protocol,
    String key,
  ) async {
    expect(origin, target.endpoint);
    expect(key, 'temporary-token');
    expect(protocol, 'chat_completions');
    loads++;
    return [target];
  }

  @override
  Future<LoopbackReview> reviewService(
    String route,
    String question,
    int limit,
  ) async {
    expect(route, target.id);
    expect(question, 'approved text');
    return LoopbackReview(
      route: target,
      requestId: 'one',
      question: question,
      outputLimit: limit,
      expiresUnix: '4102444800',
      digest: 'approval',
    );
  }

  @override
  Future<TextReceipt> sendHttps(
    LoopbackReview review,
    String origin,
    String key,
  ) async {
    expect(origin, target.endpoint);
    expect(key, 'temporary-token');
    expect(review.question, 'approved text');
    expect(review.digest, 'approval');
    posts++;
    return TextReceipt(
      route: target,
      requestId: review.requestId,
      text: 'verified',
      outputLimit: review.outputLimit,
      elapsedMs: 18,
    );
  }
}

Future<void> tap(WidgetTester t, Finder f, {bool settle = true}) async {
  await t.ensureVisible(f);
  await t.pump();
  await t.tap(f);
  if (settle) {
    await t.pumpAndSettle();
  } else {
    await t.pump();
  }
}

Future<void> open(WidgetTester t, Services api) async {
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(child: ChatPanel(gateway: api)),
      ),
    ),
  );
  await t.pumpAndSettle();
}

Future<void> preview(WidgetTester t, Services api) async {
  await open(t, api);
  await t.enterText(
    find.byKey(const ValueKey('chat-prompt')),
    'keep this private',
  );
  await tap(t, find.text('其他本机服务'));
  expect(api.loads, 0);
  await tap(t, find.text('读取模型列表'));
  expect(api.loads, 1);
  final field = find.byKey(const ValueKey('service-question'));
  expect(t.widget<TextField>(field).controller!.text, isEmpty);
  await t.enterText(field, 'isolated prompt');
  await tap(t, find.text('预览发送内容'));
  expect(api.posts, 0);
  expect(find.textContaining('http://127.0.0.1:11434'), findsOneWidget);
}

void main() {
  testWidgets('HTTPS accepts only the origin and optional v1 base', (t) async {
    final api = ExternalFixture();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: LocalServiceDialog(api: api, https: true)),
      ),
    );
    final origin = find.byKey(const ValueKey('https-origin'));
    final token = find.byKey(const ValueKey('https-key'));
    Future<void> load(String value) async {
      await t.enterText(origin, value);
      await t.enterText(token, 'temporary-token');
      await tap(t, find.text('授权读取模型列表'));
    }

    for (final bad in [
      'http://api.example.org/v1',
      'https://user@api.example.org/v1',
      'https://api.example.org:8443/v1',
      'https://api.example.org/v1/models',
      'https://api.example.org/v1/v1',
      'https://api.example.org/v1?key=test',
      'https://api.example.org/v1#fragment',
      'https://api.example.org/../v1',
    ]) {
      await load(bad);
      expect(find.textContaining('请填 HTTPS 域名'), findsOneWidget);
      expect(api.loads, 0);
    }
    for (final suffix in ['', '/', '/v1', '/v1/']) {
      await load(' https://API.example.org$suffix ');
      expect(find.textContaining('上下文 4096 tokens'), findsOneWidget);
    }
    expect(api.loads, 4);
    expect(api.posts, 0);
  });

  testWidgets(
    'external catalog and single prompt are separate, key is never carried to another host',
    (t) async {
      final api = ExternalFixture();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LocalServiceDialog(api: api, https: true)),
        ),
      );
      final origin = find.byKey(const ValueKey('https-origin'));
      final token = find.byKey(const ValueKey('https-key'));
      expect(t.widget<TextField>(token).obscureText, true);
      await t.enterText(origin, 'https://api.example.org/v1');
      await t.enterText(token, 'temporary-token');
      expect(api.loads, 0);
      await tap(t, find.text('授权读取模型列表'));
      expect(api.loads, 1);
      expect(api.posts, 0);
      expect(find.textContaining('上下文 4096 tokens'), findsOneWidget);
      await t.enterText(
        find.byKey(const ValueKey('service-question')),
        '[仅本机] 示例',
      );
      await tap(t, find.text('预览发送内容'));
      expect(find.textContaining('仅本机标记'), findsOneWidget);
      expect(find.text('仅批准本次发送'), findsNothing);
      expect(api.posts, 0);
      await t.enterText(
        find.byKey(const ValueKey('service-question')),
        'approved text',
      );
      await tap(t, find.text('预览发送内容'));
      expect(api.posts, 0);
      await tap(t, find.text('仅批准本次发送'));
      expect(api.posts, 1);
      expect(find.text('verified'), findsOneWidget);
      await t.enterText(origin, 'https://other.example.org');
      expect(t.widget<TextField>(token).controller!.text, isEmpty);
      await t.pumpAndSettle();
      expect(find.text('verified'), findsNothing);
      expect(api.loads, 1);
      expect(api.posts, 1);
    },
  );

  testWidgets(
    'preview is separate, expires in two minutes and loses authority on inactivity',
    (t) async {
      final api = Services();
      await preview(t, api);
      await t.pump(const Duration(seconds: 121));
      await t.pumpAndSettle();
      expect(api.discarded, ['review-1']);
      expect(find.text('仅批准本次发送'), findsNothing);
      await tap(t, find.text('预览发送内容'));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pumpAndSettle();
      expect(api.discarded, ['review-1', 'review-2']);
      expect(find.text('isolated prompt'), findsNothing);
      expect(find.text('keep this private'), findsNothing);
      expect(api.posts, 0);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
    },
  );
  testWidgets(
    'stopping a service prevents a late reply from appearing or entering chat',
    (t) async {
      final api = Services();
      await preview(t, api);
      await tap(t, find.text('仅批准本次发送'), settle: false);
      expect(api.posts, 1);
      await tap(t, find.text('停止等待'));
      expect(api.discarded, ['review-1']);
      api.completion.complete(
        const TextReceipt(
          route: service,
          requestId: 'review-1',
          text: 'late',
          outputLimit: 256,
          elapsedMs: 3,
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('late'), findsNothing);
      await tap(t, find.text('关闭'));
      expect(find.text('keep this private'), findsOneWidget);
      expect(api.localInput, isNull);
      expect(api.posts, 1);
    },
  );
  testWidgets(
    'managed protocol and budget are visible in receipt, not editable mid-conversation',
    (t) async {
      final api = Services();
      await open(t, api);
      final protocol = find.byKey(const ValueKey('text-protocol'));
      await tap(t, protocol);
      await tap(t, find.text('Responses').last);
      await tap(t, find.byKey(const ValueKey('text-limit')));
      await tap(t, find.text('最多 64 tokens').last);
      await t.enterText(find.byKey(const ValueKey('chat-prompt')), 'local');
      api.answer.complete('answered');
      await tap(t, find.text('在本机发送'));
      expect(
        find.textContaining('Responses · 10 ms · 输入 未报告 · 输出 未报告 / 64 tokens'),
        findsOneWidget,
      );
      expect(t.widget<DropdownButton<String>>(protocol).onChanged, isNull);
      await tap(t, find.text('新对话'));
      expect(t.widget<DropdownButton<String>>(protocol).onChanged, isNotNull);
    },
  );
}
