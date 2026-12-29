// Explicit public read acceptance. No personal data, cookies, remote
// search strings, model calls, redirects or writes to the user's profile.
import 'dart:io';

import 'package:orange_desktop/research/reader.dart';
import 'package:orange_desktop/research/report.dart';
import 'package:orange_desktop/research/web_brief.dart';

Future<void> main(List<String> args) async {
  if (args.join(' ') != '--public-json') {
    throw ArgumentError(
      'Requires explicit --public-json for Python docs and MDN',
    );
  }
  final client = ResearchClient();
  try {
    final hits = await client.search('python', 'json');
    final python = Uri.parse('https://docs.python.org/3/library/json.html');
    if (!hits.any((h) => h.url == python)) {
      throw StateError('Missing JSON module');
    }
    final pages = [
      await client.open(python),
      await client.open(
        Uri.parse(
          'https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/JSON',
        ),
      ),
    ];
    final brief = WebBrief.prepare('JSON', pages);
    final notes = brief.notes({
      for (int i = 0; i < brief.passages.length; i++) i,
    }, pages);
    final report = ResearchReport()..addAll(notes);
    final text = report.render();
    if (notes.length != 2 ||
        notes.any(
          (note) =>
              note.match(pages) == null ||
              !text.contains(note.digest) ||
              !text.contains(note.source) ||
              !note.evidence.toLowerCase().contains('json'),
        )) {
      throw StateError('Evidence check failed');
    }
    for (final note in notes) {
      stdout.writeln(
        '${note.source} sha256=${note.digest} paragraphs=${note.paragraphs.map((i) => i + 1).join(",")}',
      );
    }
    stdout.writeln(
      'RESEARCH search=ok sources=2 citations=verified model=none',
    );
  } finally {
    client.cancel();
  }
}
