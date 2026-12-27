import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/research/desk.dart';
import 'package:orange_desktop/research/reader.dart';

import 'chat_gateway_test.dart' show Fixture;

final _mdn = Uri.parse('https://developer.mozilla.org/en-US/docs/Web');
final _file = _mdn.resolve('prices.csv');
const _markup = '''
<form method="GET" action="/en-US/search">
<input type="search" name="q" value="do not copy"><button>Submit</button></form>
<main><p>Only public content.</p>
<a href="prices.csv">download</a>
<a href="https://docs.python.org/prices.csv">other site</a>
<a href="prices.csv?token=aaa">private</a>
</main>
''';
const _hits = '''
<main>
<a href="/en-US/docs/Array#slice">Array results</a>
<a href="/en-US/docs/Array">duplicate</a>
<a href="https://dart.dev/en-US/docs/Array">other</a>
<a href="/en-US/docs/Other?token=t">query</a>
<a href="/en-US/settings">settings</a>
<form><a href="/en-US/docs/Hidden">hidden</a></form>
</main>''';
ReadingPage _page(String body, Uri? url) => ReadingPage.snapshot(
  name: 'manual',
  digest: 'a' * 64,
  markup: true,
  text: '$body<p>Public.</p>',
  url: url,
);

class _Site extends ResearchClient {
  final visits = <Uri>[];
  @override
  Future<ReadingPage> open(Uri url) async {
    visits.add(url);
    return _page(_markup, url);
  }

  @override
  Future<List<PageLink>> submitSearch(SiteQuery query) async {
    visits.add(query.uri);
    return query.results(_hits);
  }

  @override
  Future<TextDownload> download(Uri url) async {
    visits.add(url);
    return TextDownload.read(url, utf8.encode('product,amount\nOrange,17'));
  }
}

Future<void> _start(
  WidgetTester t,
  _Site site, {
  required bool Function() current,
}) async {
  t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ResearchDesk(
          gateway: Fixture(),
          model: null,
          client: site,
          current: current,
        ),
      ),
    ),
  );
}

Future<void> _tap(WidgetTester t, String label) async {
  final f = find.text(label);
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

Future<void> _address(WidgetTester t, Uri url) async {
  await t.enterText(
    find.byKey(const ValueKey('reader-address')),
    url.toString(),
  );
  await t.pump();
}

void main() {
  test('only empty native forms with known GET bindings and same-site result links survive', () {
    final page = _page(_markup, _mdn);
    expect(page.downloads.single.url, _file);
    expect(page.links, isEmpty);
    expect(page.blocks.join(), isNot(contains('do not copy')));
    final query = page.searchForm!.prepare('A & B=3');
    expect(query.uri.queryParameters, {'q': 'A & B=3'});
    expect(permittedPage(query.uri), isFalse);
    expect(query.results(_hits).single.url, _mdn.resolve('Array'));
    expect(_page(_markup, null).searchForm, isNull);
    expect(_page(_markup, null).downloads, isEmpty);
    for (final bad in [
      _markup.replaceFirst('GET', 'post'),
      _markup.replaceFirst('/en-US/search', '//dart.dev/en-US/search'),
      _markup.replaceFirst(
        '/en-US/search',
        'ftp://developer.mozilla.org/en-US/search',
      ),
      _markup.replaceFirst('/en-US/search', '/en-US/search?q=seed'),
      _markup.replaceFirst('/en-US/search', '/en-US/login'),
      _markup.replaceFirst('<button>', '<button formaction="/en-US/logout">'),
      '<base href="//dart.dev/">$_markup',
      '<div hidden>$_markup</div>',
      for (final field in ['password', 'file', 'text', 'hidden'])
        _markup.replaceFirst(
          '<button>',
          '<input name="q" type="$field"><button>',
        ),
    ]) {
      expect(_page(bad, _mdn).searchForm, isNull, reason: bad);
    }
    final wiki = _page(
      '''<form action="/w/index.php">
      <input type="hidden" name="title" value="Special:Search">
      <input name="search"></form>''',
      Uri.parse('https://en.wikipedia.org/wiki/Fruit'),
    );
    final search = wiki.searchForm!.prepare('pear');
    expect(search.uri.queryParameters, {
      'search': 'pear',
      'title': 'Special:Search',
    });
    expect(
      search
          .results(
            '<div class="mw-search-result-heading"><a href="/wiki/Pear">Pear</a></div>',
          )
          .single
          .label,
      'Pear',
    );
    final python = _page(
      '<form action="../search.html"><input name="q"></form>',
      Uri.parse('https://docs.python.org/3/library/json.html'),
    );
    final local = python.searchForm!.prepare('json');
    expect(local.uri.toString(), 'https://docs.python.org/3/py-modindex.html');
    expect(
      local.results('<a href="library/json.html">json</a>').single.label,
      'json',
    );
  });
  test('downloads are immutable, bounded UTF-8 and not executable files', () {
    for (final path in [
      'private.txt?x=y',
      'file.cmd',
      'fake.csv.exe',
      'url%2Fdata.txt',
      'notes.txt#part',
      '//localhost/test.txt',
    ]) {
      expect(permittedDownload(_mdn.resolve(path)), isFalse, reason: path);
    }
    for (final data in [
      <int>[],
      [0],
      [255],
      utf8.encode('\u202eabc'),
      List.filled(65537, 65),
    ]) {
      expect(() => TextDownload.read(_file, data), throwsFormatException);
    }
    final original = utf8.encode('apple');
    final file = TextDownload.read(_file, original);
    original[0] = 0;
    expect(utf8.decode(file.bytes), 'apple');
    expect(() => file.bytes[0] = 0, throwsUnsupportedError);
  });
  testWidgets(
    'query, result navigation and page attachment each need approval; focus loss clears preview',
    (t) async {
      final site = _Site();
      await _start(t, site, current: () => true);
      await _address(t, _mdn);
      await _tap(t, '核对并打开网页');
      await _tap(t, '仅允许此次访问');
      await _tap(t, '站内搜索 · developer.mozilla.org');
      final field = find.byKey(const ValueKey('reader-site-query'));
      expect(t.widget<TextField>(field).controller!.text, isEmpty);
      await t.enterText(field, '[仅本机] 不外发');
      await _tap(t, '核对站内搜索');
      expect(find.textContaining('未发送搜索请求'), findsOneWidget);
      await t.enterText(field, 'Array');
      await _tap(t, '核对站内搜索');
      await _tap(t, '取消');
      expect(site.visits, [_mdn]);
      await _tap(t, '核对站内搜索');
      await _tap(t, '仅允许此次访问');
      await _tap(t, 'Array results');
      await _tap(t, '取消');
      expect(site.visits, [_mdn, _mdn.resolve('/en-US/search?q=Array')]);
      await _tap(t, '可下载的文本 · 1');
      await _tap(t, 'prices.csv');
      expect(site.visits, hasLength(2));
      await _tap(t, '仅允许此次访问');
      expect(find.text('下载预览'), findsOneWidget);
      expect(site.visits.last, _file);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pumpAndSettle();
      expect(find.text('下载预览'), findsNothing);
      expect(find.textContaining('Orange,17'), findsNothing);
      expect(find.textContaining('站内搜索'), findsNothing);
      expect(site.visits, hasLength(3));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  for (final revoke in [false, true]) {
    testWidgets(
      'TXT preview is reusable with no network; ${revoke ? "revocation drops token" : "lost save receipt never replays"}',
      (t) async {
        final site = _Site();
        var current = true;
        await _start(t, site, current: () => current);
        const channel = MethodChannel('orange_agent/platform');
        final messenger = t.binding.defaultBinaryMessenger;
        final actions = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          actions.add(call.method);
          final args = call.arguments as Map;
          if (call.method == 'choosePersonalAttachmentDestination') {
            expect(args['extension'], 'txt');
            expect(
              args['sha256'],
              TextDownload.read(
                _file,
                utf8.encode('product,amount\nOrange,17'),
              ).digest,
            );
            if (revoke) current = false;
            return 'test-token';
          }
          expect(args['token'], 'test-token');
          if (call.method == 'savePersonalAttachment') {
            expect(utf8.decode(args['content']), 'product,amount\nOrange,17');
            throw PlatformException(code: 'receipt_lost');
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await _address(t, _file);
        await _tap(t, '核对并下载文本');
        await _tap(t, '仅允许此次访问');
        await _tap(t, '仅预览');
        expect(actions, isEmpty);
        await _tap(t, 'developer.mozilla.org · prices.csv');
        await _tap(t, '选择新 TXT 文件');
        if (!revoke) {
          await _tap(t, 'developer.mozilla.org · prices.csv');
          expect(find.text('选择新 TXT 文件'), findsNothing);
          await _tap(t, '仅预览');
        }
        expect(actions, [
          'choosePersonalAttachmentDestination',
          revoke
              ? 'discardPersonalAttachmentDestination'
              : 'savePersonalAttachment',
        ]);
        expect(site.visits, [_file]);
        await t.pumpWidget(const SizedBox.shrink());
      },
      skip: !Platform.isMacOS,
    );
  }
}
