import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/research/sales_table.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/api/gateway.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/studio_tools.dart';
import 'package:orange_desktop/text_goal_session.dart';

// Only model selection is substituted. The platform reader, calculations,
// receipt handling, report writers and independent readback remain real.
class _SalesPlanner extends ChatGateway {
  _SalesPlanner(super.handle);
  int calls = 0;
  @override
  Future<host.ModelConnectionView> localModel() async =>
      const host.ModelConnectionView(
        modelId: 'test',
        displayName: 'fixture',
        contextTokens: 4096,
        verification: 'fixture',
      );
  @override
  Future<String> prepareLocal() async => 'plan';
  @override
  Future<TextReceipt> localRouted(
    String id,
    String model,
    ChatInput value,
    String protocol,
    int limit,
  ) async {
    if (++calls != 1 ||
        !value.wire.contains('请分析销售明细') ||
        value.history.isNotEmpty ||
        value.wire.contains('PRIVATE_')) {
      throw StateError('unexpected planner scope');
    }
    return TextReceipt(
      route: const TextRoute(
        id: 'fixture',
        location: 'managed',
        protocol: 'chat_completions',
        model: 'test',
        backend: 'test',
        endpoint: 'private-ipc',
        identity: 'test',
        maxOutput: 512,
        needsApproval: false,
        permitsReferences: false,
      ),
      requestId: id,
      text: Platform.environment['SALES_PLAN'] == 'yes'
          ? '{"steps":[{"tool":"database"},{"tool":"sales"}]}'
          : '{"steps":[{"tool":"sales"}]}',
      outputLimit: limit,
      elapsedMs: 1,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_SALES_FIXTURE']!;
  final reopen = env['SALES_PHASE'] == 'reopen';
  final word = env['SALES_WORD'] == 'yes';
  final auto = env['SALES_PLAN'] == 'yes';
  final selectionExit = env['SALES_PHASE'] == 'interrupt-select';
  final previewExit = env['SALES_PHASE'] == 'interrupt-preview';
  final revise = selectionExit || previewExit || env['SALES_PHASE'] == 'revise';
  final lost = env['SALES_LOST'] == 'yes' && !revise;
  late String h;
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-sales-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_GOAL_BRIDGE']!),
    );
    h = (await openPersonalProfile('$root/client')).handle;
  });
  tearDownAll(() async {
    await host.closeHost(handle: h);
    RustLib.dispose();
  });

  testWidgets('chat to selected CSV and XLSX, reviewed workbook and Word report', (
    t,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1340, 1080);
    const channel = MethodChannel('orange_agent/platform');
    final session = TextGoalSession(h);
    final studio = GlobalKey<StudioPanelState>();
    final planner = env['SALES_AGENT'] == 'yes' && !word && !reopen && !revise
        ? _SalesPlanner(h)
        : null;
    final calls = <String>[];
    var stage = 'input';
    final sheet = File('$root/snapshot.json').readAsBytesSync();
    final sources = SalesTable.parse(sheet);
    expect(sources, hasLength(revise ? 3 : 2));
    expect(sources[1].hiddenRows, 1);
    expect(sources[1].hiddenColumns, 1);
    expect(utf8.decode(sheet), isNot(contains('PRIVATE_HIDDEN')));
    expect(utf8.decode(sheet), isNot(contains('SUM(')));
    final projection = jsonEncode(sources.map((s) => s.project()).toList());
    expect(projection, isNot(contains('PRIVATE_UNUSED')));
    final copy = sources[1];
    copy.columns[SalesColumn.unit] = copy.headers.indexOf('公式备注');
    expect(copy.project, throwsFormatException);

    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      // The model picker may load non-secret metadata, never a token,
      // a model call or a file action while presenting the sales plan.
      if (call.method == 'personalExternalProviders' &&
          call.arguments is Map &&
          (call.arguments as Map).length == 2 &&
          call.arguments['scope'] is String &&
          call.arguments['op'] == 'list') {
        return {'revision': '', 'preferred': '', 'providers': []};
      }
      calls.add(call.method);
      if (call.method == 'selectResearchDocument') {
        expect(revise || word, isTrue);
        final i = calls.where((s) => s == 'selectResearchDocument').length;
        final file = File('$root/market-$i.md');
        return {
          'name': 'market-$i.md',
          'text': file.readAsStringSync(),
          'extension': 'md',
          'sha256': sha256.convert(file.readAsBytesSync()).toString(),
        };
      }
      if (call.method == 'selectSalesFiles') {
        if (selectionExit) return Completer<Object?>().future;
        return {'token': 'test-sources', 'tables': sheet};
      }
      final args = call.arguments as Map;
      if (call.method == 'verifySalesBundle') {
        final proof = Process.runSync('$root/check-sales', [root, 'verify']);
        expect(proof.exitCode, 0);
        final result = jsonDecode(proof.stdout as String) as Map;
        for (final field in ['report', 'xlsx', 'docx']) {
          expect(args[field], result[field]);
        }
        return result;
      }
      expect(args['source'], 'test-sources');
      if (call.method == 'discardSalesFiles') return null;
      if (call.method == 'chooseSalesDestination') {
        final body = args['content'] as Uint8List;
        expect(args['report'], sha256.convert(body).toString());
        final text = utf8.decode(body);
        final result = jsonDecode(text) as Map;
        expect(text, isNot(contains('PRIVATE_')));
        expect(result['totals']['count'], revise ? 7 : 6);
        expect(result['totals']['net'], revise ? '2200.00' : '2225.000001');
        expect(result['months'][1]['rate'], revise ? '20.00%' : '22.50%');
        expect(result['groups'][0]['label'], '茶 & 果 <A>');
        expect(calls, [
          'selectSalesFiles',
          if (revise || word) ...[
            'selectResearchDocument',
            'selectResearchDocument',
          ],
          'chooseSalesDestination',
        ]);
        expect(result['word_only'] == true, word);
        if (revise || word) {
          expect(text, contains('同名指标数值有分歧'));
          expect(text, contains('不能据此判断销售变化的原因'));
        }
        File('$root/review.json').writeAsBytesSync(body);
        final prepared = Process.runSync('$root/check-sales', [
          root,
          'prepare',
        ]);
        expect(prepared.exitCode, 0);
        return jsonDecode(prepared.stdout as String);
      }
      if (call.method == 'saveSalesBundle') {
        expect(args['token'], 'destination');
        final out = Process.runSync('$root/check-sales', [root, 'export']);
        if (out.exitCode != 0) {
          debugPrint(
            'SALES_NATIVE ${out.stderr.toString().split("\n").take(5).join(" ")}',
          );
          fail('native report checks failed');
        }
        final receipt = jsonDecode(
          File('$root/receipt.json').readAsStringSync(),
        );
        expect(receipt['report'], args['report']);
        if (lost) throw PlatformException(code: 'SIMULATED_LOST_ACK');
        return receipt;
      }
      throw StateError('unrequested action');
    });
    Finder key(String k) => find.byKey(ValueKey(k));
    Future<void> wait(bool Function() condition, String name) async {
      stage = name;
      final start = Stopwatch()..start();
      while (!condition()) {
        if (start.elapsed > const Duration(seconds: 15)) {
          final issue = key('sales-issue').evaluate().isEmpty
              ? 'none'
              : t.widget<Text>(key('sales-issue')).data;
          fail('SALES_WAIT $stage $issue');
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await t.pump(const Duration(milliseconds: 40));
      }
    }

    Future<void> tap(String k) async {
      await wait(() => key(k).evaluate().isNotEmpty, k);
      await t.ensureVisible(key(k));
      await t.pump(const Duration(milliseconds: 360));
      await t.tap(key(k).hitTestable());
      await t.pump();
    }

    Future<void> citeMarket() async {
      for (final i in [1, 2]) {
        await wait(
          () =>
              key('sales-market').evaluate().isNotEmpty &&
              t.widget<TextButton>(key('sales-market')).onPressed != null,
          'ready for market $i',
        );
        expect(key('sales-export'), findsNothing);
        await tap('sales-market');
        await tap('market-paragraph-0');
        await wait(
          () =>
              find.text('market-$i.md · 第 1 段').evaluate().isNotEmpty &&
              (i == 1 ? key('sales-market') : key('sales-export'))
                  .evaluate()
                  .isNotEmpty,
          'selected market $i',
        );
      }
      expect(find.textContaining('同名指标数值有分歧'), findsWidgets);
      expect(find.text('保存 Word 报告'), findsOneWidget);
    }

    try {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PersonalNavigation(
              showModels: true,
              workbench: true,
              startInStudio: true,
              child: WorkbenchPage(
                PersonalSection.studio,
                child: SectionTarget(
                  PersonalSection.studio,
                  child: StudioPanel(
                    key: studio,
                    gateway: planner ?? ChatGateway(h),
                    modelReady: planner != null,
                    workspaces: const [],
                    goalSession: session,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await wait(
        () =>
            key('studio-input').evaluate().isNotEmpty &&
            studio.currentState?.c.busy == false,
        'editor',
      );
      final task = word
          ? '调研新能源汽车市场，结合我提供的销售表，对比两个市场来源，给我一份带图表的 Word 报告'
          : auto
          ? '规划并执行：统计本项目会话数，请分析销售明细，生成月度趋势和 Excel 与 Word 报告'
          : '请分析销售明细，生成月度趋势和 Excel 与 Word 报告';
      if (reopen || revise) {
        final controller = studio.currentState!.c;
        await t.runAsync(() => controller.open(controller.sessions.single.id));
        expect(controller.room!.draft, task);
      } else {
        await t.enterText(key('studio-input'), task);
      }
      await t.pump();
      if (revise) {
        await tap('studio-add');
        await tap('studio-extra-assistant');
        await tap(selectionExit ? 'revise-sales' : 'execute-sales');
        if (selectionExit) {
          await wait(() => calls.isNotEmpty, 'picker requested');
          expect(calls, ['selectSalesFiles']);
          debugPrint('SALES_INTERRUPTED picker=true writes=0');
          return;
        }
        if (word) await citeMarket();
        await wait(
          () => key('sales-export').evaluate().isNotEmpty,
          'revision preview',
        );
        expect(find.textContaining('净额变化 -25.000001 美元'), findsWidgets);
        expect(
          find.textContaining(previewExit && !word ? '沿用 2 张' : '沿用 3 张'),
          findsOneWidget,
        );
        if (previewExit) {
          expect(calls, [
            'selectSalesFiles',
            if (word) ...['selectResearchDocument', 'selectResearchDocument'],
          ]);
          debugPrint('SALES_INTERRUPTED preview=true writes=0');
          return;
        }
        if (!word) {
          expect(calls, ['selectSalesFiles']);
          for (final i in [1, 2]) {
            await tap('sales-market');
            await tap('market-paragraph-0');
            await wait(
              () =>
                  find.text('market-$i.md · 第 1 段').evaluate().isNotEmpty &&
                  key('sales-export').evaluate().isNotEmpty,
              'evidence $i',
            );
          }
          expect(find.textContaining('同名指标数值有分歧'), findsWidgets);
        }
        await tap('sales-export');
        await wait(
          () => key('sales-saved').evaluate().isNotEmpty,
          'revision export',
        );
        await tap('sales-return');
        await wait(
          () => key('review-sales').evaluate().isNotEmpty,
          'revision saved',
        );
        expect(
          find.textContaining(
            word
                ? '净额 USD 2200.00 · Word 已保存并核验'
                : '净额 USD 2200.00 · Excel、Word 已保存并核验',
          ),
          findsOneWidget,
        );
        final c = studio.currentState!.c;
        final runs = (await t.runAsync(
          () => studioAssistantRuns(
            handle: h,
            scope: toolScope(c.project!, c.room!.head),
          ),
        ))!;
        expect(runs, hasLength(2));
        final original = runs.last.stages.singleWhere(
          (s) => s.step.tool == 'sales',
        );
        final updated = runs.first.stages.single;
        expect(original.phase, 'verified');
        expect(updated.phase, 'verified');
        expect(updated.report, isNot(original.report));
        expect(updated.proof, original.report);
        final evidence = (await t.runAsync(
          () => queryStudioSources(
            handle: h,
            scope: toolScope(c.project!, c.room!.head),
            kind: 'sales_review',
            term: '',
          ),
        ))!;
        expect(evidence, hasLength(2));
        expect(evidence.every((s) => s.localOnly), isTrue);
        expect(evidence.first.body, contains('净额 2200.00 美元'));
        expect(evidence.first.body, contains('净额变化 -25.000001 美元'));
        expect(
          evidence.first.body,
          contains(original.report!.substring(0, 12)),
        );
        expect(evidence.first.body, isNot(contains('PRIVATE_')));
        debugPrint(
          'SALES_HISTORY versions=2 difference=verified local_only=true',
        );
        expect(calls.where((s) => s == 'saveSalesBundle'), hasLength(1));
        debugPrint(
          'SALES_REVISION planner=0 resumed=3 added=1 net=2200.00 versions=2',
        );
        return;
      } else if (reopen && env['SALES_AGENT'] == 'yes' && !lost) {
        await tap('studio-add');
        await tap('studio-extra-assistant');
        await tap('review-sales');
        await wait(
          () => find.textContaining('仅核对原报告').evaluate().isNotEmpty,
          'assistant reopened original',
        );
        expect(key('sales-files'), findsNothing);
        expect(calls, isEmpty);
      } else if (reopen && lost) {
        await tap('studio-activity');
        await tap('resume-index');
        final row = find.textContaining('销售报告 ·');
        await wait(() => row.evaluate().isNotEmpty, 'recovery index');
        await t.ensureVisible(row);
        await t.pump(const Duration(milliseconds: 360));
        await t.tap(row.hitTestable());
        await t.pump();
        await wait(
          () => find.textContaining('仅核对原报告').evaluate().isNotEmpty,
          'read-only review',
        );
        expect(key('sales-files'), findsNothing);
        expect(calls, isEmpty);
        stdout.writeln('SALES_INDEX recovery=true write_controls=0');
      } else if (reopen) {
        await tap('studio-sales-history');
        await wait(
          () => find.textContaining('仅核对原报告').evaluate().isNotEmpty,
          'confirmed report readback',
        );
        expect(key('sales-files'), findsNothing);
        expect(calls, isEmpty);
      } else if (auto) {
        await tap('studio-open-task');
        await wait(
          () =>
              key('sales-request').evaluate().isNotEmpty &&
              t.widget<TextField>(key('sales-request')).enabled == true,
          'automatic handoff',
        );
        expect(planner!.calls, 1);
        expect(calls, isEmpty);
        final c = studio.currentState!.c;
        final current = (await t.runAsync(
          () => studioAssistantRuns(
            handle: h,
            scope: toolScope(c.project!, c.room!.head),
          ),
        ))!.single;
        expect(current.stages.map((s) => s.step.tool), ['database', 'sales']);
        expect(current.stages.map((s) => s.phase), ['observed', 'started']);
        expect(current.stages.first.proof, isNotNull);
        await tap('sales-files');
        debugPrint('SALES_PLAN local=1 read=1 handoff=1 unapproved=0');
      } else if (word) {
        await tap('studio-open-task');
        await wait(
          () =>
              key('sales-request').evaluate().isNotEmpty &&
              t.widget<TextField>(key('sales-request')).enabled == true,
          'word task',
        );
        expect(calls, isEmpty);
        await tap('sales-files');
        await wait(
          () => key('market-needed').evaluate().isNotEmpty,
          'market request',
        );
        await citeMarket();
      } else if (planner != null) {
        await tap('studio-add');
        await tap('studio-extra-assistant');
        await wait(
          () =>
              find.byType(LinearProgressIndicator).evaluate().isEmpty &&
              key('assistant-plan').evaluate().isNotEmpty,
          'load tasks',
        );
        await tap('assistant-plan');
        await wait(
          () => key('execute-sales').evaluate().isNotEmpty,
          'sales selected',
        );
        expect(planner.calls, 1);
        expect(calls, isEmpty);
        await tap('execute-sales');
      } else {
        await tap('studio-add');
        await tap('studio-preview-task');
        expect(calls, isEmpty);
        await tap('task-to-sales');
        await wait(
          () =>
              key('sales-request').evaluate().isNotEmpty &&
              t.widget<TextField>(key('sales-request')).enabled == true,
          'requirements',
        );
        expect(
          t.widget<TextField>(key('sales-request')).controller!.text,
          task,
        );
        await t.enterText(key('sales-request'), '按产品分组，$task');
        await t.pump();
        expect(find.textContaining('建议按产品分组 · 需要月度趋势'), findsOneWidget);
        expect(calls, isEmpty);
        await tap('sales-files');
      }
      Future<SalesDelivery> record() async {
        final c = studio.currentState!.c;
        final scope = toolScope(c.project!, c.room!.head);
        final entry = (await studioSalesDeliveries(
          handle: h,
          scope: scope,
        )).single;
        final event = (await studioToolHistory(handle: h, scope: scope)).single;
        expect(event.id, entry.output.report);
        expect(event.kind, 'sales');
        if (env['SALES_AGENT'] == 'yes') {
          final run = (await studioAssistantRuns(
            handle: h,
            scope: scope,
          )).single;
          final stage = run.stages.singleWhere((s) => s.step.tool == 'sales');
          expect(run.objective, task);
          expect(stage.report, entry.output.report);
          expect(stage.phase, entry.confirmed ? 'verified' : 'unknown');
        }
        expect(event.state, entry.confirmed ? 'completed' : 'unknown');
        final saved = (await studioDeliveries(handle: h, scope: scope)).single;
        expect(saved.kind, 'sales');
        expect(saved.id, entry.output.report);
        expect(saved.state, event.state);
        final index = await studioTaskRecovery(
          handle: h,
          projectId: c.project!.id,
          revision: c.project!.revision,
        );
        if (entry.confirmed) {
          expect(index.tools, isEmpty);
        } else {
          expect(index.tools.single.kind, 'sales');
          expect(index.tools.single.id, entry.output.report);
          expect(index.tools.single.head, c.room!.head);
        }
        expect(
          await studioToolHistory(
            handle: h,
            scope: toolScope(c.project!, null),
          ),
          isEmpty,
        );
        return entry;
      }

      if (reopen) {
        final entry = (await t.runAsync(record))!;
        expect(entry.confirmed, !lost);
        await tap('sales-verify-${entry.output.report}');
        await wait(
          () => key('sales-readback-net').evaluate().isNotEmpty,
          'verify original',
        );
        expect(find.text('已确认保存'), findsOneWidget);
        expect(
          t.widget<SelectableText>(key('sales-readback-net')).data,
          '净额 USD 2225.000001 · 6 条',
        );
        expect(find.text('2 条 · 净额 USD 1000.00'), findsOneWidget);
        expect(find.text('4 条 · 净额 USD 1225.000001'), findsOneWidget);
        expect(find.text('orders.csv · CSV'), findsOneWidget);
        expect(find.text('prices.xlsx · 订单'), findsOneWidget);
        expect((await t.runAsync(record))!.confirmed, isTrue);
        expect(calls, ['verifySalesBundle']);
        expect(key('sales-export'), findsNothing);
        debugPrint(
          'SALES_RESUME read_only=true no_rewrite=true confirmed=true',
        );
        return;
      }
      await wait(() => key('sales-export').evaluate().isNotEmpty, 'preview');
      expect(calls, [
        'selectSalesFiles',
        if (word) ...['selectResearchDocument', 'selectResearchDocument'],
      ]);
      expect(key('sales-audit'), findsOneWidget);
      expect(find.textContaining('22.50%'), findsWidgets);
      await tap('sales-source-breakdown');
      await t.pump(const Duration(milliseconds: 350));
      for (final (i, amount) in ['1000.00', '1225.000001'].indexed) {
        final details = t
            .widget<SelectableText>(key('sales-subtotal-$i'))
            .data!;
        expect(details, contains('净额 USD $amount'));
        expect(details, isNot(contains('PRIVATE_')));
        expect(details, contains('SHA-256 '));
      }
      expect(calls, [
        'selectSalesFiles',
        if (word) ...['selectResearchDocument', 'selectResearchDocument'],
      ]);
      await tap('sales-export');
      await wait(
        () => key(lost ? 'sales-issue' : 'sales-saved').evaluate().isNotEmpty,
        'files',
      );
      expect((await t.runAsync(record))!.confirmed, !lost);
      expect(calls.where((s) => s == 'saveSalesBundle'), hasLength(1));
      expect(key('sales-export'), findsNothing);
      expect(studio.currentState!.c.room!.draft, task);
      expect(studio.currentState!.c.room!.turns, isEmpty);
      await tap('sales-return');
      if (planner != null || word) {
        final status = lost
            ? '结果待确认，请查询原记录'
            : word
            ? 'Word 已保存并核验'
            : 'Excel、Word 已保存并核验';
        await wait(
          () => find.textContaining(status).evaluate().isNotEmpty,
          'observed delivery',
        );
        if (!lost) {
          expect(find.textContaining('净额 USD 2225.000001'), findsOneWidget);
        }
        expect(key('execute-sales'), findsNothing);
        expect(planner?.calls ?? 0, word ? 0 : 1);
        await t.tap(find.text('关闭').last);
        await t.pumpAndSettle();
      }
      await wait(
        () => key('studio-deliveries').evaluate().isNotEmpty,
        'original session deliveries',
      );
      expect(studio.currentState!.c.room!.draft, task);
      expect(calls.where((s) => s == 'saveSalesBundle'), hasLength(1));
      debugPrint(
        'SALES_UI verified mapping=2 rows=6 calls=${planner?.calls ?? 0} returned=true',
      );
    } finally {
      await t.pumpWidget(const SizedBox());
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      session.dispose();
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
