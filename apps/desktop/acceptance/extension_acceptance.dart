import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/extensions.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

import 'extensions_ui.dart';

void registerExtensions(String stage, String root, ChatGateway Function() api) {
  final ports = jsonDecode(File('$root/mcp.json').readAsStringSync());
  String handle() => api().handle;
  Matcher refused([String? code]) => throwsA(
    code == null
        ? isA<BridgeError>()
        : isA<BridgeError>().having((e) => e.code, 'code', code),
  );
  Future<List<ExtensionPlugin>> plugins() => listExtensions(handle: handle());
  Future<void> change(ExtensionPlugin p, String action) => changeExtension(
    handle: handle(),
    pin: p.tool.pin,
    revision: p.revision,
    action: action,
  );
  Future<ExtensionPlugin> enable(ExtensionTool t) async {
    final installed = await installExtension(handle: handle(), pin: t.pin);
    expect(installed.enabled, isFalse);
    await change(installed, 'enable');
    return (await plugins()).singleWhere((p) => p.tool.pin == t.pin);
  }

  Future<ExtensionReview> review(
    ExtensionPlugin p,
    Map<String, dynamic> args, [
    List<int> bytes = const [],
  ]) => reviewExtensionCall(
    handle: handle(),
    pin: p.tool.pin,
    revision: p.revision,
    arguments: jsonEncode(args),
    bytes: bytes,
  );
  Future<ExtensionAnswer> send(ExtensionReview r) =>
      confirmExtensionCall(handle: handle(), id: r.id, digest: r.digest);
  Future<List<ExtensionEvent>> events(ExtensionPlugin p) =>
      extensionHistory(handle: handle(), pin: p.tool.pin);
  if (stage == 'extension-create') {
    test('paginated discovery, model draft, explicit approval, result and pinned skill', () async {
      final tools = await discoverExtensions(
        handle: handle(),
        port: ports['tool'],
      );
      expect(tools.map((t) => t.name), [
        'text_metrics',
        'csv_profile',
        'markdown_tasks',
        'calendar_events',
        'png_info',
        'wav_clip',
      ]);
      expect(await plugins(), isEmpty);
      final metric = await enable(tools.first);
      await expectLater(
        installExtension(handle: handle(), pin: tools.first.pin),
        refused('MCP_INSTALL_CONFLICT'),
      );
      final model = await api().localModel();
      final marker = 'ORANGE_${Random.secure().nextInt(100000)}';
      final draft = await draftExtensionInput(
        handle: handle(),
        pin: metric.tool.pin,
        revision: metric.revision,
        field: 'text',
        task: 'Repeat this exact code without commentary: $marker',
        requestId: await api().prepareLocal(),
        modelId: model.modelId,
      );
      expect(draft, contains(marker));
      expect(await events(metric), isEmpty);
      final r = await review(metric, {'text': draft});
      expect(jsonDecode(r.arguments), {'text': draft});
      expect(await events(metric), isEmpty);
      final result = await send(r);
      expect(
        jsonDecode(result.structured!)['bytes'],
        utf8.encode(draft).length,
      );
      await expectLater(send(r), refused('MCP_CHANGED'));
      expect((await events(metric)).single.state, 'completed');
      Future<LocalSkillChoice> selected() async =>
          (await listLocalSkills(handle: handle()))
              .singleWhere((s) => s.skillId == 'orange.text-summary');
      final summary = await selected();
      expect(summary.tools, isEmpty);
      Future<String> toggle(LocalSkillChoice s, bool enabled) =>
          setLocalSkillEnabled(
            handle: handle(),
            skillId: s.skillId,
            version: s.version,
            digest: s.digest,
            expectedRevision: s.revision,
            enabled: enabled,
          );
      if (!summary.enabled) await toggle(summary, true);
      final active = await selected();
      Future<String> summarize(String id) => summarizeExtensionOutput(
        handle: handle(),
        id: result.id,
        skillDigest: active.digest,
        skillRevision: active.revision,
        requestId: id,
        modelId: model.modelId,
      );
      final answer = await summarize(await api().prepareLocal());
      expect(answer.trim(), isNotEmpty);
      await toggle(active, false);
      final blocked = await api().prepareLocal();
      await expectLater(summarize(blocked), refused('MCP_SKILL'));
      await api().cancelLocal(blocked);
      expect(await events(metric), hasLength(1));
      debugPrint(
        'MCP_DRAFT model=0.5B previewInert=true toolCalls=1 skillRevoked=true',
      );
      for (final t in tools.skip(1)) {
        final p = await enable(t);
        switch (t.name) {
          case 'csv_profile':
            final answer = await send(
              await review(p, {'csv': 'code,name\n1,Orange\n2,\n'}),
            );
            expect(jsonDecode(answer.structured!), {
              'rows': 2,
              'headers': ['code', 'name'],
              'empty': [0, 1],
            });
            await expectLater(
              send(await review(p, {'csv': 'a,b\n1'})),
              refused('MCP_TOOL_ERROR'),
            );
            expect((await events(p)).first.state, 'tool_error');
          case 'markdown_tasks':
            final answer = await send(
              await review(p, {
                'markdown': '- [ ] tea\n- [x] water\n~~~\n- [ ] ignore\n~~~',
              }),
            );
            expect(jsonDecode(answer.structured!), {
              'open': ['tea'],
              'done': 1,
            });
          case 'calendar_events':
            final answer = await send(
              await review(p, {
                'calendar': 'BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nSUMMARY:Orange demo\r\nDTSTART:20261215T090000Z\r\nEND:VEVENT\r\nEND:VCALENDAR',
              }),
            );
            expect(
              jsonDecode(answer.structured!)['events'].single['title'],
              'Orange demo',
            );
          case 'png_info':
            final png = base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAAD0lEQVR4nGMQVDJ2CU0DAAO/AWZ9jOJjAAAAAElFTkSuQmCC',
            );
            await expectLater(
              review(p, {'media_base64': base64Encode(png)}, png),
              refused(),
            );
            final checked = await review(p, {}, png);
            expect(checked.media!.width, 2);
            final answer = await send(checked);
            expect(answer.bytes, png);
            expect(answer.media!.height, 1);
            expect(answer.media!.sha256, checked.media!.sha256);
          case 'wav_clip':
            final wav = File('$root/clip.wav').readAsBytesSync();
            await expectLater(review(p, {}, [1, 2, 3]), refused());
            final checked = await review(p, {
              'start_ms': 100,
              'length_ms': 125,
            }, wav);
            final answer = await send(checked);
            expect(answer.media!.durationMs, 125);
            expect(answer.bytes.length, 2044);
            expect(answer.bytes.sublist(44), wav.sublist(1644, 3644));
            expect(jsonDecode(answer.structured!)['peak'], 8192);
            expect(answer.media!.sha256, isNot(checked.media!.sha256));
        }
      }
      debugPrint(
        'MCP_DATA csv=true calendar=true markdown=true png=true wavClip=125ms',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
    if (ports['sdk'] != null) {
      test('independent FastMCP SDK service and SSE sessions', () async {
        final tools = await discoverExtensions(
          handle: handle(),
          port: ports['sdk'],
        );
        final p = await enable(tools.single);
        expect(p.tool.name, 'word_total');
        final result = await send(
          await review(p, {'sentence': 'A real MCP service'}),
        );
        expect(result.text, contains('4'));
        expect(result.structured, isNotNull);
        await change(p, 'disable');
        await change(
          (await plugins()).singleWhere((v) => v.tool.pin == p.tool.pin),
          'remove',
        );
        debugPrint(
          'MCP_INTEROP pythonSDK=1.26.0 streaming=true structured=true',
        );
      });
    }
    test('definition drift, lost response, malformed result and in-flight withdrawal', () async {
      final mode = File('$root/mode');
      final log = File('$root/calls');
      Future<List<ExtensionTool>> discover() =>
          discoverExtensions(handle: handle(), port: ports['fault']);
      mode.writeAsStringSync('redirect');
      await expectLater(discover(), refused());
      mode.writeAsStringSync('normal');
      final p = await enable((await discover()).single);
      await expectLater(
        review(p, {'text': 'ok', 'surprise': true}),
        refused('MCP_ARGUMENTS'),
      );
      final stale = await review(p, {'text': 'drift'});
      mode.writeAsStringSync('drift');
      await expectLater(send(stale), refused('MCP_CHANGED'));
      expect(log.readAsLinesSync(), isEmpty);
      for (final fault in ['drop', 'bad']) {
        mode.writeAsStringSync(fault);
        final r = await review(p, {'text': fault});
        await expectLater(send(r), refused('MCP_UNCONFIRMED'));
        await expectLater(send(r), refused('MCP_CHANGED'));
      }
      expect(log.readAsLinesSync(), ['drop', 'bad']);
      mode.writeAsStringSync('delayed');
      final next = await review(p, {'text': 'later'});
      final callback = expectLater(send(next), refused());
      for (int i = 0; i < 80 && log.readAsLinesSync().length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(log.readAsLinesSync(), ['drop', 'bad', 'delayed']);
      await change(p, 'disable');
      await callback;
      expect((await events(p)).map((e) => e.state), [
        'unknown',
        'unknown',
        'unknown',
      ]);
      debugPrint('MCP_FAULTS driftCalls=0 automaticRetries=0 lateResults=0');
    });
    return;
  }
  test(
    'cold reopen never replays and re-enabling cannot revive earlier approvals',
    () async {
      final items = await plugins();
      expect(items, hasLength(7));
      final p = items.singleWhere(
        (p) => p.tool.port == ports['tool'] && p.tool.name == 'text_metrics',
      );
      final delayed = items.singleWhere((p) => p.tool.port == ports['fault']);
      expect(delayed.enabled, isFalse);
      expect(await events(delayed), hasLength(3));
      expect(File('$root/calls').readAsLinesSync(), ['drop', 'bad', 'delayed']);
      final ticket = await review(p, {'text': 'must not send'});
      await change(p, 'disable');
      await expectLater(change(p, 'enable'), refused('MCP_CHANGED'));
      final off = (await plugins()).singleWhere(
        (v) => v.tool.pin == p.tool.pin,
      );
      await change(off, 'enable');
      await expectLater(send(ticket), refused('MCP_CHANGED'));
      expect(await events(p), hasLength(1));
      for (final item in await plugins()) {
        if (item.enabled) await change(item, 'disable');
        final disabled = (await plugins()).singleWhere(
          (v) => v.tool.pin == item.tool.pin,
        );
        await change(disabled, 'remove');
      }
      expect(await plugins(), isEmpty);
      debugPrint('MCP_RESTART registrations=7 newCalls=0 removed=7');
    },
  );
  test('reviewed replacement resets grants and keeps unknown operations attributed', () async {
    final mode = File('$root/mode'), log = File('$root/calls');
    Future<ExtensionTool> inspect() async => (await discoverExtensions(
      handle: handle(),
      port: ports['fault'],
    )).single;
    mode.writeAsStringSync('normal');
    final old = await enable(await inspect());
    final first = await send(await review(old, {'text': 'approved sample'}));
    Future<String> read() => readExtensionSource(
      handle: handle(),
      id: first.id,
      pin: first.pin,
      revision: first.revision,
    );
    expect(await read(), first.text);
    mode.writeAsStringSync('drift');
    await expectLater(read(), refused('MCP_CHANGED'));
    mode.writeAsStringSync('drop');
    await expectLater(
      send(await review(old, {'text': 'uncertain'})),
      refused('MCP_UNCONFIRMED'),
    );
    final ticket = await review(old, {'text': 'do not execute'});
    mode.writeAsStringSync('drift');
    final next = await inspect();
    Future<ExtensionPlugin> update() => replaceExtension(
      handle: handle(),
      previousPin: old.tool.pin,
      previousRevision: old.revision,
      pin: next.pin,
    );
    mode.writeAsStringSync('normal');
    await expectLater(update(), refused('MCP_CHANGED'));
    expect((await plugins()).single, old);
    mode.writeAsStringSync('drift');
    final applied = await update();
    expect(applied.enabled, isFalse);
    expect(applied.revision, isNot(old.revision));
    expect(applied.tool.pin, next.pin);
    await expectLater(update(), refused('MCP_CHANGED'));
    await expectLater(send(ticket), refused('MCP_CHANGED'));
    await expectLater(
      review(applied, {'text': 'disabled'}),
      refused('MCP_CHANGED'),
    );
    final history = await events(applied);
    expect(history.map((r) => r.state), ['unknown', 'completed']);
    expect(history.every((r) => r.pin == old.tool.pin), isTrue);
    expect(log.readAsLinesSync().skip(3), ['normal', 'drop']);
    await change(applied, 'remove');
    mode.writeAsStringSync('normal');
    expect(await plugins(), isEmpty);
    debugPrint(
      'MCP_UPDATE driftDenied=true oldGrantRejected=true preservedUnknown=true disabled=true calls=2',
    );
  });
  registerExtensionsUi(api, ports['tool'] as int);
  registerExtensionsUi(api, ports['pair-ui'] as int, pairingRoot: root);
  test('a private session never becomes an anonymous tool', () async {
    final port = ports['pair-api'] as int;
    final code = terminalCode(root, 'pair-api');
    Future<int> pair(String id, String body) =>
        connectExtensionSession(handle: handle(), ticket: id, code: body);
    String altered(int part) {
      final pieces = code.split('.');
      pieces[part] =
          (pieces[part][0] == 'A' ? 'B' : 'A') + pieces[part].substring(1);
      return pieces.join('.');
    }

    final old = await beginExtensionPairing(handle: handle());
    final id = await beginExtensionPairing(handle: handle());
    await expectLater(pair(old, code), refused('MCP_PAIRING'));
    await expectLater(pair(id, altered(3)), refused('MCP_PAIRING'));
    await expectLater(pair(id, altered(4)), refused('MCP_PAIRING'));
    expect(await pair(id, code), port);
    await expectLater(pair(id, code), refused('MCP_PAIRING'));
    await expectLater(
      disconnectExtensionSession(handle: handle(), ticket: old),
      refused('MCP_CHANGED'),
    );
    await checkExtensionSession(handle: handle(), ticket: id);
    final tools = await discoverExtensions(handle: handle(), port: port);
    expect(tools, hasLength(6));
    final p = await enable(tools.firstWhere((t) => t.name == 'text_metrics'));
    final review1 = await review(p, {'text': 'paired-only-marker'});
    final answer = await send(review1);
    expect(jsonDecode(answer.structured!)['bytes'], 18);
    await expectLater(send(review1), refused('MCP_CHANGED'));
    File('$root/mode').writeAsStringSync('normal');
    await discoverExtensions(handle: handle(), port: ports['fault']);
    final earlier = await review(p, {'text': 'must not send to new process'});
    File('$root/restart-tools').createSync();
    final end = DateTime.now().add(const Duration(seconds: 18));
    while (!File('$root/new-terminal').existsSync()) {
      if (DateTime.now().isAfter(end)) fail('replacement unavailable');
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    await expectLater(send(earlier), refused('MCP_OFFLINE'));
    await expectLater(
      checkExtensionSession(handle: handle(), ticket: id),
      refused('MCP_PAIRING'),
    );
    await expectLater(
      review(p, {'text': 'must not send'}),
      refused('MCP_PAIRING'),
    );
    expect(await events(p), hasLength(1));
    final replacement = await beginExtensionPairing(handle: handle());
    expect(await pair(replacement, terminalCode(root, 'pair-again')), port);
    await expectLater(send(earlier), refused('MCP_CHANGED'));
    await expectLater(
      disconnectExtensionSession(handle: handle(), ticket: id),
      refused('MCP_CHANGED'),
    );
    await checkExtensionSession(handle: handle(), ticket: replacement);
    final updated = await send(await review(p, {'text': '橙'}));
    expect(jsonDecode(updated.structured!)['bytes'], 3);
    debugPrint(
      'MCP_REBIND samePort=true oldCertDenied=true oldApprovalDenied=true freshApproval=true',
    );
    final pending = await review(p, {'text': 'must not send'});
    expect(
      await disconnectExtensionSession(handle: handle(), ticket: replacement),
      isTrue,
    );
    await expectLater(send(pending), refused('MCP_CHANGED'));
    await expectLater(
      review(p, {'text': 'must not send'}),
      refused('MCP_PAIRING'),
    );
    expect(await events(p), hasLength(2));
    await change(p, 'disable');
    await change((await plugins()).single, 'remove');
    debugPrint(
      'MCP_PAIR verified=true wrongCodeDenied=true wrongPinDenied=true isolated=true staleDenied=true calls=2',
    );
  });
}
