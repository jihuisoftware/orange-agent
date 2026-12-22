import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/bridge_symbol_search.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_search.dart';

void main() {
  const symbol = (rust: 'studio_device_models', dart: 'studioDeviceModels');
  test(
    'bridge names are single identifiers and source roots stay relative',
    () {
      expect(bridgeSymbol(symbol.dart), symbol);
      expect(bridgeSymbol(symbol.rust), symbol);
      expect(bridgeSymbol('project_goal_v2')?.dart, 'projectGoalV2');
      for (final invalid in [
        '',
        '123',
        'foo::bar',
        'foo__bar',
        'fooBar_baz',
        'call()',
        'a' * 129,
      ]) {
        expect(bridgeSymbol(invalid), isNull);
      }
      for (final invalid in [
        '',
        '/repo',
        '../src',
        '.git',
        'a//b',
        'a/../b',
        'a/.env',
        r'a\b',
        '字' * 171,
      ]) {
        expect(validSymbolDirectory(invalid), isFalse);
      }
      expect(validSymbolDirectory('.'), isTrue);
      expect(validSymbolDirectory('apps/desktop/lib'), isTrue);
    },
  );

  test(
    'cancellation and revoked access discard the partial response',
    () async {
      for (final stop in [1, 2]) {
        var calls = 0;
        await expectLater(
          findBridgeSymbol(
            symbol: symbol,
            rust: 'src',
            dart: 'lib',
            active: () => calls < stop,
            search: (dir, pattern, text) async {
              calls++;
              return const StudioSearch(
                hits: [],
                files: 1,
                bytes: '2',
                incomplete: false,
              );
            },
          ),
          throwsStateError,
        );
        expect(calls, stop);
      }
    },
  );

  test(
    'interleave literal hits, filter substrings and report truncation',
    () async {
      final result = await findBridgeSymbol(
        symbol: symbol,
        rust: 'src',
        dart: 'lib',
        active: () => true,
        search: (dir, pattern, text) async {
          expect(pattern, dir == 'src' ? '**/*.rs' : '**/*.dart');
          return StudioSearch(
            hits: List.generate(
              60,
              (i) => StudioMatch(
                path: '$dir/sample',
                sha256: '0' * 64,
                line: i + 1,
                shortened: false,
                excerpt: i == 0
                    ? 'prefix_$text()'
                    : i == 1
                    ? '${text}_suffix'
                    : '$text()',
              ),
            ),
            files: 4,
            bytes: '16',
            incomplete: false,
          );
        },
      );
      expect(result.files, 8);
      expect(result.bytes, '32');
      expect(result.incomplete, isTrue);
      expect(result.hits.length, 60);
      expect(result.hits.first.line, 3);
      expect(result.hits.take(2).map((e) => e.path), [
        'src/sample',
        'lib/sample',
      ]);
    },
  );

  testWidgets(
    'choosing paired lookup keeps scope explicit and never auto searches',
    (t) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StudioSearchDialog(
              handle: 'h',
              projectId: 'p',
              scope: const HostWorkspaceRef(
                workspaceId: 'w',
                permissionVersion: '1',
                sessionToken: 's',
              ),
              authorized: () => true,
            ),
          ),
        ),
      );
      await t.tap(find.byKey(const ValueKey('repo-symbol-mode')));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const ValueKey('repo-query')), symbol.dart);
      await t.pump();
      expect(find.textContaining(symbol.rust), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('repo-search')));
      await t.pumpAndSettle();
      expect(find.textContaining('请填写两个'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
}
