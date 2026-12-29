import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_search.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String h, project;
  late Directory tmp;
  late host.HostWorkspaceRef scope;
  File source(String name) => File('${tmp.path}/sample/$name');
  Future<StudioSymbolIndex> findSymbol(String language) => indexStudioSymbols(
    handle: h,
    projectId: project,
    scope: scope,
    directory: '.',
    language: language,
    symbol: 'total',
  );
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GOAL_BRIDGE']!,
      ),
    );
    tmp = await Directory('/private/tmp').createTemp('oa-index-');
    h = (await openPersonalProfile('${tmp.path}/profile')).handle;
    for (final file in {
      'src/net.rs': 'pub fn total(n: i32) -> i32 { n }',
      'lib/net.dart': 'int total(int n) => n;',
      'src/net.py':
          'from .tax import rate\n# total\ndef total(n):\n    return n * rate',
      'tests/test_net.py': 'from src.net import total\nassert total(3) == 9',
      'src/net.ts': "import { rate } from './tax';\n// total\nexport const total = (n:number) => rate * n;",
      'tests/net.test.ts':
          "import { total } from '../src/net';\nassert.equal(total(3), 9);",
      'node_modules/ignored.ts': 'total(5);',
      '.venv/hidden.py': 'total(4)',
      'venv/skip.py': 'total(6)',
      'notes.txt': 'total(7)',
    }.entries) {
      source(file.key).createSync(recursive: true);
      source(file.key).writeAsStringSync(file.value);
    }
    final grant = await host.authorizeWorkspace(
      handle: h,
      requestId: 'test-source-index',
      selectedDirectory: '${tmp.path}/sample',
    );
    scope = host.HostWorkspaceRef(
      workspaceId: grant.workspaceId,
      permissionVersion: grant.permissionVersion,
      sessionToken: grant.sessionToken!,
    );
    project = await createStudioProject(
      handle: h,
      title: '索引试用',
      workspace: scope,
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: h);
    await tmp.delete(recursive: true);
  });

  test('a large project finds an indirectly exported symbol and rejects a changed intermediary', () async {
    final folder = Directory('${tmp.path}/large')..createSync();
    File write(String path, String text) {
      final file = File('${folder.path}/$path')..createSync(recursive: true);
      file.writeAsStringSync(text);
      return file;
    }

    write('pubspec.yaml', 'name: catalog\n');
    write('lib/core/cost.dart', 'int invoiceTotal(int v) => v * 3;\n');
    final barrel = write(
      'lib/catalog.dart',
      "export 'core/cost.dart';\nexport 'cycle.dart';\n",
    );
    write('lib/cycle.dart', "export 'catalog.dart';\n");
    for (var i = 0; i < 120; i++) {
      write('lib/unrelated/item$i.dart', 'int other$i()=> $i;\n');
    }
    write(
      'test/price_test.dart',
      "import 'package:catalog/catalog.dart';\nvoid main(){assert(invoiceTotal(2)==6);}\n",
    );
    write(
      'test/other_test.dart',
      "import 'package:other/core/cost.dart';\nvoid main(){}\n",
    );
    final grant = await host.authorizeWorkspace(
      handle: h,
      requestId: 'large-index',
      selectedDirectory: folder.path,
    );
    final access = host.HostWorkspaceRef(
      workspaceId: grant.workspaceId,
      permissionVersion: grant.permissionVersion,
      sessionToken: grant.sessionToken!,
    );
    final id = await createStudioProject(
      handle: h,
      title: 'Large package',
      workspace: access,
    );
    Future<List<String>> suggest() =>
        suggestStudioTests(handle: h, projectId: id, scope: access);
    Future<StudioSymbolIndex> scan() => indexStudioSymbols(
      handle: h,
      projectId: id,
      scope: access,
      directory: 'lib',
      language: 'dart',
      symbol: 'invoiceTotal',
    );
    final snapshot = await scan();
    expect(snapshot.matches.files, 123);
    expect(await suggest(), ['test/price_test.dart']);
    barrel.writeAsStringSync("export 'cycle.dart';\n");
    await expectLater(suggest(), throwsA(isA<host.BridgeError>()));
    final updated = await scan();
    expect(updated.snapshot, isNot(snapshot.snapshot));
    expect(updated.reused, 122);
    expect(await suggest(), isEmpty);
  });
  testWidgets(
    'four language source lookup, test and import pivots, invalidation and revocation',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(980, 840);
      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> search() async {
        await t.tap(key('repo-search'));
        await t.pump();
        final start = Stopwatch()..start();
        while (key('repo-match-0').evaluate().isEmpty) {
          if (start.elapsed > const Duration(seconds: 10)) {
            fail(
              'source search timed out: ${t.widgetList<Text>(find.byType(Text)).map((e) => e.data)}',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      try {
        await t.runAsync(() async {
          for (final item in {
            'rust': 'src/net.rs',
            'dart': 'lib/net.dart',
          }.entries) {
            final row = await findSymbol(item.key);
            expect(row.matches.hits.single.path, item.value);
            expect(sourceHint(row.matches.hits.single, 'total'), '声明线索');
          }
          for (final lang in ['python', 'typescript']) {
            final page = await findSymbol(lang);
            expect(page.matches.files, 2);
            expect(page.matches.hits, hasLength(3));
            expect(page.imports, hasLength(2));
            expect(
              page.matches.hits.any(
                (s) =>
                    s.excerpt.trimLeft().startsWith('//') ||
                    s.excerpt.trimLeft().startsWith('#'),
              ),
              isFalse,
            );
            final cached = await findSymbol(lang);
            expect(cached.reused, 2);
            expect(cached.snapshot, page.snapshot);
          }
        });
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StudioSearchDialog(
                handle: h,
                projectId: project,
                scope: scope,
                authorized: () => true,
              ),
            ),
          ),
        );
        await t.enterText(key('repo-query'), 'total');
        for (final pair in {'Python 符号': 'py', 'TypeScript 符号': 'ts'}.entries) {
          await t.tap(key('repo-language'));
          await t.pumpAndSettle();
          await t.tap(find.text(pair.key).last);
          await t.pumpAndSettle();
          expect(key('repo-match-0'), findsNothing);
          await search();
          expect(find.text('src/net.${pair.value}:3'), findsOneWidget);
          expect(find.textContaining('声明线索'), findsOneWidget);
          await t.tap(key('repo-switch-tests'));
          await t.pumpAndSettle();
          expect(find.textContaining('tests/'), findsNWidgets(2));
          expect(find.textContaining('src/net.${pair.value}:3'), findsNothing);
          await t.tap(key('repo-switch-imports'));
          await t.pumpAndSettle();
          expect(find.textContaining('导入线索'), findsNWidgets(2));
        }
        await t.runAsync(() async {
          final previous = await findSymbol('typescript');
          final changed = previous.matches.hits.firstWhere(
            (r) => r.path == 'src/net.ts',
          );
          source('src/net.ts')
              .writeAsStringSync('export const total = () => 11;');
          await expectLater(
            readStudioSource(
              handle: h,
              projectId: project,
              scope: scope,
              hit: changed,
            ),
            throwsA(isA<host.BridgeError>()),
          );
          final current = await findSymbol('typescript');
          expect(current.reused, 1);
          expect(current.snapshot, isNot(previous.snapshot));
          await host.revokeWorkspace(
            handle: h,
            workspaceId: scope.workspaceId,
            expectedVersion: scope.permissionVersion,
          );
          await expectLater(
            findSymbol('typescript'),
            throwsA(isA<host.BridgeError>()),
          );
          await expectLater(
            readStudioSource(
              handle: h,
              projectId: project,
              scope: scope,
              hit: current.matches.hits.first,
            ),
            throwsA(isA<host.BridgeError>()),
          );
        });
      } finally {
        await t.pumpWidget(const SizedBox());
        t.view.resetPhysicalSize();
        t.view.resetDevicePixelRatio();
      }
    },
  );
}
