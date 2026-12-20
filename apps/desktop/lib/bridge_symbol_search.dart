import 'dart:convert';

import 'src/rust/api/studio.dart';

/// A naming convention lookup, not a parser. Never broaden a search to the
/// entire workspace after an invalid or unavailable source directory.
typedef BridgeSymbol = ({String rust, String dart});
typedef SymbolSearch = Future<StudioSearch> Function(
  String directory,
  String pattern,
  String query,
);

BridgeSymbol? bridgeSymbol(String raw) {
  final name = raw.trim();
  if (name.length > 128 ||
      !RegExp(r'^[a-z][a-zA-Z0-9]*(?:_[a-z][a-z0-9]*)*$').hasMatch(name) ||
      (name.contains('_') && name != name.toLowerCase())) {
    return null;
  }
  if (name.contains('_')) {
    final parts = name.split('_');
    return (
      rust: name,
      dart:
          parts.first +
          parts.skip(1).map((s) => s[0].toUpperCase() + s.substring(1)).join(),
    );
  }
  final snake = name.replaceAllMapped(
    RegExp('[A-Z]'),
    (m) => '_${m[0]!.toLowerCase()}',
  );
  return (rust: snake, dart: name);
}

bool validSymbolDirectory(String directory) =>
    directory == '.' ||
    utf8.encode(directory).length <= 512 &&
        directory
            .split('/')
            .every(
              (part) =>
                  part.isNotEmpty &&
                  !part.startsWith('.') &&
                  !RegExp(r'[:\\\x00-\x1F\x7F]').hasMatch(part),
            );

Future<StudioSearch> findBridgeSymbol({
  required BridgeSymbol symbol,
  required String rust,
  required String dart,
  required bool Function() active,
  required SymbolSearch search,
}) async {
  void check() {
    if (!active()) throw StateError('Search no longer active');
  }

  if (!validSymbolDirectory(rust) || !validSymbolDirectory(dart)) {
    throw const FormatException('Invalid source root');
  }
  check();
  final native = await search(rust, '**/*.rs', symbol.rust);
  check();
  final client = await search(dart, '**/*.dart', symbol.dart);
  check();
  List<StudioMatch> exact(StudioSearch response, String name) {
    final token = RegExp(
      '(?<![a-zA-Z0-9_\\u0080-\\uFFFF\\x24])${RegExp.escape(name)}(?![a-zA-Z0-9_\\u0080-\\uFFFF\\x24])',
    );
    return response.hits.where((r) => token.hasMatch(r.excerpt)).toList();
  }

  final a = exact(native, symbol.rust), b = exact(client, symbol.dart);
  // Interleave both sides so a common name cannot crowd out the other language.
  final hits = <StudioMatch>[];
  for (var i = 0; hits.length < 60 && (i < a.length || i < b.length); i++) {
    if (i < a.length) hits.add(a[i]);
    if (i < b.length && hits.length < 60) hits.add(b[i]);
  }
  return StudioSearch(
    hits: hits,
    files: native.files + client.files,
    bytes: (int.parse(native.bytes) + int.parse(client.bytes)).toString(),
    incomplete:
        native.incomplete ||
        client.incomplete ||
        a.length + b.length > hits.length ||
        native.hits.any((r) => r.shortened) ||
        client.hits.any((r) => r.shortened),
  );
}
