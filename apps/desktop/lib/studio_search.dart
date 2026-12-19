import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_reference.dart';
import 'project_location.dart';
import 'src/rust/api/host.dart' show HostWorkspaceRef;
import 'src/rust/api/studio.dart';

/// Line-local hints are not a compiler's cross-file resolution. Do not
/// classify partial matches or obvious comment lines as call sites.
String? sourceHint(StudioMatch hit, String query) {
  if (!RegExp(r'^[a-zA-Z_][a-zA-Z_0-9]*$').hasMatch(query)) return null;
  final line = hit.excerpt.trim();
  if (line.startsWith('//') || line.startsWith('#') || line.startsWith('*')) {
    return null;
  }
  final name = RegExp.escape(query);
  if (RegExp(
    '\\b(fn|struct|enum|trait|type|class|def|function|interface|mod)\\s+$name\\b',
  ).hasMatch(line)) {
    return '声明线索';
  }
  if (RegExp('^(pub\\s+)?(use|import|from|export)\\s+.*\\b$name\\b')
      .hasMatch(line)) {
    return '导入线索';
  }
  if (RegExp('\\b$name\\s*\\(').hasMatch(line)) return '调用线索';
  return null;
}

/// No automatic searches, process execution, path opening or remote transmission.
class StudioSearchDialog extends StatefulWidget {
  const StudioSearchDialog({
    super.key,
    required this.handle,
    required this.projectId,
    required this.scope,
    required this.authorized,
    this.location,
    this.expectedSha256,
  });
  final String handle, projectId;
  final HostWorkspaceRef scope;
  final bool Function() authorized;
  final ProjectLocation? location;
  final String? expectedSha256;

  @override
  State<StudioSearchDialog> createState() => _StudioSearchDialogState();
}

class _StudioSearchDialogState extends State<StudioSearchDialog>
    with WidgetsBindingObserver {
  final directory = TextEditingController(text: '.');
  final query = TextEditingController();
  final pattern = TextEditingController(text: '**/*.rs');
  StudioSearch? results;
  StudioMatch? selected;
  StudioAttachment? preview;
  bool busy = false, sensitive = true;
  Timer? monitor;
  String? message;
  int epoch = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.location case final location?) {
      pattern.text = location.path.endsWith('.dart') ? '**/*.dart' : '**/*.rs';
      unawaited(openLocation(location));
    }
    monitor = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted &&
          !widget.authorized() &&
          (busy || results != null || preview != null)) {
        reset('当前项目授权已变化，请重新打开。');
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    monitor?.cancel();
    directory.dispose();
    pattern.dispose();
    query.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      reset('临时结果已清除，请重新搜索。');
      query.clear();
      directory.text = '.';
      pattern.text = '**/*.rs';
    }
  }

  void reset([String? notice]) {
    setState(() {
      epoch++;
      message = notice;
      results = null;
      selected = null;
      preview = null;
      busy = false;
    });
  }

  Future<void> openLocation(ProjectLocation at) async {
    if (!widget.authorized() || busy) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      selected = null;
      results = null;
      message = null;
      preview = null;
    });
    try {
      final current = await studioAttachment(
        handle: widget.handle,
        projectId: widget.projectId,
        scope: widget.scope,
        path: at.path,
      );
      if (!mounted || n != epoch || !widget.authorized()) return;
      if (widget.expectedSha256 != null &&
          current.sha256 != widget.expectedSha256) {
        throw StateError('changed');
      }
      final hit = StudioMatch(
        path: at.path,
        line: at.line,
        sha256: current.sha256,
        excerpt: at.text,
        shortened: false,
      );
      final value = await readStudioSource(
        handle: widget.handle,
        projectId: widget.projectId,
        scope: widget.scope,
        hit: hit,
      );
      if (!mounted || n != epoch) return;
      if (!widget.authorized() ||
          value.sha256 != current.sha256 ||
          const LineSplitter().convert(value.text).first != at.text) {
        throw StateError('changed');
      }
      setState(() {
        busy = false;
        selected = hit;
        preview = value;
      });
    } catch (_) {
      if (mounted && n == epoch) reset('授权或差异行已变化。请重新检查源码和候选。');
    } finally {
      if (mounted && n == epoch && busy) reset('授权已变化。');
    }
  }

  Future<void> search() async {
    if (busy || !widget.authorized() || query.text.trim().isEmpty) return;
    reset();
    final n = epoch;
    setState(() => busy = true);
    try {
      final response = await searchStudioSource(
        handle: widget.handle,
        projectId: widget.projectId,
        scope: widget.scope,
        directory: directory.text.trim(),
        pattern: pattern.text.trim(),
        query: query.text,
        caseSensitive: sensitive,
      );
      if (!mounted || n != epoch) return;
      if (!widget.authorized()) {
        reset('授权已变化。');
        return;
      }
      setState(() {
        if (widget.location == null) {
          results = response;
        } else {
          final declarations = <StudioMatch>[], rest = <StudioMatch>[];
          for (final row in response.hits) {
            (sourceHint(row, query.text) == '声明线索' ? declarations : rest).add(
              row,
            );
          }
          results = StudioSearch(
            hits: [...declarations, ...rest],
            files: response.files,
            bytes: response.bytes,
            incomplete: response.incomplete,
          );
        }
        busy = false;
      });
    } catch (_) {
      if (mounted && n == epoch) reset('请检查授权、项目内目录、文件通配符和搜索词。');
    }
  }

  Future<void> read(StudioMatch hit, {bool attach = false}) async {
    if (busy || !widget.authorized()) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      message = null;
    });
    final handle = widget.handle,
        project = widget.projectId,
        scope = widget.scope;
    final valid = widget.authorized;
    Future<StudioAttachment> refresh() => readStudioSource(
      handle: handle,
      projectId: project,
      scope: scope,
      hit: hit,
    );
    try {
      final current = await refresh();
      if (!mounted || n != epoch) return;
      if (!valid() || (attach && (current != preview || hit != selected))) {
        reset('源码或权限发生变化，请重新搜索。');
        return;
      }
      if (attach) {
        Navigator.pop(
          context,
          ChatReference(
            '${hit.path}:${hit.line} · ${hit.sha256.substring(0, 12)}',
            current.text,
            () async => valid() && await refresh() == current && valid(),
          ),
        );
        return;
      }
      setState(() {
        selected = hit;
        preview = current;
        busy = false;
      });
    } catch (_) {
      if (mounted && n == epoch) reset('原文件或授权已变化，未使用旧摘录。请重新搜索。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final response = results, hit = selected, excerpt = preview;
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.location == null ? '在项目中查找源码' : '核对当前源码与引用'),
      content: SizedBox(
        width: 680,
        height: 500,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.location case final at? when widget.authorized()) ...[
              const Text('只读核对当前目录。符号查找使用文本匹配，不会批准修改或发送源码。'),
              SizedBox(
                height: 48,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      TextButton(
                        onPressed: busy ? null : () => openLocation(at),
                        child: Text('差异行 ${at.line}'),
                      ),
                      for (final symbol in at.symbols)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ActionChip(
                            key: ValueKey('repo-pivot-$symbol'),
                            label: Text(symbol),
                            onPressed: busy
                                ? null
                                : () {
                                    query.text = symbol;
                                    unawaited(search());
                                  },
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            if (hit == null) ...[
              TextField(
                controller: query,
                key: const ValueKey('repo-query'),
                decoration: const InputDecoration(
                  labelText: '搜索文字或符号',
                  hintText: '例如 studio_models',
                ),
                onChanged: (_) => reset(),
                onSubmitted: (_) => search(),
              ),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: directory,
                      onChanged: (_) => reset(),
                      decoration: const InputDecoration(labelText: '项目内目录'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: pattern,
                      onChanged: (_) => reset(),
                      decoration: const InputDecoration(
                        labelText: '文件范围',
                        hintText: '**/*.dart',
                      ),
                    ),
                  ),
                ],
              ),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilterChip(
                    selected: sensitive,
                    onSelected: (v) {
                      sensitive = v;
                      reset();
                    },
                    label: const Text('区分大小写'),
                  ),
                  FilledButton.tonalIcon(
                    key: const ValueKey('repo-search'),
                    onPressed:
                        busy ||
                            query.text.trim().isEmpty ||
                            !widget.authorized()
                        ? null
                        : search,
                    icon: const Icon(Icons.search),
                    label: const Text('搜索'),
                  ),
                ],
              ),
            ],
            if (busy) const LinearProgressIndicator(),
            if (message != null)
              Text(message!, style: TextStyle(color: theme.colorScheme.error)),
            if (hit != null && excerpt != null) ...[
              SelectableText(
                '${hit.path}:${hit.line}',
                style: theme.textTheme.titleMedium,
              ),
              Text('SHA-256 · ${hit.sha256.substring(0, 16)}…  从匹配行开始，最多 10 行'),
              const SizedBox(height: 12),
              Expanded(
                child: SingleChildScrollView(
                  child: SelectableText(
                    excerpt.text
                        .split('\n')
                        .asMap()
                        .entries
                        .where(
                          (e) =>
                              e.key == 0 ||
                              e.value.isNotEmpty ||
                              e.key < excerpt.text.split('\n').length - 1,
                        )
                        .map((e) => '${hit.line + e.key}  ${e.value}')
                        .join('\n'),
                    key: const ValueKey('repo-context'),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      height: 1.6,
                    ),
                  ),
                ),
              ),
              if (excerpt.truncated) const Text('仅展示文件片段。'),
            ] else if (response != null) ...[
              Text(
                '读取 ${response.files} 个文件 · ${response.bytes} 字节 · ${response.hits.length} 处匹配',
              ),
              if (response.incomplete)
                const Text('部分文件被跳过或结果已截断，请缩小搜索目录或文件范围。'),
              Expanded(
                child: ListView.builder(
                  itemCount: response.hits.length,
                  itemBuilder: (context, i) {
                    final row = response.hits[i];
                    final hint = sourceHint(row, query.text);
                    return ListTile(
                      key: ValueKey('repo-match-$i'),
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '${row.path}:${row.line}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        [
                          ?hint,
                          row.excerpt.trim(),
                          if (row.shortened) '…',
                        ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: busy ? null : () => read(row),
                    );
                  },
                ),
              ),
            ] else
              const Expanded(
                child: SingleChildScrollView(
                  child: Text(
                    '只读搜索已授权项目，不发送源码。每次最多检查 200 个候选文件，返回最多 60 个匹配行。输入相对目录和文件范围可缩小搜索。',
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        if (hit != null) ...[
          TextButton(
            onPressed: busy
                ? null
                : () => setState(() {
                    selected = null;
                    preview = null;
                  }),
            child: Text(results == null ? '查找其他符号' : '返回列表'),
          ),
          if (widget.location == null)
            FilledButton(
              key: const ValueKey('repo-attach'),
              onPressed: busy ? null : () => read(hit, attach: true),
              child: const Text('引用这一段'),
            ),
        ],
      ],
    );
  }
}
