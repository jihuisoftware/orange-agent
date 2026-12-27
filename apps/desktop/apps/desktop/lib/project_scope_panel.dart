part of 'project_report_panel.dart';

bool _scoped(ProjectReportView? report) =>
    report != null &&
    report.language == 'dart' &&
    report.paths.any((s) => s == 'pubspec.lock' || s.endsWith('/pubspec.lock'));

bool _canReplace(String name) =>
    RegExp(r'^(?:(?:apps|packages)/[^/]+/)?lib/.+\.dart$').hasMatch(name) &&
    !name.contains('/src/rust/') &&
    !name.contains('/generated/') &&
    !name.contains('frb_generated') &&
    !['_test.dart', '.g.dart', '.freezed.dart'].any(name.endsWith);

bool canPatchProjectSource(String language, String path) {
  final parts = path.split('/');
  if (parts.any(
    (p) =>
        p.isEmpty ||
        p.startsWith('.') ||
        const {
          'generated',
          'vendor',
          'test',
          'tests',
          '__tests__',
          'fixtures',
          'node_modules',
          '__pycache__',
        }.contains(p),
  )) {
    return false;
  }
  final name = parts.last;
  return switch (language) {
    'dart' => path.startsWith('lib/') && _canReplace(path),
    'rust' =>
      parts.contains('src') &&
          name.endsWith('.rs') &&
          !name.endsWith('_test.rs'),
    'python' =>
      path.startsWith('src/') &&
          name.endsWith('.py') &&
          name != '__init__.py' &&
          !name.startsWith('test_') &&
          !name.endsWith('_test.py'),
    'typescript' =>
      path.startsWith('src/') &&
          name.endsWith('.ts') &&
          !name.startsWith('test_') &&
          !['.spec.ts', '.test.ts', '.d.ts'].any(name.endsWith),
    _ => false,
  };
}

bool _sourceRepair(ProjectReportView? r) =>
    r != null &&
    !_scoped(r) &&
    supportsTestRepair(r.language) &&
    r.coding == null &&
    (r.failed > 0 || r.passed == 0) &&
    const {'checked', 'unresolved'}.contains(r.phase);

/// The helper and host independently derive the immutable test/dependency set.
/// This editor only stages candidate replacements; it never receives edit tokens.
class _ScopeEditor extends StatefulWidget {
  const _ScopeEditor({
    required this.report,
    required this.session,
    required this.project,
    required this.handle,
    required this.scope,
    required this.onPreview,
    required this.onAgent,
    required this.checkedDeviceBatch,
    this.retry,
    super.key,
  });
  final ProjectReportView report;
  final String? project;
  final String handle, session;
  final HostWorkspaceRef scope;
  final ValueChanged<String> onPreview;
  final ValueChanged<CodexRepairPlan>? onAgent;
  final CheckedDeviceBatch? checkedDeviceBatch;
  final String? retry;

  @override
  State<_ScopeEditor> createState() => _ScopeEditorState();
}

class _ScopeEditorState extends State<_ScopeEditor> {
  final drafts = <String>{};
  final Map<String, ({String before, String after})> edits = {};
  String? reading, sourcePath, sourceNote;
  studio.StudioAttachment? source;
  bool get fullProject => !_scoped(widget.report);

  @override
  void initState() {
    super.initState();
    // Only the current foreground session can return its own encoded draft.
    if (fullProject && widget.retry != null) {
      for (final item in jsonDecode(widget.retry!) as List) {
        final path = item['key'] as String;
        if (widget.report.paths.contains(path) &&
            canPatchProjectSource(widget.report.language, path)) {
          edits[path] = (
            before: item['before'] as String,
            after: item['after'] as String,
          );
        }
      }
    }
  }

  Future<void> inspect(String path) async {
    final project = widget.project;
    if (project == null || reading != null) return;
    final close = sourcePath == path;
    setState(() {
      source = null;
      sourceNote = null;
      sourcePath = close ? null : path;
      reading = close ? null : path;
    });
    if (close) return;
    try {
      final file = await studio.studioAttachment(
        handle: widget.handle,
        projectId: project,
        scope: widget.scope,
        path: path,
      );
      if (!mounted || sourcePath != path) return;
      await runProjectDesk(
        handle: widget.handle,
        request: ProjectDeskRequest(
          scope: widget.scope,
          session: widget.session,
          operation: 'validate',
          reviewed: widget.report.fingerprint,
          goal: '',
          declarations: '',
        ),
      );
      if (mounted && sourcePath == path && file.path == path) {
        setState(() => source = file);
      }
    } catch (_) {
      if (mounted && sourcePath == path) {
        setState(() => sourceNote = '文件或授权已变化，请重新运行测试。');
      }
    } finally {
      if (mounted) setState(() => reading = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final candidates = widget.report.paths
        .where(
          (path) => fullProject
              ? canPatchProjectSource(widget.report.language, path)
              : _canReplace(path),
        )
        .toList();
    if (candidates.isEmpty) return const SizedBox.shrink();
    final encoded = jsonEncode([
      for (final pair in edits.entries)
        {
          'key': pair.key,
          'before': pair.value.before,
          'after': pair.value.after,
        },
    ]);
    final valid =
        edits.isNotEmpty &&
        edits.length <= 8 &&
        edits.values.every(
          (e) =>
              e.before.trim().isNotEmpty &&
              e.before != e.after &&
              utf8.encode(e.before).length + utf8.encode(e.after).length <=
                  8192,
        ) &&
        utf8.encode(encoded).length <= 16000;
    return ExpansionTile(
      key: const ValueKey('scope-editor'),
      initiallyExpanded: widget.checkedDeviceBatch != null || edits.isNotEmpty,
      title: Text(fullProject ? '手动修订并复测' : '准备局部补丁'),
      subtitle: Text('${candidates.length} 个候选文件 · 已选 ${edits.length}/8'),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('每个文件填写一段唯一的原文和替换内容。测试、导入与清单不可改。通过后再审阅差异。'),
        if (!fullProject &&
            ChatGateway(widget.handle).codexPreview &&
            widget.project != null &&
            edits.values.every((e) => e.before.isEmpty && e.after.isEmpty))
          ProjectBatch(
            gateway: ChatGateway(widget.handle),
            task: ProjectRepairRequest(
              scope: widget.scope,
              project: widget.project!,
              session: widget.session,
              reviewed: widget.report.fingerprint,
              objective: '',
            ),
            paths: edits.keys.toList(),
            rejected: widget.report.phase == 'unresolved',
            onAgent: widget.onAgent,
            checkedDeviceBatch: widget.checkedDeviceBatch,
            onDraft: (patch) {
              if (!patch.keys.every(candidates.contains)) return;
              setState(() {
                drafts
                  ..clear()
                  ..addAll(patch.keys);
                edits
                  ..clear()
                  ..addAll(patch);
              });
            },
          ),
        for (final path in candidates) ...[
          CheckboxListTile(
            key: ValueKey('scope-select-$path'),
            title: Text(path),
            value: edits.containsKey(path),
            onChanged: !edits.containsKey(path) && edits.length >= 8
                ? null
                : (v) => setState(() {
                    if (v == true) {
                      edits[path] = (before: '', after: '');
                    } else {
                      edits.remove(path);
                      drafts.remove(path);
                      if (sourcePath == path) {
                        sourcePath = null;
                        source = null;
                        sourceNote = null;
                      }
                    }
                  }),
          ),
          if (edits.containsKey(path)) ...[
            if (fullProject && widget.project != null) ...[
              TextButton.icon(
                onPressed: reading == null ? () => inspect(path) : null,
                icon: const Icon(Icons.code),
                label: Text(
                  reading == path
                      ? '核对中…'
                      : sourcePath == path
                      ? '收起源码'
                      : '查看已核对的源码',
                ),
              ),
              if (sourcePath == path && sourceNote != null) Text(sourceNote!),
              if (sourcePath == path && source != null) ...[
                SelectableText(
                  source!.text,
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
                if (source!.truncated) const Text('仅显示文件开头。'),
              ],
            ],
            if (!fullProject &&
                ChatGateway(widget.handle).codexPreview &&
                widget.project != null &&
                edits.length == 1 &&
                edits[path]!.before.isEmpty &&
                edits[path]!.after.isEmpty)
              LocalRepairSuggestion(
                key: ValueKey('suggest-$path'),
                handle: widget.handle,
                project: widget.project!,
                scope: widget.scope,
                path: path,
                onDraft: (before, after) => setState(() {
                  edits[path] = (before: before, after: after);
                  drafts.add(path);
                }),
              ),
            TextFormField(
              key: ValueKey(
                drafts.contains(path)
                    ? 'suggested-from-$path'
                    : 'scope-from-$path',
              ),
              minLines: 1,
              maxLines: 6,
              initialValue: edits[path]!.before,
              decoration: const InputDecoration(labelText: '原文'),
              onChanged: (s) => setState(
                () => edits[path] = (before: s, after: edits[path]!.after),
              ),
            ),
            TextFormField(
              key: ValueKey(
                drafts.contains(path) ? 'suggested-to-$path' : 'scope-to-$path',
              ),
              minLines: 1,
              maxLines: 6,
              initialValue: edits[path]!.after,
              decoration: const InputDecoration(labelText: '替换成'),
              onChanged: (s) => setState(
                () => edits[path] = (before: edits[path]!.before, after: s),
              ),
            ),
          ],
        ],
        if (edits.isNotEmpty && !valid)
          const Text('请核对原文和替换内容，每个文件合计不超过 8192 字节，整份请求不超过 16000 字节。'),
        FilledButton(
          key: const ValueKey('scope-preview'),
          onPressed: valid && reading == null
              ? () => widget.onPreview(encoded)
              : null,
          child: const Text('在隔离副本中验证补丁'),
        ),
      ],
    );
  }
}
