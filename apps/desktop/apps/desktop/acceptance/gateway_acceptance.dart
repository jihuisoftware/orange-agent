import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:orange_desktop/src/rust/api/gateway.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

void registerGateway(ChatGateway Function() get) {
  registerServiceChecks(get);
  test('both managed protocols bind the model, history, budget and request', () async {
    final api = get();
    final model = await api.localModel();
    final routes = await api.routes();
    expect(
      routes.map((r) => r.protocol),
      unorderedEquals(['chat_completions', 'responses']),
    );
    expect(routes.map((r) => r.id).toSet(), hasLength(2));
    final value = ChatInput.compose(
      model.modelId,
      [ChatTurn(model.modelId, 'Remember this code: 7182', '7182')],
      'What was the code? Reply with the four digits only.',
      remote: false,
      includeHistory: true,
    );
    for (final route in routes) {
      expect(route.identity, model.modelId);
      expect(route.location, 'managed');
      expect(route.contextTokens, 4096);
      expect(route.permitsReferences, isTrue);
      final id = await api.prepareLocal();
      final reply = await api.localRouted(
        id,
        model.modelId,
        value,
        route.protocol,
        64,
      );
      expect(reply.route, route);
      expect(reply.outputLimit, 64);
      expect(reply.requestId, id);
      expect(reply.text, contains('7182'));
      expect(reply.inputTokens, greaterThan(0));
      expect(reply.outputTokens, inInclusiveRange(1, 64));
      printOnFailure(
        'Protocol ${route.protocol} returned ${reply.inputTokens}/${reply.outputTokens} tokens',
      );
      await expectLater(
        api.localRouted(id, model.modelId, value, route.protocol, 64),
        throwsA(isA<BridgeError>().having((e) => e.code, 'code', 'CHAT_STALE')),
      );
    }
    for (final (identity, protocol, limit, error) in [
      ('wrong', 'responses', 64, 'CHAT_MODEL_CHANGED'),
      (model.modelId, 'unlisted', 64, 'ROUTE_INVALID'),
      (model.modelId, 'responses', 63, 'ROUTE_BUDGET'),
    ]) {
      await expectLater(
        api.localRouted(
          await api.prepareLocal(),
          identity,
          value,
          protocol,
          limit,
        ),
        throwsA(isA<BridgeError>().having((e) => e.code, 'code', error)),
      );
    }
  });
}

void registerServiceChecks(ChatGateway Function() get) {
  test('real Rust loopback HTTP with synthetic services checks approvals, stale catalogs and lost replies', () async {
    final api = get();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const name = 'orange-test:0.5b';
    const message = {'role': 'assistant', 'content': 'isolated'};
    const prompt = 'only this question';
    String mode = 'normal';
    final started = Completer<void>(), release = Completer<void>();
    final catalog = <String>[];
    final posts = <String>[];
    server.listen((req) async {
      final path = req.uri.path;
      expect(req.headers.value('authorization'), isNull);
      expect(req.headers.value('cookie'), isNull);
      expect(req.uri.query, isEmpty);
      final response = req.response;
      response.headers.contentType = ContentType.json;
      if (req.method == 'GET') {
        catalog.add(path);
        expect(path, anyOf('/api/tags', '/v1/models'));
        if (mode == 'redirect') {
          response.statusCode = 307;
          response.headers.set(
            'location',
            'http://127.0.0.1:${server.port}/elsewhere',
          );
        } else {
          final hash = (mode == 'changed' ? 'b' : 'a') * 64;
          response.write(
            jsonEncode(
              path == '/api/tags'
                  ? {
                      'models': [
                        {'name': name, 'digest': hash},
                        {'name': 'remote-cloud', 'digest': hash},
                      ],
                    }
                  : {
                      'data': [
                        {'id': name, 'digest': hash},
                      ],
                    },
            ),
          );
        }
      } else {
        expect(req.method, 'POST');
        posts.add(path);
        final body = jsonDecode(await utf8.decodeStream(req));
        expect(body['model'], name);
        expect(body['tools'], isNull);
        expect(body['stream'], isFalse);
        if (path == '/v1/responses') {
          expect(body['store'], isFalse);
          expect(body['input'], prompt);
          expect(body['max_output_tokens'], 128);
          response.write(
            jsonEncode({
              'model': name,
              'status': 'completed',
              'output': [
                {
                  'type': 'message',
                  'status': 'completed',
                  'role': 'assistant',
                  'content': [
                    {'type': 'output_text', 'text': 'isolated'},
                  ],
                },
              ],
            }),
          );
        } else {
          expect(body['messages'], [
            {'role': 'user', 'content': prompt},
          ]);
          if (path == '/v1/chat/completions') {
            expect(body['max_tokens'], 128);
            response.write(
              jsonEncode({
                'model': name,
                'choices': [
                  {'message': message, 'finish_reason': 'stop'},
                ],
              }),
            );
          } else {
            expect(path, '/api/chat');
            expect(body['options']['num_predict'], 128);
            if (mode == 'lost') {
              response.statusCode = 503;
            } else if (mode == 'wait') {
              started.complete();
              await release.future;
            } else {
              response.write(
                jsonEncode({
                  'model': name,
                  'done': true,
                  'message': message,
                  'done_reason': 'stop',
                  'eval_count': 3,
                }),
              );
            }
          }
        }
      }
      await response.close();
    });
    Matcher error(String code) =>
        throwsA(isA<BridgeError>().having((e) => e.code, 'code', code));
    Future<LoopbackReview> prepare(String protocol) async {
      final list = await api.discover(server.port, protocol);
      final r = list.single;
      expect(r.protocol, protocol);
      expect(r.needsApproval, isTrue);
      expect(r.permitsReferences, isFalse);
      expect(r.model, name);
      return api.reviewService(r.id, prompt, 128);
    }

    for (final p in ['chat_completions', 'responses', 'ollama_chat']) {
      final before = posts.length;
      final r = await prepare(p);
      expect(posts, hasLength(before));
      final answer = await api.sendService(r);
      expect(answer.requestId, r.requestId);
      expect(answer.route, r.route);
      expect(answer.text, 'isolated');
      expect(answer.outputTokens, p == 'ollama_chat' ? 3 : null);
      await expectLater(api.sendService(r), error('ROUTE_CHANGED'));
      expect(posts, hasLength(before + 1));
    }
    expect(catalog, [
      '/v1/models',
      '/v1/models',
      '/v1/models',
      '/v1/models',
      '/api/tags',
      '/api/tags',
    ]);
    expect(posts, ['/v1/chat/completions', '/v1/responses', '/api/chat']);
    final cancelled = await prepare('ollama_chat');
    await api.stopService(cancelled.requestId);
    await expectLater(api.sendService(cancelled), error('ROUTE_CHANGED'));
    final stale = await prepare('ollama_chat');
    mode = 'changed';
    await expectLater(api.sendService(stale), error('ROUTE_CHANGED'));
    mode = 'redirect';
    await expectLater(
      api.discover(server.port, 'responses'),
      error('ROUTE_PROTOCOL'),
    );
    expect(catalog, isNot(contains('/elsewhere')));
    expect(posts, hasLength(3));
    mode = 'lost';
    final lost = await prepare('ollama_chat');
    await expectLater(api.sendService(lost), error('ROUTE_PROTOCOL'));
    await expectLater(api.sendService(lost), error('ROUTE_CHANGED'));
    expect(posts, hasLength(4));
    mode = 'wait';
    final active = await prepare('ollama_chat');
    final done = expectLater(api.sendService(active), error('CHAT_CANCELLED'));
    await started.future.timeout(const Duration(seconds: 5));
    await api.stopService(active.requestId);
    await done.timeout(const Duration(seconds: 5));
    release.complete();
    expect(posts, hasLength(5));
  });
}

void registerLoopback(ChatGateway Function() get, int port) {
  for (final p in ['chat_completions', 'responses']) {
    test(
      'temporary CPU llama.cpp 0.5B answers via $p after approval',
      () async {
        final api = get();
        final item = (await api.discover(port, p)).single;
        expect(item.model, 'orange-test-05b');
        final r = await api.reviewService(
          item.id,
          'Repeat this code and nothing else: 28541',
          64,
        );
        expect(r.route, item);
        final answer = await api.sendService(r);
        expect(answer.requestId, r.requestId);
        expect(answer.route, item);
        expect(answer.text, contains('28541'));
        expect(answer.outputTokens, inInclusiveRange(1, 64));
        await expectLater(
          api.sendService(r),
          throwsA(
            isA<BridgeError>().having((e) => e.code, 'code', 'ROUTE_CHANGED'),
          ),
        );
      },
    );
  }
}
