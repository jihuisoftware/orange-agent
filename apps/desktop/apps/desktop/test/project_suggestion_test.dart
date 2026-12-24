import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_suggestion.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

const original = 'int add(int a, int b) => a - b;';
const replacement = 'int add(int a, int b) => a + b;';
const grant = HostWorkspaceRef(
  workspaceId: 'workspace',
  permissionVersion: '1',
  sessionToken: 'session',
);

class Fixture implements RustLibApi {
  int calls = 0;
  String hash = 'original';
  @override
  Future<ModelConnectionView> crateApiHostCurrentModelConnection({
    required String handle,
  }) async => const ModelConnectionView(
    modelId: 'local',
    displayName: 'model',
    contextTokens: 4096,
    verification: 'fixture',
  );
  @override
  Future<String> crateApiChatPrepareLocalChat({required String handle}) async =>
      'req';
  @override
  Future<StudioReferencePlan> crateApiStudioStudioReferences({
    required String handle,
    required String projectId,
    required HostWorkspaceRef scope,
    required List<String> paths,
  }) async {
    expect(paths, ['lib/add.dart']);
    expect(scope, grant);
    return StudioReferencePlan(
      files: [
        StudioAttachment(
          path: paths.single,
          sha256: hash,
          text: original,
          totalBytes: '32',
          truncated: false,
        ),
      ],
      fingerprint: hash,
      usedBytes: 90,
      limitBytes: 3000,
    );
  }

  @override
  Future<String> crateApiStudioSearchStudioReferences({
    required String handle,
    required String projectId,
    required HostWorkspaceRef scope,
    required StudioReferencePlan plan,
    required String requestId,
    required String modelId,
    required String question,
    required String term,
  }) async {
    calls++;
    expect(scope, grant);
    expect(plan.fingerprint, 'original');
    expect(term, original);
    expect(question, contains('sum'));
    return replacement;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected request: ${invocation.memberName}');
}

void main() {
  test(
    'reject ambiguous selection, changed signatures, commentary and directives',
    () {
      expect(repairLines('$original\n$original'), isEmpty);
      expect(repairLines('import "a.dart";'), isEmpty);
      expect(replacementLine(original, replacement), replacement);
      for (final text in [
        original,
        'String add(int a, int b) => "x";',
        '$replacement\nreturn;',
        'Here is the answer: $replacement',
        '$replacement\n// done',
        'int add(int a, int b) => x; y;',
        'int add(int a, int b) => \u202Ex;',
      ]) {
        expect(replacementLine(original, text), isNull);
      }
    },
  );
  for (final change in [false, true]) {
    testWidgets(
      'requires separate consent, rechecks before drafting (changed=$change)',
      (t) async {
        final api = Fixture();
        RustLib.initMock(api: api);
        addTearDown(RustLib.dispose);
        final drafts = <String>[];
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: LocalRepairSuggestion(
                  handle: 'h',
                  project: 'p',
                  scope: grant,
                  path: 'lib/add.dart',
                  onDraft: (before, after) {
                    expect(before, original);
                    drafts.add(after);
                  },
                ),
              ),
            ),
          ),
        );
        Future<void> tap(String text) async {
          final button = find.text(text);
          await t.ensureVisible(button);
          await t.pumpAndSettle();
          await t.tap(button);
          await t.pumpAndSettle();
        }

        await tap('预览 Codex 修复范围');
        await t.enterText(find.byType(TextField), 'sum');
        await t.pumpAndSettle();
        expect(api.calls, 0);
        await tap('批准本次本机分析');
        expect(api.calls, 1);
        expect(drafts, isEmpty);
        expect(find.text('候选修改 · 尚未测试或写入'), findsOneWidget);
        if (change) api.hash = 'another';
        await tap('填入补丁草稿');
        expect(drafts, change ? isEmpty : [replacement]);
        expect(api.calls, 1);
        await t.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
