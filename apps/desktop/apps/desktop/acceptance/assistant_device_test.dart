// Isolated 9B test only, run by check-studio-service.py --assistant.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/assistant_model.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/owned_path.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('one private 9B proposal executes a scoped, local, read-only tool', () async {
    final env = Platform.environment, home = env['ORANGE_OWNED_FIXTURE']!;
    expect(home, matches(RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$')));
    expect(env['OA_ASSISTANT'], 'approved');
    final config = jsonDecode(File('$home/pair.json').readAsStringSync());
    expect(Uri.parse(config['endpoint']).host, '127.0.0.1');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_OWNED_BRIDGE']!),
    );
    final h = (await openPersonalProfile('$home/client')).handle;
    try {
      final peer = (await listOwnedDevices(handle: h)).single;
      expect(peer.modelSha256, LocalWeights.nine);
      expect(peer.endpoint, config['endpoint']);
      final p = (await studioProjects(handle: h)).single;
      final scope = StudioToolScope(
        projectId: p.id,
        projectRevision: p.revision,
      );
      final runner = AssistantModel(
        ChatGateway(h),
        title: '9B',
        device: peer,
        path: OwnedPath.lan,
      );
      final prompt = planningMessage(
        '查一下这个项目里有几条会话和几份已确认的销售报告，仅做数量统计。',
        folder: false,
        desktop: true,
        code: false,
      );
      final raw = await runner.ask(
        prompt,
        live: () => true,
        check: () => validateStudioToolScope(handle: h, scope: scope),
      );
      stdout.writeln(
        'PLAN_SHAPE chars=${raw.length} object=${raw.trim().startsWith("{")} database=${raw.contains("database")} query=${raw.contains("query")}',
      );
      final plan = await planStudioActions(
        handle: h,
        scope: scope,
        proposal: raw,
      );
      expect(plan.map((s) => s.tool), ['database']);
      final row = (await queryStudioSources(
        handle: h,
        scope: scope,
        kind: plan.single.tool,
        term: plan.single.query,
      )).single;
      expect(row.body, contains('可用会话 0 个'));
      expect((await listOwnedTasks(handle: h, peer: peer.peer)).length, 1);
      stdout.writeln('ASSISTANT 9B=true plan=database query=verified calls=1');
    } finally {
      await closeHost(handle: h);
      RustLib.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
