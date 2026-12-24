// Explicit opt-in public read smoke test. No workspace, login, model or user query.
import 'dart:io';

import 'package:orange_desktop/research/reader.dart';

Future<void> main(List<String> args) async {
  final client = ResearchClient();
  final python = args.contains('--python');
  try {
    final hits = await client.search(
      python ? 'python' : 'en',
      python ? 'json' : 'Rust programming language',
    );
    if (hits.isEmpty) throw StateError('no results');
    final page = await client.open(hits.first.url);
    if (page.blocks.isEmpty || page.find(python ? 'json' : 'Rust').isEmpty) {
      throw StateError('no readable text');
    }
    stdout.writeln(
      'PUBLIC_SEARCH hits=${hits.length} page=true find=true links=${page.links.length}',
    );
  } catch (e) {
    stderr.writeln('PUBLIC_SEARCH failed: ${e.runtimeType}');
    exitCode = 1;
  }
  try {
    final page = await client.open(
      Uri.parse('https://docs.python.org/3/tutorial/index.html'),
    );
    if (page.find('Python').isEmpty) throw StateError('missing page text');
    stdout.writeln(
      'PUBLIC_DOC blocks=${page.blocks.length} links=${page.links.length} find=true',
    );
  } catch (e) {
    stderr.writeln('PUBLIC_DOC failed: ${e.runtimeType}');
    exitCode = 1;
  } finally {
    client.cancel();
  }
}
