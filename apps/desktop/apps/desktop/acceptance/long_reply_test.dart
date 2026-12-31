// Real 9B only; check-studio-service.py owns the disposable node and grant.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/owned_path.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show closeHost;
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_context.dart';
import 'package:orange_desktop/studio_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('confirmed length stop survives restart, explicit continuation and long budget', () async {
    final env = Platform.environment;
    final root = env['ORANGE_OWNED_FIXTURE']!;
    expect(root, matches(RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$')));
    expect(env['OA_LONG_REPLY'], 'approved');
    final pair = jsonDecode(File('$root/pair.json').readAsStringSync());
    expect(Uri.parse(pair['endpoint']).host, '127.0.0.1');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_OWNED_BRIDGE']!),
    );
    late String h;
    late StudioController c;
    late OwnedDevice peer;
    Future<void> open() async {
      h = (await openPersonalProfile('$root/client')).handle;
      peer = (await listOwnedDevices(handle: h)).single;
      expect(peer.modelSha256, LocalWeights.nine);
      expect(peer.endpoint, pair['endpoint']);
      c = StudioController(ChatGateway(h));
      await c.refresh();
    }

    Future<void> close() async {
      c.dispose();
      await closeHost(handle: h);
    }

    Future<StudioTurn> ask(String question, int limit, int number) async {
      final choices = TurnChoices()
        ..recentSource = 'owned:${peer.peer}:${peer.modelSha256}'
        ..manual = <int>{}
        ..outputLimit = limit;
      await c.sendToDevice(peer, question, choices, path: OwnedPath.lan);
      expect(c.room?.turns.length, number, reason: c.notice);
      final answer = c.room!.turns.last;
      expect(answer.usage!.selection.outputLimit, limit);
      expect(answer.question, question);
      expect(answer.answer.trim(), isNotEmpty);
      expect((await listOwnedTasks(handle: h, peer: peer.peer)).length, number);
      stdout.writeln(
        'CHAT turn=$number limit=$limit partial=${isPartial(answer)} bytes=${utf8.encode(answer.answer).length}',
      );
      return answer;
    }

    await open();
    try {
      expect(c.sessions, isEmpty);
      const question = '依次列出从1到240的全部整数，用英文逗号分隔，不要省略，不要写其他文字。';
      final segment = await ask(question, 64, 1);
      expect(isPartial(segment), isTrue);
      final id = c.room!.head.id;
      await close();
      await open();
      await c.open(id);
      expect(c.room!.turns.single.answer, segment.answer);
      expect(isPartial(c.room!.turns.single), isTrue);
      final next = await ask(continuationText(c.room!.turns.single), 2048, 2);
      expect(isPartial(next), isFalse);
      expect(next.answer, contains('240'));
      final last = await ask('请只返回大写英文单词 ORANGE。', 8192, 3);
      expect(isPartial(last), isFalse);
      expect(last.answer, contains('ORANGE'));
      expect(c.room!.turns.first.answer, segment.answer);
      stdout.writeln(
        'LONG_CHAT 9B=true restored=true limits=64/2048/8192 calls=3',
      );
    } finally {
      await close();
      RustLib.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
