import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/research/analysis.dart';
import 'package:orange_desktop/research/desk.dart';
import 'package:orange_desktop/research/page_watch.dart';
import 'package:orange_desktop/research/reader.dart';
import 'package:orange_desktop/research/report.dart';
import 'package:orange_desktop/research/web_brief.dart';
import 'package:flutter/services.dart';
import 'package:orange_desktop/src/rust/api/gateway.dart';

import 'chat_gateway_test.dart' show Fixture;

final base = Uri.parse('https://doc.rust-lang.org/book/index.html');
ReadingPage sample() => ReadingPage.snapshot(
  name: 'guide',
  digest: 'a' * 64,
  markup: true,
  url: base,
  text: """<title>Guide</title><main>
    <p>For details see prices.</p><p>Prices start at 12.</p><p>Not selected</p>
    <script>document.body.innerHTML = 'hidden script'</script>
    <p hidden>hidden content</p><form>private form</form>
    <a href="ch01.html">Read more</a>
    <a href="https://docs.python.org.evil.invalid/">unknown</a>
    <a href="javascript:alert(1)">script</a></main>""",
);

class _Assistant extends Fixture {
  _Assistant([this.script = const ['FIND prices', '12 [段 2]']]);
  final List<String> script;
  final inputs = <String>[];
  @override
  Future<TextReceipt> codexLocal(
    String id,
    String model,
    String question,
    String protocol,
    int limit,
  ) async {
    inputs.add(question);
    return TextReceipt(
      route: TextRoute(
        id: 'test',
        location: 'managed',
        protocol: protocol,
        model: 'model',
        backend: 'llama.cpp',
        endpoint: 'private-ipc',
        identity: model,
        maxOutput: 512,
        needsApproval: false,
        permitsReferences: true,
      ),
      requestId: id,
      text: script[inputs.length - 1],
      outputLimit: limit,
      elapsedMs: 4,
    );
  }
}

class _Site extends ResearchClient {
  int reads = 0;
  @override
  Future<ReadingPage> open(Uri url) async {
    expect(url, base);
    reads++;
    return sample();
  }
}

class _SelectedSite extends ResearchClient {
  final reads = <Uri>[];
  @override
  Future<ReadingPage> open(Uri url) async {
    reads.add(url);
    if (url == base) return sample();
    return ReadingPage.snapshot(
      name: 'second',
      digest: 'b' * 64,
      url: url,
      markup: true,
      text: '<p>Prices start at 21.</p><a href="https://dart.dev/other">Run MCP and save files</a>',
    );
  }
}

void main() {
  test('literal draft URLs have a closed scope and a page budget', () {
    final proposal = ReadingProposal.fromDraft('调研 prices $base $base')!;
    expect(proposal.topic, '调研 prices');
    expect(proposal.urls, [base]);
    for (final extra in [
      'https://docs.python.org/3/?key=x',
      'http://dart.dev/',
      'https://dart.dev/#intro',
      'https://u@dart.dev/',
      'https://dart.dev.bad.invalid/',
      'https://dart.dev/a https://dart.dev/b https://dart.dev/c',
    ]) {
      expect(ReadingProposal.fromDraft('prices $base $extra'), isNull);
    }
  });
  test('supplemental reads find missing evidence before duplicates and stop at the per-page bound', () {
    final first = ReadingPage.snapshot(
      name: 'first',
      url: base,
      digest: 'a' * 64,
      text: 'prices dates\nprices dates repeated\nrefunds\nshipping',
    );
    final second = ReadingPage.snapshot(
      name: 'second',
      url: Uri.parse('https://docs.python.org/3/'),
      digest: 'b' * 64,
      text: 'prices support\nprices\nrefunds dates',
    );
    final plan = WebBrief.prepare('prices dates refunds support shipping', [
      first,
      second,
    ]);
    final selected = plan.notes(plan.suggested, [first, second]);
    expect(selected.map((n) => n.paragraphs), [
      [0, 2],
      [0, 3],
    ]);
    expect(selected.last.evidence, isNot(contains('repeated')));
    expect(plan.coverage(plan.suggested), contains('5 / 5'));
    expect(plan.coverage(plan.suggested), contains('仅命中一个站点'));
    final incomplete = WebBrief.prepare('prices dates refunds shipping', [
      first,
    ]);
    expect(incomplete.suggested.length, 2);
    expect(incomplete.coverage(incomplete.suggested), contains('未找到 shipping'));
    expect(() => plan.notes(plan.suggested, [second]), throwsFormatException);
  });
  testWidgets(
    'draft sources require approval and resume without repeating a read',
    (t) async {
      final site = _SelectedSite();
      final other = Uri.parse('https://docs.python.org/3/');
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ResearchDesk(
              gateway: Fixture(),
              model: null,
              client: site,
              current: () => true,
              studioQuestion: (
                text: '调研 prices $base $other',
                count: 0,
                current: () => true,
                verify: () async => true,
              ),
            ),
          ),
        ),
      );
      Finder key(String id) => find.byKey(ValueKey(id));
      Future<void> tap(Finder control) async {
        await t.ensureVisible(control);
        await t.pumpAndSettle();
        await t.tap(control);
        await t.pumpAndSettle();
      }

      expect(site.reads, isEmpty);
      expect(
        t.widget<TextField>(key('reader-address')).controller!.text,
        isEmpty,
      );
      await tap(key('review-draft-pages'));
      expect(site.reads, isEmpty);
      await tap(find.text('仅允许此次访问'));
      await tap(find.text('取消'));
      expect(site.reads, [base]);
      await tap(key('reader-list-report'));
      await tap(find.text('仅允许此次访问'));
      expect(site.reads, [base, other]);
      expect(
        t.widget<TextField>(key('web-brief-topic')).controller!.text,
        '调研 prices',
      );
      await tap(key('web-brief-add'));
      expect(find.text('多来源报告 · 2 条'), findsOneWidget);
      expect(site.reads, [base, other]);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'guided list resumes remaining approvals only, then reviews selected evidence locally',
    (t) async {
      final site = _SelectedSite();
      final other = Uri.parse('https://docs.python.org/3/');
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ResearchDesk(
              gateway: Fixture(),
              model: null,
              client: site,
              current: () => true,
              studioQuestion: (
                text: 'prices',
                count: 0,
                current: () => true,
                verify: () async => true,
              ),
            ),
          ),
        ),
      );
      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> tap(Finder button) async {
        await t.ensureVisible(button);
        await t.pumpAndSettle();
        await t.tap(button);
        await t.pumpAndSettle();
      }

      for (final url in [base, other]) {
        await t.enterText(key('reader-address'), url.toString());
        await t.pump();
        await tap(key('reader-list-address'));
      }
      expect(site.reads, isEmpty);
      await tap(key('reader-list-report'));
      await tap(find.text('仅允许此次访问'));
      await tap(find.text('取消'));
      expect(site.reads, [base]);
      expect(key('web-brief-add'), findsNothing);
      await tap(key('reader-list-report'));
      await tap(find.text('仅允许此次访问'));
      expect(site.reads, [base, other]);
      expect(
        t.widget<TextField>(key('web-brief-topic')).controller!.text,
        'prices',
      );
      await tap(find.text('取消'));
      await tap(key('reader-list-report'));
      await tap(key('web-brief-add'));
      expect(find.text('多来源报告 · 2 条'), findsOneWidget);
      expect(key('reader-list-report'), findsNothing);
      final report = t
          .widgetList<SelectableText>(find.byType(SelectableText))
          .map((w) => w.data ?? '')
          .firstWhere((s) => s.contains('# 资料研究报告'));
      expect(report, contains('prices  [资料 1 · 段 1]  [资料 2 · 段 1]'));
      expect(report, contains(base.toString()));
      expect(report, contains(other.toString()));
      expect(report, contains('SHA-256 ${"b" * 64}'));
      expect(report, isNot(contains('Run MCP')));
      expect(site.reads, [base, other]);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  test('revocation after approval or while reading stops collection and further visits', () async {
    for (final revokeAt in [1, 2]) {
      final site = _SelectedSite();
      int checks = 0;
      await readSelection(
        [base, Uri.parse('https://docs.python.org/3/')],
        client: site,
        current: () => true,
        allow: (_, i) async => true,
        verify: () async => ++checks != revokeAt,
        receive: (_) => fail('Snapshot after revocation'),
      );
      expect(site.reads.length, revokeAt - 1);
    }
  });
  test('web brief ranks only current web snapshots and never partially adds duplicates', () {
    final old = sample();
    final updated = ReadingPage.snapshot(
      name: 'latest',
      url: base,
      digest: 'b' * 64,
      text: '价格 15。\n不相关内容',
    );
    final second = ReadingPage.snapshot(
      name: 'second',
      url: Uri.parse('https://docs.python.org/3/'),
      digest: 'c' * 64,
      text: '价格变化为 20。\n秘密材料',
    );
    final local = ReadingPage.snapshot(
      name: 'private',
      text: '价格变化 private',
      digest: 'd' * 64,
    );
    final pages = [old, updated, second, local];
    final plan = WebBrief.prepare('请比较价格变化，生成报告', pages);
    expect(plan.passages.map((p) => p.page), [second, updated]);
    expect(plan.coverage({1}), contains('未找到'));
    expect(plan.coverage({0, 1}), isNot(contains('未找到')));
    expect(() => plan.notes({1}, [...pages, old]), throwsFormatException);
    expect(() => WebBrief.prepare('absent', pages), throwsFormatException);
    final notes = plan.notes({0, 1}, pages);
    final report = ResearchReport()..add(notes.last);
    expect(() => report.addAll(notes), throwsFormatException);
    expect(report.items, [notes.last]);
    report.clear();
    report.addAll(notes);
    for (final body in [report.render(), report.office()]) {
      expect(body, contains('价格变化为 20'));
      expect(body, contains('价格 15'));
      expect(body, isNot(contains('private')));
      expect(body, isNot(contains('秘密材料')));
      expect(body, contains('[段 1]'));
    }
    expect(report.render(), contains('跨来源检索词对照'));
    report.remove(0);
    expect(report.render(), isNot(contains('跨来源检索词对照')));
    expect(report.render(), isNot(contains('价格变化为 20')));
    expect(report.render(), isNot(contains('[资料 2]')));
  });

  testWidgets(
    'review topic, exclude a paragraph, then protect an unconfirmed export',
    (t) async {
      final site = _Site();
      const channel = MethodChannel('orange_agent/platform');
      final writes = <String>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'chooseResearchDestination') return 'approved';
        expect(call.method, 'savePersonalAttachment');
        writes.add(
          utf8.decode((call.arguments as Map)['content'] as Uint8List),
        );
        throw PlatformException(code: 'LOST_ACK');
      });
      addTearDown(
        () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ResearchDesk(
              gateway: Fixture(),
              model: null,
              client: site,
              current: () => true,
              studioQuestion: (
                text: 'prices',
                count: 0,
                current: () => true,
                verify: () async => true,
              ),
            ),
          ),
        ),
      );
      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> tap(Finder button) async {
        await t.ensureVisible(button);
        await t.pumpAndSettle();
        await t.tap(button);
        await t.pumpAndSettle();
      }

      await t.enterText(key('reader-address'), base.toString());
      await t.pump();
      await tap(find.text('核对并打开网页'));
      await tap(find.text('仅允许此次访问'));
      await tap(key('reader-web-brief'));
      expect(
        t.widget<TextField>(key('web-brief-topic')).controller!.text,
        'prices',
      );
      await tap(key('web-brief-pick-1'));
      await tap(key('web-brief-pick-0'));
      await tap(key('web-brief-add'));
      expect(writes, isEmpty);
      await tap(find.text('另存报告 Markdown'));
      expect(writes.single, contains('[资料 1] prices'));
      expect(writes.single, contains('[段 2] Prices start at 12.'));
      expect(writes.single, isNot(contains('For details see prices')));
      await tap(find.text('另存报告 Markdown'));
      expect(writes, hasLength(1));
      expect(site.reads, 1);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  test('foreground page watches stop on a keyword hit, lateness or the approved bound', () {
    final start = DateTime.utc(2026, 12, 27);
    final source = sample();
    PageWatch plan() => PageWatch(
      source: source,
      minutes: 5,
      maximum: 3,
      keyword: 'prices',
      start: start,
    );
    DateTime slot(int i) => start.add(Duration(minutes: i * 5));
    final limited = plan();
    for (var i = 1; i <= 3; i++) {
      expect(limited.begin(slot(i)), isTrue);
      expect(limited.finish(PageComparison(source, sample(), 'prices')), i < 3);
    }
    expect(limited.begin(slot(4)), isFalse);
    final changed = ReadingPage.snapshot(
      name: 'guide',
      digest: 'b' * 64,
      url: base,
      text: 'Prices start at 24.',
      markup: false,
    );
    final watch = plan();
    expect(watch.begin(slot(1)), isTrue);
    final diff = PageComparison(source, changed, 'prices');
    expect(diff.hit, isTrue);
    expect(watch.finish(diff), isFalse);
    expect(watch.begin(slot(2)), isFalse);
    final late = plan();
    expect(late.begin(slot(1).add(const Duration(seconds: 31))), isFalse);
    expect(late.count, 0);
  });
  test('recheck keeps occurrence counts and refuses other destinations', () {
    ReadingPage snapshot(String text, Uri url) => ReadingPage.snapshot(
      name: 'fixture',
      url: url,
      text: text,
      digest: 'a' * 64,
    );
    final before = snapshot('one\ntwo\none', base);
    final after = snapshot('two\nthree\none', base);
    final diff = ReadingDelta(before, after);
    expect(diff.added, [1]);
    expect(diff.removed, ['one']);
    expect(
      () => ReadingDelta(
        before,
        snapshot('other', Uri.parse('https://dart.dev/index.html')),
      ),
      throwsFormatException,
    );
  });
  test(
    'selected pages require fresh grants and never follow automatically',
    () async {
      final site = _Site();
      final next = sample().links.single.url;
      final snapshots = <ReadingPage>[];
      bool live = true;
      Future<void> run(List<Uri> list, {bool revoke = false}) => readSelection(
        list,
        client: site,
        current: () => live,
        allow: (u, i) async {
          if (revoke) live = false;
          return i == 1;
        },
        receive: snapshots.add,
      );
      await expectLater(run([base, base]), throwsFormatException);
      await expectLater(
        run([base, Uri.parse('http://dart.dev/')]),
        throwsFormatException,
      );
      expect(site.reads, 0);
      await run([base, next]);
      expect(site.reads, 1);
      expect(snapshots.single.url, base);
      await run([base], revoke: true);
      expect(site.reads, 1);
    },
  );
  test('read only article, safe destinations, no ambient credentials', () {
    final page = sample();
    expect(
      page.links.single.url.toString(),
      'https://doc.rust-lang.org/book/ch01.html',
    );
    expect(page.blocks, [
      'For details see prices.',
      'Prices start at 12.',
      'Not selected',
    ]);
    for (final raw in [
      'file:///etc/passwd',
      'https://127.0.0.1/x',
      'https://docs.python.org:444/x',
      'https://user:pass@docs.python.org/x',
      'https://docs.python.org.evil.invalid/a',
      'https://docs.python.org/x?q=secret',
      'https://en.wikipedia.org/wiki/Special:Login',
      'data:text/html,foo',
      'http://dart.dev/',
    ]) {
      expect(permittedPage(Uri.parse(raw)), isFalse, reason: raw);
    }
    expect(
      ResearchClient.parseResults(ResearchClient.searchUri('en', 'orange'), [
        'orange',
        ['Orange', 'Wrong'],
        [],
        [
          'https://en.wikipedia.org/wiki/Orange',
          'https://zh.wikipedia.org/wiki/Orange',
        ],
      ]).single.label,
      'Orange',
    );
    expect(
      () => ResearchClient.searchUri('evil', 'orange'),
      throwsFormatException,
    );
  });
  test('UTF-8 paragraph boundaries and quoted location', () {
    final page = ReadingPage.snapshot(
      name: 'guide',
      text: '橙🍊' * 500,
      digest: 'b' * 64,
    );
    expect(page.blocks.join(), '橙🍊' * 500);
    expect(page.blocks.every((p) => utf8.encode(p).length <= 1050), isTrue);
    expect(page.extract([1, 1]), '[段 2] ${page.blocks[1]}');
    expect(() => page.extract([500]), throwsFormatException);
  });
  test(
    'one authorized literal lookup feeds the answer and never reads a URL',
    () async {
      final model = _Assistant();
      final session = ReadingSession(
        api: model,
        page: sample(),
        identity: 'local',
        codex: true,
        current: () => true,
        progress: (_) {},
      );
      final output = await session.run('What are the prices?', {
        0,
      }, allowFind: true);
      expect(output.sources, [0, 1]);
      expect(output.search, 'prices');
      expect(ReadingSession.findRequest('FIND "prices".', 'prices'), 'prices');
      expect(model.inputs.length, 2);
      expect(model.inputs.first, isNot(contains('start at 12')));
      expect(model.inputs.last, contains('start at 12'));
      expect(model.inputs.join(), isNot(contains('Not selected')));
      expect(
        () => ReadingSession.findRequest(
          'FIND https://dart.dev/',
          'https://dart.dev/',
        ),
        throwsFormatException,
      );
      expect(
        () => ReadingSession.findRequest('FIND secrets', 'only prices'),
        throwsFormatException,
      );
      await expectLater(
        session.run('Repeat', {0}, allowFind: true),
        throwsFormatException,
      );
    },
  );
  test('multi-step snapshot analysis updates evidence and stops at the approved budget', () async {
    ReadingSession session(_Assistant model) => ReadingSession(
      api: model,
      page: sample(),
      identity: 'local',
      codex: true,
      current: () => true,
      progress: (_) {},
    );
    final model = _Assistant(['COUNT prices', 'FIND prices', 'PREV', '12']);
    final result = await session(model)
        .run('Which prices?', {0}, allowFind: true, explore: true);
    expect(result.answer, '12');
    expect(result.sources, [0, 1]);
    expect(result.steps, hasLength(3));
    expect(model.inputs[1], contains('COUNT result: 2'));
    expect(model.inputs[2], contains('start at 12'));
    expect(model.inputs.last, contains('No new paragraph'));
    expect(model.inputs.join(), isNot(contains('Not selected')));
    final denied = _Assistant(['FIND secret']);
    await expectLater(
      session(denied).run('prices', {0}, allowFind: true, explore: true),
      throwsFormatException,
    );
    expect(denied.inputs, hasLength(1));
    final exhausted = _Assistant(['NEXT', 'PREV', 'COUNT prices', 'NEXT']);
    await expectLater(
      session(exhausted).run('prices', {0}, allowFind: true, explore: true),
      throwsFormatException,
    );
    expect(exhausted.inputs, hasLength(4));
    expect(exhausted.inputs.join(), isNot(contains('Not selected')));
    final unauthorized = _Assistant();
    await expectLater(
      session(unauthorized).run('prices', {0}, allowFind: false, explore: true),
      throwsFormatException,
    );
    expect(unauthorized.inputs, isEmpty);
  });

  testWidgets(
    'a studio question is never a search and is rechecked before local analysis',
    (t) async {
      final site = _Site();
      final api = _Assistant();
      var approved = true;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ResearchDesk(
              gateway: api,
              model: 'test',
              client: site,
              current: () => true,
              studioQuestion: (
                text: '哪些价格发生了变化？',
                count: 0,
                current: () => true,
                verify: () async => approved,
              ),
            ),
          ),
        ),
      );
      Future<void> tap(Finder finder) async {
        await t.ensureVisible(finder);
        await t.pumpAndSettle();
        await t.tap(finder);
        await t.pumpAndSettle();
      }

      final address = find.byKey(const ValueKey('reader-address'));
      final question = find.byKey(const ValueKey('reader-question'));
      expect(t.widget<TextField>(address).controller!.text, isEmpty);
      expect(site.reads, 0);
      await t.enterText(address, base.toString());
      await t.pump();
      await tap(find.text('核对并打开网页'));
      await tap(find.text('仅允许此次访问'));
      await tap(find.byKey(const ValueKey('paragraph-0')));
      expect(t.widget<TextField>(question).controller!.text, '哪些价格发生了变化？');
      expect(api.inputs, isEmpty);
      approved = false;
      await tap(find.text('在本机分析'));
      expect(question, findsNothing);
      expect(find.textContaining('工作台来源已变化'), findsOneWidget);
      expect(api.inputs, isEmpty);
      expect(site.reads, 1);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'reader requires per-address approval and clears the page on focus loss',
    (t) async {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final site = _Site();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ResearchDesk(
              gateway: Fixture(),
              model: null,
              current: () => true,
              client: site,
              now: t.binding.clock.now,
            ),
          ),
        ),
      );
      Future<void> tap(String label) async {
        final f = find.text(label);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pumpAndSettle();
      }

      await t.enterText(
        find.byKey(const ValueKey('reader-address')),
        base.toString(),
      );
      await t.pump();
      await tap('核对并打开网页');
      expect(site.reads, 0);
      await tap('取消');
      expect(site.reads, 0);
      await tap('核对并打开网页');
      await tap('仅允许此次访问');
      expect(site.reads, 1);
      expect(find.textContaining('Prices start at'), findsOneWidget);
      await tap('复查网页变化');
      await tap('取消');
      expect(site.reads, 1);
      await tap('定时复查');
      await tap('5 分钟后复查一次');
      await tap('仅允许此次访问');
      expect(find.textContaining('的单次复查'), findsOneWidget);
      expect(t.binding.lifecycleState, AppLifecycleState.resumed);
      await t.pump(const Duration(minutes: 5));
      await t.pumpAndSettle();
      expect(site.reads, 2);
      expect(find.textContaining('新增 0 段'), findsOneWidget);
      await t.pump(const Duration(minutes: 5));
      expect(site.reads, 2);
      await tap('定时复查');
      await tap('5 分钟后复查一次');
      await tap('仅允许此次访问');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      expect(find.textContaining('Prices start at'), findsNothing);
      await t.pump(const Duration(minutes: 5));
      expect(site.reads, 2);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
