import 'package:flutter/material.dart';

import 'src/rust/api/knowledge.dart' as api;

class KnowledgeFilePicker extends StatelessWidget {
  const KnowledgeFilePicker({
    super.key,
    required this.options,
    required this.selected,
    required this.pick,
    required this.pattern,
    required this.reset,
    required this.list,
    required this.close,
    required this.busy,
  });
  final api.KnowledgeCandidates? options;
  final List<String> selected;
  final TextEditingController pattern;
  final ValueChanged<String> pick;
  final VoidCallback reset, list, close;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final files = options;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('knowledge-pattern'),
          controller: pattern,
          enabled: !busy,
          decoration: const InputDecoration(
            labelText: '按文件名查找',
            hintText: '例如 docs/**/*.md，留空列出常用文本和代码',
          ),
          onSubmitted: (_) => list(),
          onChanged: (_) => reset(),
        ),
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton(
              key: const ValueKey('knowledge-browse'),
              onPressed: busy ? null : list,
              child: const Text('列出文件名'),
            ),
            Text('已选 ${selected.length} / 32'),
            TextButton(
              onPressed: busy ? null : close,
              child: const Text('收起文件列表'),
            ),
          ],
        ),
        const Text('仅列出当前授权目录中的文件名。勾选会更新上方清单，启用后才可索引。'),
        if (files != null) ...[
          if (files.truncated) const Text('部分路径未列出，可缩小范围或直接填写相对路径。'),
          if (files.paths.isEmpty)
            const Text('没有匹配的常用文档或代码。')
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: ListView.builder(
                primary: false,
                shrinkWrap: true,
                itemCount: files.paths.length,
                itemBuilder: (context, index) {
                  final path = files.paths[index];
                  final checked = selected.contains(path);
                  return CheckboxListTile(
                    key: ValueKey('knowledge-file-$path'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(path),
                    value: checked,
                    onChanged: busy || (!checked && selected.length >= 32)
                        ? null
                        : (_) => pick(path),
                  );
                },
              ),
            ),
        ],
      ],
    );
  }
}

class KnowledgeSourceSummary extends StatelessWidget {
  const KnowledgeSourceSummary({super.key, required this.rows});
  final List<api.KnowledgeSourceStatus> rows;

  static const labels = {
    'added': '已索引',
    'updated': '内容变化，已更新',
    'replaced': '文件版本变化，旧引用失效',
    'unchanged': '未变化',
    'missing': '文件缺失',
    'denied': '不可访问',
    'too_large': '超过 256 KiB',
    'not_text': '不是可用的 UTF-8 文本',
  };
  @override
  Widget build(BuildContext context) {
    final count = rows.where((r) => r.sha256 != null).length;
    final first = <String, String>{};
    for (final item in rows) {
      if (item.sha256 case final sha?) first.putIfAbsent(sha, () => item.path);
    }
    final problems = rows.length - count;
    final duplicates = count - first.length;
    return ExpansionTile(
      key: ObjectKey(rows),
      tilePadding: EdgeInsets.zero,
      initiallyExpanded: problems != 0 || rows.length <= 4,
      title: Text('本次检查 · 可用 $count / ${rows.length}'),
      subtitle: Text(
        [
          '无法索引 $problems 份',
          if (duplicates > 0) '同内容副本 $duplicates 份',
          '读取时重新核对原件',
        ].join(' · '),
      ),
      children: [
        for (final item in rows)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(item.path),
            subtitle: Text(
              [
                labels[item.state] ?? '无法确认',
                if (item.bytes case final length?) '$length 字节',
                if (item.vectorChunks case final chunks?) '$chunks 个片段向量',
                if (item.sha256 != null && first[item.sha256] != item.path)
                  '内容与 ${first[item.sha256]} 相同',
              ].join(' · '),
            ),
            leading: Icon(
              item.sha256 == null
                  ? Icons.warning_amber_rounded
                  : Icons.check_circle_outline,
              color: item.sha256 == null
                  ? Theme.of(context).colorScheme.error
                  : null,
            ),
          ),
      ],
    );
  }
}
