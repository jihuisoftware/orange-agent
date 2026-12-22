import 'package:flutter/material.dart';

import 'run_phase.dart';
import 'src/rust/api/host.dart';

/// Metadata only. Opening a result must still revalidate the workspace and run.
class WorkspaceHistory extends StatefulWidget {
  const WorkspaceHistory({
    super.key,
    required this.workspaceId,
    required this.fetch,
    required this.allowed,
    required this.canOpen,
  });
  final String workspaceId;
  final Future<RunPage> Function(String? before) fetch;
  final Future<bool> Function() allowed;
  final bool canOpen;
  @override
  State<WorkspaceHistory> createState() => _WorkspaceHistoryState();
}

class _WorkspaceHistoryState extends State<WorkspaceHistory>
    with WidgetsBindingObserver {
  final query = TextEditingController();
  final rows = <String, RunSummary>{};
  String? cursor, error;
  bool busy = false, foreground = true;
  int generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    query.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    setState(() {
      ++generation;
      foreground = state == AppLifecycleState.resumed;
      rows.clear();
      cursor = null;
      busy = false;
      query.clear();
      error = '内容已隐藏，请重新核对工作区权限。';
    });
  }

  Future<void> load({bool refresh = false}) async {
    if (busy || !foreground) return;
    final n = ++generation;
    setState(() {
      if (refresh) {
        rows.clear();
        cursor = null;
      }
      busy = true;
      error = null;
    });
    bool live() => mounted && generation == n && foreground;
    try {
      if (!await widget.allowed()) throw const FormatException();
      if (!live()) return;
      final page = await widget.fetch(cursor);
      if (!live()) return;
      if (!await widget.allowed()) throw const FormatException();
      if (!live()) return;
      final next = page.nextCursor;
      final prior = cursor;
      final seen = <String>{};
      if (page.runs.any(
            (r) =>
                r.workspaceId != widget.workspaceId ||
                r.runId.isEmpty ||
                !seen.add(r.runId) ||
                rows.containsKey(r.runId),
          ) ||
          (next != null &&
              (page.runs.isEmpty ||
                  !RegExp(r'^[1-9][0-9]{0,18}$').hasMatch(next) ||
                  int.tryParse(next) == null ||
                  prior != null && int.parse(next) >= int.parse(prior)))) {
        throw const FormatException();
      }
      setState(() {
        rows.addEntries(page.runs.map((r) => MapEntry(r.runId, r)));
        cursor = next;
      });
    } catch (_) {
      if (live()) {
        setState(() {
          rows.clear();
          cursor = null;
          error = '无法核对运行记录或工作区授权，请刷新。';
        });
      }
    } finally {
      if (live()) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final needle = query.text.trim().toLowerCase();
    final visible = rows.values
        .where(
          (r) =>
              r.runId.toLowerCase().contains(needle) ||
              phaseLabel(r.phase).contains(needle) ||
              r.phase.contains(needle),
        )
        .toList();
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '运行记录',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              IconButton(
                tooltip: '刷新记录',
                icon: const Icon(Icons.refresh),
                onPressed: busy || !foreground
                    ? null
                    : () => load(refresh: true),
              ),
              IconButton(
                tooltip: '关闭记录',
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ),
          TextField(
            controller: query,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              labelText: '按运行编号或状态筛选已加载记录',
            ),
          ),
          if (busy) const LinearProgressIndicator(),
          if (error != null)
            Text(error!)
          else
            Text('已加载 ${rows.length} 条，匹配 ${visible.length} 条'),
          Expanded(
            child: visible.isEmpty
                ? Center(
                    child: Text(
                      error != null || busy
                          ? ''
                          : needle.isEmpty
                          ? '暂无运行记录'
                          : '已加载记录中没有匹配项',
                    ),
                  )
                : ListView.builder(
                    itemCount: visible.length,
                    itemBuilder: (context, index) {
                      final r = visible[index];
                      return ListTile(
                        key: ValueKey(r.runId),
                        title: Text(r.runId),
                        subtitle: Text(
                          '${phaseLabel(r.phase)} · ${r.steps} 步 · ${r.invocations} 次模型调用',
                        ),
                        onTap: !widget.canOpen || busy
                            ? null
                            : () => Navigator.pop(context, r),
                      );
                    },
                  ),
          ),
          if (cursor != null)
            Center(
              child: OutlinedButton(
                onPressed: busy ? null : load,
                child: const Text('加载更早记录'),
              ),
            ),
        ],
      ),
    );
  }
}
