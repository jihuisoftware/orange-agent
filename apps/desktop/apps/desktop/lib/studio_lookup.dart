import 'dart:async';

import 'package:flutter/material.dart';

import 'owned_path.dart';
import 'bridge_symbol_search.dart';
import 'owned_model.dart';
import 'src/rust/api/owned_node.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';
import 'studio_search.dart';

/// Only the selected local roots go to the index. No automatic tool chaining.
class LookupRoots extends StatefulWidget {
  const LookupRoots({super.key, required this.project, required this.folder});
  final String project;
  final WorkspaceView folder;
  @override
  State<LookupRoots> createState() => _LookupRootsState();
}

class _LookupRootsState extends State<LookupRoots> {
  final rust = TextEditingController(text: 'src');
  final dart = TextEditingController(text: 'lib');
  @override
  void dispose() {
    rust.dispose();
    dart.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final folder = widget.folder;
    final valid =
        validSymbolDirectory(rust.text.trim()) &&
        validSymbolDirectory(dart.text.trim());
    return AlertDialog(
      title: const Text('让设备规划源码查找'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('授权目录 · ${folder.displayPath}'),
              const SizedBox(height: 12),
              const Text('设备只收到需求和工具说明。它可选择一次本机符号或依赖查找。请指定项目内的源码目录，根目录填 .'),
              TextField(
                key: const ValueKey('lookup-rust'),
                controller: rust,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(labelText: 'Rust 目录'),
              ),
              TextField(
                key: const ValueKey('lookup-dart'),
                controller: dart,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(labelText: 'Dart 目录'),
              ),
              TextButton.icon(
                key: const ValueKey('lookup-orange'),
                onPressed: () => setState(() {
                  rust.text = 'crates/desktop-bridge/src';
                  dart.text = 'apps/desktop/lib';
                }),
                icon: const Icon(Icons.folder_open),
                label: const Text('使用 Orange Agent 桌面仓库目录'),
              ),
              if (!valid) const Text('请使用项目内的相对目录。'),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('lookup-preview'),
          onPressed: !valid
              ? null
              : () => Navigator.pop(
                  context,
                  StudioLookupScope(
                    project: widget.project,
                    workspace: HostWorkspaceRef(
                      workspaceId: folder.workspaceId,
                      permissionVersion: folder.permissionVersion,
                      sessionToken: folder.sessionToken!,
                    ),
                    rust: rust.text.trim(),
                    dart: dart.text.trim(),
                  ),
                ),
          child: const Text('预览本次请求'),
        ),
      ],
    );
  }
}

class LookupApproval extends StatelessWidget {
  const LookupApproval({super.key, required this.review, required this.roots});
  final OwnedReview review;
  final StudioLookupScope roots;
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('核对发送内容与本机权限'),
    content: SizedBox(
      width: 540,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${ownedModelLabel(review.modelSha256)} · ${review.destination}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text('仅本次 · 历史 0 轮 · 最多 ${review.outputLimit} tokens'),
            const Divider(),
            SelectableText(review.question!),
            const Divider(),
            Text('仅本机读取 · Rust ${roots.rust} · Dart ${roots.dart}'),
            const Text('结果留在本机。不会上传文件、执行命令或写入源码。'),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        key: const ValueKey('lookup-cancel'),
        onPressed: () => Navigator.pop(context, false),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('lookup-approve'),
        onPressed: () => Navigator.pop(context, true),
        child: const Text('发送并查找一次'),
      ),
    ],
  );
}

class LookupResults extends StatefulWidget {
  const LookupResults({
    super.key,
    required this.response,
    this.offerTests = false,
    required this.handle,
    required this.roots,
    required this.authorized,
  });
  final StudioLookupResult response;
  final bool offerTests;
  final String handle;
  final StudioLookupScope roots;
  final bool Function() authorized;
  @override
  State<LookupResults> createState() => _LookupResultsState();
}

class _LookupResultsState extends State<LookupResults>
    with WidgetsBindingObserver {
  Timer? timer;
  bool hidden = false;
  bool loading = false;
  String? issue;
  Future<void> tests() async {
    if (!widget.authorized() || hidden || loading) return;
    setState(() {
      loading = true;
      issue = null;
    });
    try {
      final paths = await suggestStudioTests(
        handle: widget.handle,
        projectId: widget.roots.project,
        scope: widget.roots.workspace,
      );
      if (!mounted || hidden || !widget.authorized()) return;
      if (paths.isNotEmpty) {
        Navigator.pop(context, List<String>.unmodifiable(paths));
        return;
      }
      setState(() => issue = '没有在当前索引内找到直接或间接关联的 Flutter 测试。');
    } catch (_) {
      if (mounted) setState(() => issue = '无法推荐测试，请检查目录范围或重新定位。');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && !widget.authorized()) hide();
    });
  }

  void hide() {
    timer?.cancel();
    if (mounted && !hidden) setState(() => hidden = true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) hide();
  }

  @override
  void dispose() {
    timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final result = widget.response;
    final matches = result.index.matches;
    final valid = !hidden && widget.authorized();
    final language = result.tool.startsWith('rust') ? 'Rust' : 'Dart';
    final kind = result.tool.endsWith('imports') ? '依赖' : '符号';
    return AlertDialog(
      title: Text(valid ? '$language $kind · ${result.symbol}' : '查找结果已隐藏'),
      content: valid
          ? SizedBox(
              width: 580,
              height: 420,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    result.plan,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    '只读 · ${matches.files} 个文件 · ${matches.hits.length} 处匹配',
                  ),
                  if (result.tool.endsWith('_literal'))
                    const Text('设备提供的名称未命中，以下是需求中引号原文的匹配。'),
                  if (result.tool.endsWith('_candidates'))
                    const Text('没有精确匹配。以下是按名称相似度推荐的声明，请逐项核对。'),
                  if (issue != null) Text(issue!),
                  if (matches.incomplete) const Text('部分文件被跳过或结果已截断。'),
                  if (matches.hits.isEmpty) const Text('此范围内未找到匹配。可改用手动源码查找。'),
                  Expanded(
                    child: ListView.builder(
                      itemCount: matches.hits.length,
                      itemBuilder: (context, i) {
                        final row = matches.hits[i];
                        return ListTile(
                          key: ValueKey('lookup-hit-$i'),
                          title: Text('${row.path}:${row.line}'),
                          subtitle: Text(
                            row.excerpt.trim(),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () async {
                            if (!widget.authorized()) return hide();
                            final before = widget.roots;
                            await showDialog<void>(
                              context: context,
                              builder: (_) => StudioSearchDialog(
                                handle: widget.handle,
                                projectId: before.project,
                                scope: before.workspace,
                                initialHit: row,
                                authorized: () =>
                                    mounted && !hidden && widget.authorized(),
                              ),
                            );
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            )
          : null,
      actions: [
        if (valid &&
            widget.offerTests &&
            language == 'Dart' &&
            matches.hits.isNotEmpty)
          FilledButton.icon(
            key: const ValueKey('lookup-tests'),
            onPressed: loading ? null : tests,
            icon: const Icon(Icons.science_outlined),
            label: Text(loading ? '正在匹配测试' : '带原需求去本机复测'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
