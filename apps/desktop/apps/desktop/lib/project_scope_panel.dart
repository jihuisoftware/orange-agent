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
    super.key,
  });
  final ProjectReportView report;
  final String? project;
  final String handle, session;
  final HostWorkspaceRef scope;
  final ValueChanged<String> onPreview;
  final ValueChanged<CodexRepairPlan>? onAgent;
  final CheckedDeviceBatch? checkedDeviceBatch;

  @override
  State<_ScopeEditor> createState() => _ScopeEditorState();
}

class _ScopeEditorState extends State<_ScopeEditor> {
  final drafts = <String>{};
  final Map<String, ({String before, String after})> edits = {};
  @override
  Widget build(BuildContext context) {
    final candidates = widget.report.paths.where(_canReplace).toList();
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
      initiallyExpanded: widget.checkedDeviceBatch != null,
      title: const Text('准备局部补丁'),
      subtitle: Text('可修改 ${candidates.length} 个依赖文件 · 已选 ${edits.length}/8'),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('每个文件填写一段唯一的原文和替换内容。测试、导入与清单不可改。通过后再审阅差异。'),
        if (ChatGateway(widget.handle).codexPreview &&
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
                    }
                  }),
          ),
          if (edits.containsKey(path)) ...[
            if (ChatGateway(widget.handle).codexPreview &&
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
          onPressed: valid ? () => widget.onPreview(encoded) : null,
          child: const Text('在隔离副本中验证补丁'),
        ),
      ],
    );
  }
}
