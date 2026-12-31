import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:markdown/markdown.dart' as md;

/// Local text only. Markdown never dereferences a link, image, or file path.
class StudioMarkdown extends StatelessWidget {
  const StudioMarkdown(this.source, {super.key});
  final String source;

  static TextSpan inline(md.Node n, ColorScheme colors) {
    if (n is! md.Element) return TextSpan(text: n.textContent);
    if (n.tag == 'img') {
      return TextSpan(text: '[图片未加载 · ${n.attributes["alt"] ?? ""}]');
    }
    if (n.tag == 'br') return const TextSpan(text: '\n');
    final style = switch (n.tag) {
      'strong' => const TextStyle(fontWeight: FontWeight.w700),
      'em' => const TextStyle(fontStyle: FontStyle.italic),
      'del' => const TextStyle(decoration: TextDecoration.lineThrough),
      'code' => TextStyle(
        fontFamily: 'monospace',
        color: colors.primary,
        backgroundColor: colors.surfaceContainerHigh,
      ),
      'a' => TextStyle(color: colors.primary),
      _ => null,
    };
    return TextSpan(
      style: style,
      children: [
        for (final child in n.children ?? const <md.Node>[])
          inline(child, colors),
      ],
    );
  }

  Widget block(BuildContext context, md.Node node) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final element = node is md.Element ? node : null;
    final tag = element?.tag;
    if (tag == 'pre') {
      final code = node.textContent.trimRight();
      final child = element?.children?.firstOrNull;
      final lang = child is md.Element
          ? child.attributes['class']?.replaceFirst('language-', '')
          : null;
      return Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: const Color(0xff202831),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 14, right: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      lang ?? '代码',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xffc7d4df),
                        fontSize: 12,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '复制代码',
                    icon: const Icon(
                      Icons.copy_rounded,
                      size: 16,
                      color: Colors.white70,
                    ),
                    onPressed: () => copyText(context, code),
                  ),
                ],
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(14, 0, 16, 14),
              child: SelectableText.rich(
                _highlight(code),
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13.5,
                  height: 1.55,
                  color: Color(0xffe4ebef),
                ),
              ),
            ),
          ],
        ),
      );
    }
    if (tag == 'table' && element != null) {
      final rows = <List<md.Node>>[
        for (final section
            in (element.children ?? const <md.Node>[]).whereType<md.Element>())
          for (final row
              in (section.children ?? const <md.Node>[])
                  .whereType<md.Element>())
            if (row.tag == 'tr') row.children ?? const <md.Node>[],
      ];
      if (rows.isNotEmpty &&
          rows.first.isNotEmpty &&
          rows.every((r) => r.length == rows.first.length)) {
        final plain = rows
            .map((row) => row.map((cell) => cell.textContent).join('\t'))
            .join('\n');
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextButton.icon(
              onPressed: () => copyText(context, plain),
              icon: const Icon(Icons.copy, size: 16),
              label: const Text('复制表格'),
            ),
            if (rows.length > 300 || rows.first.length > 30)
              SelectableText(plain)
            else
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Table(
                  defaultColumnWidth: const FixedColumnWidth(178),
                  border: TableBorder.all(color: colors.outlineVariant),
                  children: [
                    for (final (i, row) in rows.indexed)
                      TableRow(
                        decoration: BoxDecoration(
                          color: i == 0
                              ? colors.surfaceContainerHigh
                              : i.isEven
                              ? colors.surfaceContainerLow
                              : colors.surface,
                        ),
                        children: [
                          for (final cell in row)
                            Padding(
                              padding: const EdgeInsets.all(10),
                              child: SelectableText.rich(
                                inline(cell, colors),
                                style: i == 0
                                    ? theme.textTheme.titleSmall
                                    : theme.textTheme.bodyMedium,
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
          ],
        );
      }
    }
    if (tag == 'hr') return const Divider();
    if (tag == 'ul' || tag == 'ol') {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (i, item)
              in (element!.children ?? const <md.Node>[]).indexed)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 26,
                    child: Text(
                      tag == 'ol' ? '${i + 1}.' : '•',
                      style: TextStyle(
                        color: colors.primary,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  Expanded(
                    child: SelectableText.rich(
                      inline(item, colors),
                      style: theme.textTheme.bodyLarge,
                    ),
                  ),
                ],
              ),
            ),
        ],
      );
    }
    final body = SelectableText.rich(
      inline(node, colors),
      style: switch (tag) {
        'h1' => theme.textTheme.headlineSmall,
        'h2' || 'h3' || 'h4' || 'h5' || 'h6' =>
          theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
        _ => theme.textTheme.bodyLarge?.copyWith(height: 1.55),
      },
    );
    if (tag == 'blockquote') {
      return Container(
        padding: const EdgeInsets.only(left: 12),
        decoration: BoxDecoration(
          border: Border(left: BorderSide(width: 3, color: colors.primary)),
        ),
        child: body,
      );
    }
    return body;
  }

  static TextSpan _highlight(String code) {
    final pattern = RegExp(
      r'''//[^\n]*|#[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\b(?:class|import|export|def|fn|pub|let|mut|if|return|else|for|while|as|in|async|await|function|const|var|final|true|false|null|int|void|String|struct|enum|match|use|SELECT|FROM|WHERE|\d+)\b''',
    );
    final pieces = <TextSpan>[];
    var cursor = 0;
    for (final m in pattern.allMatches(code)) {
      if (m.start > cursor) {
        pieces.add(TextSpan(text: code.substring(cursor, m.start)));
      }
      final token = m[0]!;
      final color = token.startsWith('//') || token.startsWith('#')
          ? 0xff99aeb7
          : token.startsWith('"') || token.startsWith("'")
          ? 0xff9bdeb5
          : 0xffffac75;
      pieces.add(
        TextSpan(
          text: token,
          style: TextStyle(color: Color(color)),
        ),
      );
      cursor = m.end;
    }
    pieces.add(TextSpan(text: code.substring(cursor)));
    return TextSpan(children: pieces);
  }

  @override
  Widget build(BuildContext context) {
    try {
      final nodes = md.Document(
        encodeHtml: false,
        extensionSet: md.ExtensionSet.gitHubFlavored,
      ).parseLines(source.split('\n'));
      if (nodes.isEmpty) return SelectableText(source);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final n in nodes)
            Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: block(context, n),
            ),
        ],
      );
    } catch (_) {
      return SelectableText(source);
    }
  }
}

Future<void> copyText(BuildContext context, String content) async {
  bool ok = true;
  try {
    await Clipboard.setData(ClipboardData(text: content));
  } catch (_) {
    ok = false;
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(ok ? '已复制' : '剪贴板不可用'),
          duration: const Duration(seconds: 1),
        ),
      );
  }
}
