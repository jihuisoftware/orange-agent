// Production FRB + actor + SQLite. The injected reader has no transport.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/research/reader.dart';
import 'package:orange_desktop/research/reading_work.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_tools.dart';

String hash(String s) => sha256.convert(utf8.encode(s)).toString();

class _Reader extends ResearchClient {
  final visits = <Uri>[];
  bool drop = false;
  @override
  Future<ReadingPage> open(Uri url) async {
    visits.add(url);
    if (drop) throw const SocketException('lost');
    final text = 'score 37 ${url.host}';
    return ReadingPage.snapshot(
      name: url.host,
      text: text,
      digest: hash(text),
      url: url,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String h;
  Future<void> start() async {
    h = (await openPersonalProfile('${root.path}/profile')).handle;
  }

  setUpAll(() async {
    root = await Directory('/private/tmp').createTemp('oa-step-');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GOAL_BRIDGE']!,
      ),
    );
    await start();
  });
  tearDownAll(() async {
    await closeHost(handle: h);
    RustLib.dispose();
    await root.delete(recursive: true);
  });
  Future<StudioToolScope> makeSession(
    String text, [
    String project = 'personal',
  ]) async {
    final room = await checkpointStudioEditor(
      handle: h,
      projectId: project,
      draft: text,
      preferences: const StudioPreferences(
        localProfile: 'current',
        protocol: 'chat_completions',
        outputLimit: 256,
        recentDevice: false,
      ),
    );
    final p = (await studioProjects(handle: h))
        .singleWhere((row) => row.id == project);
    return toolScope(p, room.head);
  }

  final denied = throwsA(isA<BridgeError>());
  test(
    'address approval, restore, unknown across restart and list changes',
    () async {
      final scope = await makeSession('Collect public sources');
      final urls = [
        Uri.parse('https://dart.dev/language'),
        Uri.parse('https://docs.python.org/3/'),
      ];
      final reader = _Reader();
      final approvals = <int>[];
      final cached = <Uri, String>{};
      Future<void> run({int? stop}) => runReadingWork(
        handle: h,
        scope: scope,
        addresses: urls,
        cached: cached,
        client: reader,
        current: () => true,
        verify: () async => true,
        approve: (_, n, restore) async {
          approvals.add(n);
          return n != stop;
        },
        receive: (page) => cached[page.url!] = page.digest,
      );
      await run(stop: 2);
      expect(reader.visits, [urls.first]);
      expect(approvals, [1, 2]);
      reader.drop = true;
      await expectLater(run(), throwsFormatException);
      expect(approvals, [1, 2, 2]);
      expect(reader.visits, urls);
      await closeHost(handle: h);
      await start();
      await expectLater(run(), throwsFormatException);
      expect(reader.visits, urls);
      expect(approvals, [1, 2, 2]);
      final target = hash(urls.last.toString());
      final unknown = await studioResearchStep(
        handle: h,
        scope: scope,
        targets: [target],
        snapshots: [''],
      );
      expect(unknown.action, 'unknown');
      final pending = await studioTaskRecovery(
        handle: h,
        projectId: scope.projectId,
        revision: scope.projectRevision,
      );
      final entry = pending.tools.singleWhere((t) => t.kind == 'research_read');
      expect(entry.state, 'unknown');
      expect(entry.head?.id, scope.sessionId);
      expect(entry.id, isNot(target));
      await expectLater(
        reserveResearchStep(
          handle: h,
          scope: scope,
          targets: [target],
          snapshots: [''],
          revision: unknown.revision,
          approved: target,
        ),
        denied,
      );
      final first = hash(urls.first.toString());
      final restore = await studioResearchStep(
        handle: h,
        scope: scope,
        targets: [first],
        snapshots: [''],
      );
      expect(restore.action, 'restore');
      await expectLater(
        studioResearchStep(
          handle: h,
          scope: scope,
          targets: [first],
          snapshots: [hash('drift')],
        ),
        denied,
      );
      await expectLater(
        reserveResearchStep(
          handle: h,
          scope: scope,
          targets: [first],
          snapshots: [''],
          revision: restore.revision,
          approved: target,
        ),
        denied,
      );
      expect(reader.visits, urls);
    },
  );

  test('exact projection reuse, invalid corrected sheet, changed values and lost save acknowledgement', () async {
    final scope = await makeSession('Review sales');
    Map<String, dynamic> table(String name, String amount) => {
      'name': '$name.csv',
      'sheet': 'CSV',
      'calendar': 'csv',
      'digest': hash(name),
      'hidden_rows': 0,
      'hidden_columns': 0,
      'mapping': {'group': 'region', 'amount': 'net'},
      'rows': [
        {'row': 2, 'group': 'north', 'amount': amount},
      ],
    };
    Future<StudioSalesAnalysis> calculate(String b, {SalesOutput? output}) =>
        analyzeStudioSales(
          handle: h,
          scope: scope,
          tablesJson: jsonEncode([table('a', '10.000001'), table('b', b)]),
          reserve: output,
        );
    final bad = await calculate('not a number');
    expect(bad.source, 1);
    expect(bad.report, isNull);
    await closeHost(handle: h);
    await start();
    final repaired = await calculate('2.2');
    expect(repaired.reusedSources, 1);
    expect(jsonDecode(repaired.report!)['totals']['net'], '12.200001');
    final revised = await calculate('2.3');
    expect(revised.reusedSources, 1);
    expect(jsonDecode(revised.report!)['totals']['net'], '12.300001');
    final proof = SalesOutput(
      report: hash(revised.report!),
      xlsx: hash('xlsx'),
      docx: hash('docx'),
    );
    await expectLater(calculate('2.2', output: proof), denied);
    expect(await studioSalesDeliveries(handle: h, scope: scope), isEmpty);
    expect((await calculate('2.3', output: proof)).reusedSources, 2);
    await expectLater(calculate('2.3', output: proof), denied);
    expect(
      (await studioSalesDeliveries(handle: h, scope: scope)).single.confirmed,
      isFalse,
    );
    await confirmSalesDelivery(handle: h, scope: scope, output: proof);
    expect(
      (await studioSalesDeliveries(handle: h, scope: scope)).single.confirmed,
      isTrue,
    );
  });

  test('only one reservation, exact session, live workspace and matching observation', () async {
    final dir = await Directory('${root.path}/authorized').create();
    final w = await authorizeWorkspace(
      handle: h,
      requestId: 'work-scope',
      selectedDirectory: dir.path,
    );
    final project = await createStudioProject(
      handle: h,
      title: 'Sources',
      workspace: HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      ),
    );
    final other = await makeSession('another');
    final scope = await makeSession('Compare', project);
    final targets = [hash('address')];
    Future<StudioWorkStep> load() => studioResearchStep(
      handle: h,
      scope: scope,
      targets: targets,
      snapshots: [''],
    );
    final initial = await load();
    Future<String> reserve() => reserveResearchStep(
      handle: h,
      scope: scope,
      targets: targets,
      snapshots: [''],
      revision: initial.revision,
      approved: targets.single,
    );
    final token = await reserve();
    await expectLater(reserve(), denied);
    Future<void> observe(StudioToolScope source, String address) =>
        observeResearchStep(
          handle: h,
          scope: source,
          ticket: token,
          target: address,
          digest: hash('article'),
        );
    await expectLater(observe(other, targets.single), denied);
    await expectLater(observe(scope, hash('wrong')), denied);
    expect((await load()).action, 'unknown');
    await observe(scope, targets.single);
    await expectLater(observe(scope, targets.single), denied);
    await expectLater(reserve(), denied);
    final reviewed = await studioResearchStep(
      handle: h,
      scope: scope,
      targets: targets,
      snapshots: [hash('article')],
    );
    expect(reviewed.action, 'review');
    await revokeWorkspace(
      handle: h,
      workspaceId: w.workspaceId,
      expectedVersion: w.permissionVersion,
    );
    await expectLater(load(), denied);
  });
}
