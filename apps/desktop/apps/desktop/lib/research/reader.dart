// Reader mode: user-chosen public HTTPS pages, parsed as inert data. No
// script, image, ambient form submission, cookie, redirect, or subresource load.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;

import '../tool_capabilities.dart';
import 'workbook.dart';

part 'page_actions.dart';

typedef PageLink = ({String label, Uri url});
const _wiki = {'zh.wikipedia.org', 'en.wikipedia.org'};
const researchHosts = {
  ..._wiki,
  'docs.python.org',
  'doc.rust-lang.org',
  'dart.dev',
  'docs.flutter.dev',
  'developer.mozilla.org',
};
const _maxBytes = 2 * 1024 * 1024;

bool permittedPage(Uri uri) {
  if (uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.authority != uri.host ||
      !researchHosts.contains(uri.host) ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.toString().length > 1600 ||
      uri.path.isEmpty) {
    return false;
  }
  if (_wiki.contains(uri.host)) {
    return uri.path.startsWith('/wiki/') &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments.last.isNotEmpty &&
        !uri.pathSegments.last.contains(':');
  }
  return true;
}

String _clean(String text) => text
    .replaceAll(
      RegExp(
        r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]',
      ),
      '',
    )
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

class ReadingPage {
  ReadingPage._(
    this.name,
    this.url,
    this.digest,
    this.blocks,
    this.links,
    this.searchForm,
    this.downloads,
    this.truncated,
    this.sheet,
    this.tableWarning,
  );
  final String name, digest;
  final Uri? url;
  final List<String> blocks;
  final List<PageLink> links;
  final SiteForm? searchForm;
  final List<PageLink> downloads;
  final bool truncated;
  final CsvSheet? sheet;
  final String? tableWarning;

  static ReadingPage snapshot({
    required String name,
    required String text,
    required String digest,
    bool markup = false,
    bool csv = false,
    Uri? url,
  }) {
    if (name.isEmpty ||
        !RegExp('^[0-9a-f]{64}\$').hasMatch(digest) ||
        utf8.encode(text).length > _maxBytes ||
        (url != null && !permittedPage(url))) {
      throw const FormatException('无效的来源或内容太大。');
    }
    final sections = <String>[];
    final links = <PageLink>[];
    SiteForm? searchForm;
    List<PageLink> downloads = const [];
    var truncated = false;
    var count = 0;
    void add(String raw) {
      final clean = _clean(raw);
      if (clean.isEmpty) return;
      final chars = clean.runes;
      final segment = StringBuffer();
      var length = 0;
      void flush() {
        if (segment.isNotEmpty) sections.add(segment.toString());
        segment.clear();
        length = 0;
      }

      for (final char in chars) {
        final bytes = char < 128
            ? 1
            : char < 2048
            ? 2
            : char <= 65535
            ? 3
            : 4;
        if (length + bytes > 1050) flush();
        if (sections.length >= 600 || count + bytes > 320000) {
          truncated = true;
          return;
        }
        segment.writeCharCode(char);
        length += bytes;
        count += bytes;
      }
      flush();
    }

    var title = _clean(name);
    if (markup) {
      final doc = html.parse(text);
      if (url != null && doc.querySelector('base[href]') == null) {
        searchForm = SiteForm._read(doc, url);
      }
      for (final node in doc.querySelectorAll(
        'script,style,iframe,noscript,object,embed,template,svg,[hidden],[aria-hidden=true],form,input,textarea,select,button',
      )) {
        node.remove();
      }
      if (url != null && doc.querySelector('base[href]') == null) {
        downloads = _downloadLinks(doc, url);
      }
      for (final nav in doc.querySelectorAll('nav')) {
        nav.remove();
      }
      final body = doc.querySelector('main,article') ?? doc.body;
      if (body == null) throw const FormatException('页面无可读正文。');
      final label = doc.querySelector('title')?.text;
      if (url != null && label != null && _clean(label).isNotEmpty) {
        title = _clean(label);
      }
      for (final node in body.querySelectorAll(
        'h1,h2,h3,h4,p,pre,li,blockquote,tr',
      )) {
        if (node.querySelector('p,pre,li,blockquote,tr') != null) continue;
        add(node.text);
        if (truncated) break;
      }
      if (sections.isEmpty) add(body.text);
      if (url != null) {
        final seen = <Uri>{url};
        for (final node in body.querySelectorAll('a[href]')) {
          final raw = node.attributes['href']!;
          if (raw.length > 1600 || raw.startsWith('#')) continue;
          final parsed = Uri.tryParse(raw);
          if (parsed == null) continue;
          final dest = url.resolveUri(parsed).removeFragment();
          final name = _clean(node.text);
          if (name.isNotEmpty &&
              permittedPage(dest) &&
              !permittedDownload(dest) &&
              seen.add(dest)) {
            links.add((
              label: String.fromCharCodes(name.runes.take(100)),
              url: dest,
            ));
          }
          if (links.length == 24) break;
        }
      }
    } else {
      for (final section in const LineSplitter().convert(text)) {
        add(section);
        if (truncated) break;
      }
    }
    if (sections.isEmpty) throw const FormatException('没有可读取的文本。');
    CsvSheet? sheet;
    String? warning;
    if (csv && url == null && !markup) {
      try {
        sheet = CsvSheet.parse(text);
      } on FormatException catch (e) {
        warning = e.message;
      }
    }
    return ReadingPage._(
      String.fromCharCodes(title.runes.take(140)),
      url,
      digest,
      List.unmodifiable(sections),
      List.unmodifiable(links),
      searchForm,
      downloads,
      truncated,
      sheet,
      warning,
    );
  }

  List<int> find(String query) {
    final q = query.toLowerCase().trim();
    return [
      for (final (i, p) in blocks.indexed)
        if (p.toLowerCase().contains(q)) i,
    ];
  }

  String extract(Iterable<int> indexes) {
    final ids = indexes.toSet().toList()..sort();
    if (ids.isEmpty || ids.any((i) => i < 0 || i >= blocks.length)) {
      throw const FormatException('请选择有效段落。');
    }
    return [for (final i in ids) '[段 ${i + 1}] ${blocks[i]}'].join('\n');
  }
}

class ResearchClient {
  HttpClient? _active;
  void cancel() {
    _active?.close(force: true);
    _active = null;
  }

  Future<List<int>> _get(
    Uri url,
    String accept, {
    int bound = _maxBytes,
    bool utf8Only = false,
  }) async {
    if (_active != null) throw const FormatException('请先结束上次读取。');
    final http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..findProxy = ((_) => 'DIRECT')
      ..userAgent =
          'OrangeAgent/0.7 (https://github.com/jihuisoftware/orange-agent)';
    _active = http;
    Future<List<int>> load() async {
      final request = await http.getUrl(url);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, accept);
      final response = await request.close();
      final type = response.headers.contentType;
      if (response.statusCode != 200 ||
          response.contentLength > bound ||
          type == null ||
          !accept.split(', ').contains(type.mimeType) ||
          (utf8Only &&
              !const {
                null,
                'utf-8',
                'us-ascii',
              }.contains(type.charset?.toLowerCase()))) {
        throw const FormatException('站点拒绝访问、要求跳转或返回了不支持的内容。');
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        if (bytes.length + chunk.length > bound) {
          throw FormatException('读取内容超过 ${bound ~/ 1024} KiB。');
        }
        bytes.addAll(chunk);
      }
      return bytes;
    }

    try {
      return await load().timeout(const Duration(seconds: 22));
    } finally {
      http.close(force: true);
      if (identical(_active, http)) _active = null;
    }
  }

  static Uri searchUri(String language, String query) {
    final host = '$language.wikipedia.org';
    final q = query.trim();
    if ((language != 'python' && !_wiki.contains(host)) ||
        q.isEmpty ||
        utf8.encode(q).length > 200 ||
        q != _clean(q)) {
      throw const FormatException('请使用简短的公开关键词。');
    }
    if (language == 'python') {
      return Uri.https('docs.python.org', '/3/py-modindex.html');
    }
    return Uri.https(host, '/w/api.php', {
      'action': 'opensearch',
      'search': q,
      'limit': '8',
      'format': 'json',
      'namespace': '0',
    });
  }

  Future<List<PageLink>> search(String language, String query) async {
    final uri = searchUri(language, query);
    if (language == 'python') {
      final bytes = await _get(uri, 'text/html');
      return Isolate.run(() => moduleResults(uri, utf8.decode(bytes), query));
    }
    final bytes = await _get(uri, 'application/json');
    return parseResults(uri, jsonDecode(utf8.decode(bytes)));
  }

  // Download a fixed index; the user's keywords stay local.
  static List<PageLink> moduleResults(Uri uri, String source, String query) {
    final doc = html.parse(source);
    final q = query.trim().toLowerCase();
    final hits = <PageLink>[];
    final seen = <Uri>{};
    for (final node in doc.querySelectorAll('a[href]')) {
      final label = _clean(node.text);
      if (label.isEmpty || !label.toLowerCase().contains(q)) continue;
      final ref = Uri.tryParse(node.attributes['href']!);
      if (ref == null) continue;
      final link = uri.resolveUri(ref).removeFragment();
      if (permittedPage(link) &&
          link.host == 'docs.python.org' &&
          link.path.startsWith('/3/library/') &&
          seen.add(link)) {
        hits.add((
          label: String.fromCharCodes(label.runes.take(100)),
          url: link,
        ));
      }
      if (hits.length == 12) break;
    }
    return hits;
  }

  static List<PageLink> parseResults(Uri uri, Object? data) {
    if (data is! List ||
        data.length != 4 ||
        data[1] is! List ||
        data[3] is! List) {
      throw const FormatException('搜索结果格式异常。');
    }
    final labels = data[1] as List, urls = data[3] as List;
    if (labels.length != urls.length || labels.length > 8) {
      throw const FormatException('搜索结果数量异常。');
    }
    final results = <PageLink>[];
    for (final (i, raw) in urls.indexed) {
      if (raw is! String || labels[i] is! String) continue;
      final url = Uri.tryParse(raw);
      if (url != null && url.host == uri.host && permittedPage(url)) {
        results.add((
          label: String.fromCharCodes(_clean(labels[i]).runes.take(100)),
          url: url,
        ));
      }
    }
    return results;
  }

  Future<ReadingPage> open(Uri url) async {
    if (!permittedPage(url)) {
      throw const FormatException('仅支持列出的 HTTPS 站点，不能含登录信息、查询串或片段。');
    }
    final bytes = await _get(url, 'text/html');
    return Isolate.run(
      () => ReadingPage.snapshot(
        name: url.host,
        text: utf8.decode(bytes),
        digest: sha256.convert(bytes).toString(),
        markup: true,
        url: url,
      ),
    );
  }

  Future<List<PageLink>> submitSearch(SiteQuery query) async {
    final uri = query.uri;
    final bytes = await _get(uri, 'text/html');
    return Isolate.run(() => query.results(utf8.decode(bytes)));
  }

  Future<TextDownload> download(Uri url) async {
    if (!permittedDownload(url)) {
      throw const FormatException('只支持指定文档站点的公开文本文件。');
    }
    final bytes = await _get(
      url,
      _textMedia(url),
      bound: TextDownload.limit,
      utf8Only: true,
    );
    return TextDownload.read(url, bytes);
  }
}

/// A closed list of links chosen by the reader. No traversal, retries or
/// implicit permission to follow links from the newly opened pages.
Future<void> readSelection(
  List<Uri> urls, {
  required ResearchClient client,
  required bool Function() current,
  required Future<bool> Function(Uri, int) allow,
  required void Function(ReadingPage) receive,
  Future<bool> Function()? verify,
}) async {
  final selected = List<Uri>.unmodifiable(urls);
  if (selected.isEmpty ||
      selected.length > PersonalTool.pages.limit ||
      selected.toSet().length != selected.length ||
      !selected.every(permittedPage)) {
    throw const FormatException('请选择 1 至 3 个不同的公开网页。');
  }
  for (final (i, url) in selected.indexed) {
    if (!current() || !await allow(url, i + 1) || !current()) return;
    if (verify != null && (!await verify() || !current())) return;
    final page = await client.open(url);
    if (!current() || (verify != null && (!await verify() || !current()))) {
      return;
    }
    if (page.url != url) throw const FormatException('页面来源已变化，停止访问。');
    receive(page);
  }
}

/// Compare occurrences, not just sets. A re-ordered paragraph is unchanged.
class ReadingDelta {
  final List<int> added;
  final List<String> removed;
  final bool partial;
  const ReadingDelta._(this.added, this.removed, this.partial);

  factory ReadingDelta(ReadingPage before, ReadingPage after) {
    final url = before.url;
    if (url == null || !permittedPage(url) || url != after.url) {
      throw const FormatException('复查页面来源已变化。');
    }
    final counts = <String, int>{};
    for (final text in before.blocks) {
      counts[text] = (counts[text] ?? 0) + 1;
    }
    final added = <int>[];
    for (final (i, text) in after.blocks.indexed) {
      final n = counts[text] ?? 0;
      if (n > 0) {
        counts[text] = n - 1;
      } else {
        added.add(i);
      }
    }
    final removed = <String>[];
    for (final text in before.blocks) {
      final n = counts[text] ?? 0;
      if (n > 0) {
        removed.add(text);
        counts[text] = n - 1;
      }
    }
    return ReadingDelta._(
      List.unmodifiable(added),
      List.unmodifiable(removed),
      before.truncated || after.truncated,
    );
  }
}
