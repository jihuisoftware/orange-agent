part of 'reader.dart';

/// Project a known public search form into an empty, native text field. No
/// node, page-provided value, cookie, form target or script survives parsing.
final class SiteForm {
  const SiteForm._(this.action, this._field, this._wikiTitle);
  final Uri action;
  final String _field;
  final bool _wikiTitle;

  bool get localIndex => action.host == 'docs.python.org';

  static SiteForm? _read(dom.Document doc, Uri source) {
    if (doc.querySelector('[form]') != null) return null;
    for (final form in doc.querySelectorAll('form[action]').take(12)) {
      final attrs = form.attributes;
      if ((attrs['method'] ?? 'get').toLowerCase() != 'get' ||
          attrs.containsKey('target') ||
          attrs.containsKey('enctype') ||
          _concealed(form) ||
          form.querySelector(
                'select,textarea,fieldset,[formaction],[formmethod],[formtarget],[formenctype]',
              ) !=
              null) {
        continue;
      }
      final raw = attrs['action']!;
      if (raw.isEmpty ||
          raw.length > 250 ||
          !RegExp(r'^[a-zA-Z0-9:/_.-]+$').hasMatch(raw)) {
        continue;
      }
      final relative = Uri.tryParse(raw);
      if (relative == null || relative.hasScheme && !relative.hasAuthority) {
        continue;
      }
      final action = source.resolveUri(relative);
      if (action.scheme != 'https' ||
          action.authority != source.host ||
          action.userInfo.isNotEmpty) {
        continue;
      }
      final wiki = _wiki.contains(source.host) && action.path == '/w/index.php';
      final python =
          source.host == 'docs.python.org' && action.path == '/3/search.html';
      final mdn =
          source.host == 'developer.mozilla.org' &&
          RegExp(r'^/(en-US|zh-CN|zh-TW|ja|fr|de|es|ko|pt-BR|ru)/search/?$')
              .hasMatch(action.path) &&
          source.pathSegments.first == action.pathSegments.first;
      if (!wiki && !python && !mdn) continue;
      final field = wiki ? 'search' : 'q';
      var count = 0;
      var valid = true;
      var title = false;
      for (final node in form.querySelectorAll('input,button')) {
        final a = node.attributes;
        final name = a['name'];
        final type =
            (a['type'] ?? (node.localName == 'button' ? 'submit' : 'text'))
                .toLowerCase();
        if (type == 'submit' && name == null) continue;
        if (type == 'hidden' &&
            wiki &&
            !title &&
            name == 'title' &&
            a['value'] == 'Special:Search') {
          title = true;
          continue;
        }
        if (node.localName != 'input' ||
            name != field ||
            !const {'text', 'search'}.contains(type) ||
            a.containsKey('disabled') ||
            a.containsKey('readonly') ||
            _concealed(node)) {
          valid = false;
          break;
        }
        count++;
      }
      if (valid && count == 1) return SiteForm._(action, field, title);
    }
    return null;
  }

  static bool _concealed(dom.Element node) {
    for (dom.Element? item = node; item != null; item = item.parent) {
      if (item.attributes.containsKey('hidden') ||
          item.attributes['aria-hidden'] == 'true' ||
          const {
            'script',
            'style',
            'iframe',
            'object',
            'noscript',
            'template',
            'svg',
          }.contains(item.localName)) {
        return true;
      }
    }
    return false;
  }

  SiteQuery prepare(String input) {
    final keyword = input.trim();
    if (keyword.isEmpty ||
        utf8.encode(keyword).length > 200 ||
        keyword != _clean(keyword)) {
      throw const FormatException('请使用简短的公开关键词。');
    }
    // The Python docs use a script-based search. Only the fixed module
    // index is fetched, with a distinct local-search label in the UI.
    final target = localIndex
        ? ResearchClient.searchUri('python', keyword)
        : action.replace(
            queryParameters: {
              _field: keyword,
              if (_wikiTitle) 'title': 'Special:Search',
            },
          );
    return SiteQuery._(this, keyword, target);
  }
}

final class SiteQuery {
  const SiteQuery._(this.form, this.keyword, this.uri);
  final SiteForm form;
  final String keyword;
  final Uri uri;

  List<PageLink> results(String markup) {
    if (form.localIndex) {
      return ResearchClient.moduleResults(uri, markup, keyword);
    }
    final doc = html.parse(markup);
    if (doc.querySelector('base[href]') != null) {
      throw const FormatException('结果页更改了链接基址。');
    }
    for (final node in doc.querySelectorAll(
      'form,nav,script,noscript,template,iframe,style,svg,object,[hidden],[aria-hidden=true]',
    )) {
      node.remove();
    }
    final wiki = _wiki.contains(uri.host);
    final rows = doc.querySelectorAll(
      wiki ? '.mw-search-result-heading a[href]' : 'main a[href]',
    );
    final seen = <Uri>{};
    final hits = <PageLink>[];
    for (final node in rows) {
      final label = _clean(node.text);
      final raw = node.attributes['href']!;
      if (raw.length > 1600 || label.isEmpty) continue;
      final ref = Uri.tryParse(raw);
      if (ref == null) continue;
      final link = uri.resolveUri(ref).removeFragment();
      if (link.host != uri.host ||
          !permittedPage(link) ||
          !wiki && !link.path.startsWith('/${uri.pathSegments.first}/docs/') ||
          !seen.add(link)) {
        continue;
      }
      hits.add((url: link, label: String.fromCharCodes(label.runes.take(100))));
      if (hits.length == 12) break;
    }
    return hits;
  }
}

bool permittedDownload(Uri url) {
  if (!permittedPage(url) || _wiki.contains(url.host)) return false;
  // Limit names as well as hosts. No encoded separators, path parameters
  // or file name supplied by Content-Disposition become local file names.
  return RegExp(
    r'^/(?:[A-Za-z0-9_-][A-Za-z0-9_.-]*/)*[A-Za-z0-9_-][A-Za-z0-9_.-]*\.(txt|md|csv|rst)$',
  ).hasMatch(url.path);
}

String _textMedia(Uri url) => switch (url.path.split('.').last) {
  'md' => 'text/plain, text/markdown',
  'csv' => 'text/plain, text/csv',
  _ => 'text/plain',
};

List<PageLink> _downloadLinks(dom.Document doc, Uri source) {
  final files = <PageLink>[];
  final seen = <Uri>{};
  for (final node in doc.querySelectorAll('a[href]')) {
    final raw = node.attributes['href']!;
    if (raw.length > 1600 || raw.startsWith('#')) continue;
    final parsed = Uri.tryParse(raw);
    if (parsed == null) continue;
    final url = source.resolveUri(parsed);
    if (url.host != source.host || !permittedDownload(url) || !seen.add(url)) {
      continue;
    }
    files.add((url: url, label: url.pathSegments.last));
    if (files.length == 8) break;
  }
  return List.unmodifiable(files);
}

/// Strictly passive bytes. Even CSV and Markdown are saved only as .txt,
/// without content conversion, shell dispatch or automatic opening.
final class TextDownload {
  const TextDownload._(this.url, this.text, this.bytes, this.digest);
  static const limit = 65536;
  final Uri url;
  final String text, digest;
  final List<int> bytes;

  factory TextDownload.read(Uri url, List<int> input) {
    if (!permittedDownload(url) || input.isEmpty || input.length > limit) {
      throw const FormatException('文本地址或大小不符合要求。');
    }
    final bytes = List<int>.unmodifiable(input);
    final String value;
    try {
      value = utf8.decode(bytes);
    } on FormatException {
      throw const FormatException('下载文件不是 UTF-8 文本。');
    }
    if (value.trim().isEmpty ||
        RegExp(
          r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069\ufeff]',
        ).hasMatch(value)) {
      throw const FormatException('下载文件含有不可显示的控制字符或没有正文。');
    }
    return TextDownload._(url, value, bytes, sha256.convert(bytes).toString());
  }
}
