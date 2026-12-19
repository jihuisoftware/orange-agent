import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_attachment.dart';
import 'package:orange_desktop/studio_search.dart';
import 'package:orange_desktop/chat_reference.dart';
import 'package:orange_desktop/studio_markdown.dart';

void registerReferences(
  String stage,
  String root,
  String Function() host,
  ChatGateway Function() gateway,
) {
  final dir = Directory('$root/references');
  final code = File('${dir.path}/ticket.txt');
  final label = File('${dir.path}/route.md');
  final long = File('${dir.path}/big.txt');
  final marker = File('$root/project-id');
  const refs = ['route.md', 'ticket.txt'];
  const question =
      'What are the route code and ticket code? Copy both exact codes in order and nothing else.';
  const slow =
      'List the integers from 1 through 500 separated by commas. Include every number.';
  const colors = ['CEDAR', 'CORAL', 'MAPLE', 'AZURE'];
  final create = stage == 'references-use';
  final reopen = stage == 'references-reopen';
  late WorkspaceView folder;
  late HostWorkspaceRef scope;
  late String project;
  late String route, ticket;
  final denied = throwsA(isA<BridgeError>());
  Future<StudioReferencePlan> plan(List<String> files, {String? id}) =>
      studioReferences(
        handle: host(),
        projectId: id ?? project,
        scope: scope,
        paths: files,
      );
  Future<String> submit(
    StudioReferencePlan snapshot,
    String token,
    String text,
  ) async {
    final local = await gateway().localModel();
    return askStudioReferences(
      handle: host(),
      projectId: project,
      scope: scope,
      plan: snapshot,
      requestId: token,
      modelId: local.modelId,
      question: text,
    );
  }

  Future<void> hasNoSession() async {
    for (final archived in [false, true]) {
      expect(
        await studioSessions(
          handle: host(),
          projectId: project,
          query: '',
          archived: archived,
        ),
        isEmpty,
      );
    }
  }

  Future<void> authorize() async {
    folder = await authorizeWorkspace(
      handle: host(),
      requestId: 'read-$stage',
      selectedDirectory: dir.path,
    );
    scope = HostWorkspaceRef(
      workspaceId: folder.workspaceId,
      permissionVersion: folder.permissionVersion,
      sessionToken: folder.sessionToken!,
    );
  }

  setUpAll(() async {
    if (create) {
      dir.createSync();
      final random = Random.secure();
      route = colors[random.nextInt(colors.length)];
      ticket = (10000 + random.nextInt(90000)).toString();
      code.writeAsStringSync('The ticket code is $ticket.');
      label.writeAsStringSync('The route code is $route.');
      long.writeAsStringSync('苹果🍊' * 400);
      File('${dir.path}/other.txt').writeAsStringSync('REMOVED_REFERENCE_4738');
      File('${dir.path}/.private.txt').writeAsStringSync('NOT_ALLOWED_7331');
      for (int i = 1; i <= 6; i++) {
        File('${dir.path}/sample$i.txt').writeAsStringSync('工具 $i 👋' * 200);
      }
      File('$root/sentinels.json').writeAsStringSync(
        jsonEncode([
          code.readAsStringSync(),
          label.readAsStringSync(),
          question,
          'REMOVED_REFERENCE_4738',
          'NOT_ALLOWED_7331',
          'ticket.txt',
          'route.md',
          slow,
          '$route $ticket',
        ]),
      );
      await authorize();
      project = await createStudioProject(
        handle: host(),
        title: '资料核对',
        workspace: scope,
      );
      marker.writeAsStringSync(project);
    } else {
      project = marker.readAsStringSync();
      final saved = (await studioProjects(handle: host()))
          .singleWhere((p) => p.id == project);
      expect(saved.locked, isTrue);
      expect(saved.sessions, 0);
      await authorize();
      if (!reopen) {
        await expectLater(
          plan(refs),
          throwsA(
            isA<BridgeError>().having((e) => e.code, 'grant', 'STUDIO_LOCKED'),
          ),
        );
        await expectLater(hasNoSession(), denied);
        final old = project;
        project = await createStudioProject(
          handle: host(),
          title: '新资料',
          workspace: scope,
        );
        expect(project, isNot(old));
        debugPrint(
          'REFERENCES_SCOPE freshProject=true revokedProjectDenied=true',
        );
      }
      await hasNoSession();
    }
  });
  if (create) {
    testWidgets(
      'source location and reference are bound to grant and file digest',
      (t) async {
        final file = File('${dir.path}/lib/route.rs');
        await t.runAsync(() async {
          await file.parent.create();
          await file.writeAsString(
            '// sample\nfn find_route() -> i32 {\n  42\n}\n',
          );
          await File('${dir.path}/lib/.secret.rs')
              .writeAsString('fn find_route(){}');
        });
        ChatReference? citation;
        await t.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    citation = await showDialog<ChatReference>(
                      context: context,
                      builder: (_) => StudioSearchDialog(
                        handle: host(),
                        projectId: project,
                        scope: scope,
                        authorized: () => true,
                      ),
                    );
                  },
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        );
        Future<void> tap(Finder finder) async {
          final until = DateTime.now().add(const Duration(seconds: 15));
          while (finder.evaluate().isEmpty) {
            if (DateTime.now().isAfter(until)) fail('Missing $finder');
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );
            await t.pump(const Duration(milliseconds: 100));
          }
          await t.ensureVisible(finder);
          await t.tap(finder);
          do {
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 40)),
            );
            await t.pump(const Duration(milliseconds: 110));
            if (DateTime.now().isAfter(until)) fail('Search did not settle');
          } while (t.binding.hasScheduledFrame ||
              find.byType(LinearProgressIndicator).evaluate().isNotEmpty);
        }

        Finder key(String n) => find.byKey(ValueKey(n));
        await tap(find.text('打开'));
        await t.enterText(key('repo-query'), 'find_route');
        await t.pump();
        await tap(key('repo-search'));
        await tap(key('repo-match-0'));
        expect(find.textContaining('.secret'), findsNothing);
        await tap(key('repo-attach'));
        expect(citation!.title, contains('lib/route.rs:2'));
        expect(citation!.text, contains('42'));
        expect(await t.runAsync(citation!.valid), isTrue);
        await t.runAsync(
          () => file.writeAsString(
            '// different\nfn find_route() -> i32 {\n  42\n}\n',
          ),
        );
        expect(await t.runAsync(citation!.valid), isFalse);
        await t.runAsync(hasNoSession);
        await t.pumpWidget(const SizedBox());
        debugPrint(
          'REPO_SOURCE bound=true line=2 staleDenied=true hiddenDenied=true',
        );
      },
    );
    test(
      'the same model lookup can be traced across two real Rust modules',
      () async {
        final src = await Directory('${dir.path}/repo').create();
        for (final path in ['host/owned_node.rs', 'api/studio.rs']) {
          await File('../../crates/desktop-bridge/src/$path')
              .copy('${src.path}/${path.split('/').last}');
        }
        Future<StudioSearch> find(String id) => searchStudioSource(
          handle: host(),
          projectId: id,
          scope: scope,
          directory: 'repo',
          pattern: '**/*.rs',
          query: 'studio_models',
          caseSensitive: true,
        );
        await expectLater(find('personal'), denied);
        final locations = await find(project);
        expect(locations.files, 2);
        expect(locations.incomplete, isFalse);
        final declaration = locations.hits.singleWhere(
          (r) => sourceHint(r, 'studio_models') == '声明线索',
        );
        final call = locations.hits.singleWhere(
          (r) =>
              r.path.endsWith('/studio.rs') &&
              sourceHint(r, 'studio_models') == '调用线索',
        );
        for (final hit in [declaration, call]) {
          final actual = await readStudioSource(
            handle: host(),
            projectId: project,
            scope: scope,
            hit: hit,
          );
          final lines = await File('${dir.path}/${hit.path}').readAsLines();
          expect(actual.text.split('\n').first, lines[hit.line - 1]);
          expect(actual.text, contains('studio_models('));
        }
        await hasNoSession();
        debugPrint('REPO_MODULES rust=true exactLines=2 foreignDenied=true');
      },
    );

    test(
      'reference plans bind ordered versions and one local question',
      () async {
        for (final bad in <List<String>>[
          [],
          ['route.md', 'route.md'],
          ['route.md', 'ROUTE.md'],
          ['.private.txt'],
          ['../ticket.txt'],
          ['ticket.txt', 'missing.txt'],
          [for (int n = 1; n <= 7; n++) 'sample$n.txt'],
        ]) {
          await expectLater(plan(bad), denied);
        }
        final p = await plan(refs);
        final sibling = await createStudioProject(
          handle: host(),
          title: '另一项目',
          workspace: scope,
        );
        final tokenForSibling = await gateway().prepareLocal();
        final model = (await gateway().localModel()).modelId;
        await expectLater(
          askStudioReferences(
            handle: host(),
            projectId: sibling,
            scope: scope,
            plan: p,
            requestId: tokenForSibling,
            modelId: model,
            question: question,
          ),
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'different project',
              'STUDIO_FILE_CHANGED',
            ),
          ),
        );
        await expectLater(plan(refs, id: 'personal'), denied);
        expect(
          (await plan(refs.reversed.toList())).fingerprint,
          isNot(p.fingerprint),
        );
        final all = await plan([for (int i = 1; i <= 6; i++) 'sample$i.txt']);
        expect(all.files.length, 6);
        expect(all.usedBytes, lessThanOrEqualTo(all.limitBytes - 600));
        for (final f in all.files) {
          expect(f.truncated, isTrue);
          expect(f.text, isNotEmpty);
          expect(f.text, isNot(contains('�')));
        }
        final token = await gateway().prepareLocal();
        final fake = StudioReferencePlan(
          files: p.files.reversed.toList(),
          fingerprint: p.fingerprint,
          usedBytes: p.usedBytes,
          limitBytes: p.limitBytes,
        );
        await expectLater(submit(fake, token, question), denied);
        await expectLater(submit(p, token, question), denied);
        await expectLater(
          submit(p, await gateway().prepareLocal(), '字' * 1100),
          throwsA(
            isA<BridgeError>().having((e) => e.code, 'limit', 'CHAT_LIMIT'),
          ),
        );
        final q = await plan(['big.txt', 'ticket.txt']);
        final original = long.readAsStringSync();
        long.writeAsStringSync('${original}tail');
        await expectLater(
          submit(q, await gateway().prepareLocal(), question),
          denied,
        );
        long.writeAsStringSync(original);
        final id = await gateway().prepareLocal();
        var finished = false;
        final call = submit(p, id, slow).whenComplete(() {
          finished = true;
        });
        final deniedAfterChange = expectLater(
          call,
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'in-flight change',
              'STUDIO_FILE_CHANGED',
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 170));
        expect(finished, isFalse);
        expect(await studioPreview(handle: host(), requestId: id), isNull);
        final saved = label.readAsBytesSync();
        try {
          label.writeAsStringSync('changed while generating');
          await deniedAfterChange;
        } finally {
          label.writeAsBytesSync(saved);
        }
        expect(await studioPreview(handle: host(), requestId: id), isNull);
        debugPrint(
          'REFERENCES_WATCH inFlightChanged=true crossProjectDenied=true partialVisible=false',
        );
        await hasNoSession();
        debugPrint(
          'REFERENCES_BIND six=true order=true reuseDenied=true outsideExcerptDenied=true overBudgetDenied=true',
        );
      },
    );
  }
  testWidgets('transient references $stage', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(920, 900);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final capture = GlobalKey();
    final preview = Platform.environment['ORANGE_STUDIO_PREVIEW'];
    if (preview != null) {
      await t.runAsync(() async {
        final font = FontLoader('Roboto')
          ..addFont(
            File('/System/Library/Fonts/STHeiti Light.ttc')
                .readAsBytes()
                .then((bytes) => ByteData.view(bytes.buffer)),
          );
        await font.load();
        final icons = FontLoader('MaterialIcons')
          ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
        await icons.load();
      });
    }
    Future<void> shot(String name) async {
      if (preview == null) return;
      await t.pumpAndSettle();
      final boundary =
          capture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await t.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 1);
        try {
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$preview/$name.png')
              .writeAsBytes(data!.buffer.asUint8List());
        } finally {
          image.dispose();
        }
      });
    }

    Finder key(String name) => find.byKey(ValueKey(name));
    Future<void> wait(bool Function() done) async {
      final clock = Stopwatch()..start();
      while (!done()) {
        if (clock.elapsed.inSeconds > 28) {
          final ui = t
              .widgetList<Text>(find.byType(Text))
              .map((w) => w.data)
              .whereType<String>()
              .take(14);
          fail(
            'Unexpected reference UI stage $stage, controls ${ui.join(" / ")}',
          );
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 45)),
        );
        await t.pump(const Duration(milliseconds: 55));
      }
    }

    Future<void> tap(Finder f) async {
      await wait(() => f.evaluate().isNotEmpty);
      await t.ensureVisible(f);
      await t.pump();
      await t.tap(f);
      await t.pump();
    }

    Future<void> open(String name) async {
      if (key('attachment-path').evaluate().isEmpty) {
        await tap(find.text('添加文件'));
      }
      await t.enterText(key('attachment-path'), name);
      await t.pump();
      await tap(find.text('预览此文件'));
      await wait(
        () =>
            key('attachment-text').evaluate().isNotEmpty &&
            key('attachment-path').evaluate().isEmpty,
      );
    }

    Future<void> enter(String text) async {
      await t.enterText(key('attachment-question'), text);
      await t.pump();
    }

    final send = find.text('仅批准本次本机问答');
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xffc65a1b)),
        ),
        builder: (context, child) =>
            RepaintBoundary(key: capture, child: child!),
        home: Scaffold(
          body: StudioAttachmentDialog(
            gateway: gateway(),
            projectId: project,
            scope: scope,
          ),
        ),
      ),
    );
    expect(key('attachment-text'), findsNothing);
    expect(key('source-0'), findsNothing);
    if (create) {
      await open('sample1.txt');
      await open('sample2.txt');
      expect(find.textContaining('引用开头'), findsOneWidget);
      final short = t.widget<SelectableText>(key('attachment-text')).data!;
      await tap(find.byTooltip('移除 sample1.txt'));
      await wait(() => key('source-1').evaluate().isEmpty);
      final longer = t.widget<SelectableText>(key('attachment-text')).data!;
      expect(longer.length, greaterThan(short.length));
      expect(longer.startsWith(short), isTrue);
      await tap(find.text('清空引用'));
      expect(key('source-0'), findsNothing);
      await open('other.txt');
      await open(refs.first);
      await tap(find.byTooltip('移除 other.txt'));
      await wait(() => key('source-1').evaluate().isEmpty);
      await open(refs.last);
      expect(find.textContaining('other.txt'), findsNothing);
      expect(
        t.widget<SelectableText>(key('attachment-text')).data,
        contains(ticket),
      );
      await tap(key('source-0'));
      expect(
        t.widget<SelectableText>(key('attachment-text')).data,
        contains(route),
      );
      await enter('长' * 1100);
      expect(find.textContaining('超出'), findsOneWidget);
      expect(
        t
            .widget<FilledButton>(
              find.ancestor(of: send, matching: find.byType(FilledButton)),
            )
            .onPressed,
        isNull,
      );
      await enter(question);
      await shot('attachments');
      await tap(send);
      await wait(() => find.byType(StudioMarkdown).evaluate().isNotEmpty);
      final answer = t
          .widget<StudioMarkdown>(find.byType(StudioMarkdown))
          .source;
      expect(answer, contains(route));
      expect(answer, contains(ticket));
      expect(answer, isNot(contains('REMOVED_REFERENCE_4738')));
      expect(find.text('查看 [1] route.md'), findsOneWidget);
      expect(find.text('查看 [2] ticket.txt'), findsOneWidget);
      await shot('references');
      await tap(find.text('查看 [2] ticket.txt'));
      expect(
        t.widget<SelectableText>(key('attachment-text')).data,
        contains(ticket),
      );
      code.writeAsStringSync('New version');
      await t.pump(const Duration(seconds: 3));
      await wait(() => find.textContaining('访问权限已变化').evaluate().isNotEmpty);
      expect(find.byType(StudioMarkdown), findsNothing);
      expect(key('source-0'), findsNothing);
      code.writeAsStringSync('The ticket code is $ticket.');
      debugPrint(
        'REFERENCES_ANSWER files=2 real=true removed=true sourceSwitch=true changedHidden=true',
      );
      await open(refs.first);
      await open(refs.last);
      await enter(slow);
      await tap(send);
      await wait(() => find.text('取消问答').evaluate().isNotEmpty);
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 170)),
      );
      await tap(find.text('取消问答'));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 500)),
      );
      await t.pump();
      expect(find.textContaining('已取消'), findsOneWidget);
      debugPrint('REFERENCES_CANCEL selected=0 lateOutput=0');
    } else {
      await open(refs.first);
      await open(refs.last);
      await enter(slow);
      await tap(send);
      await wait(() => find.text('取消问答').evaluate().isNotEmpty);
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 180)),
      );
      if (reopen) {
        await t.runAsync(
          () => revokeWorkspace(
            handle: host(),
            workspaceId: folder.workspaceId,
            expectedVersion: folder.permissionVersion,
          ),
        );
        await wait(() => key('source-0').evaluate().isEmpty);
        await t.runAsync(() async {
          await expectLater(plan(refs), denied);
          expect(
            (await studioProjects(handle: host()))
                .singleWhere((p) => p.id == project)
                .locked,
            isTrue,
          );
        });
        debugPrint('REFERENCES_REOPEN empty=true inFlightRevoked=true');
      } else {
        File('$root/stop-fixture').writeAsStringSync('stop');
        await wait(() => find.textContaining('未取得完整回答').evaluate().isNotEmpty);
        debugPrint('REFERENCES_OFFLINE fixtureShutdown=true noResult=true');
      }
    }
    expect(key('source-0'), findsNothing);
    expect(key('attachment-text'), findsNothing);
    expect(key('attachment-question'), findsNothing);
    expect(find.byType(StudioMarkdown), findsNothing);
    if (!reopen) await t.runAsync(hasNoSession);
    await t.pumpWidget(const SizedBox());
  }, timeout: const Timeout(Duration(minutes: 2)));
}
