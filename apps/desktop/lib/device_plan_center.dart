import 'dart:async';

import 'package:flutter/material.dart';

import 'owned_model.dart';
import 'owned_run_dialog.dart';
import 'src/rust/api/owned_node.dart';

/// A snapshot from the active host's local database only. Device traffic
/// requires a separate explicit action inside the selected plan.
class DevicePlanCenter extends StatefulWidget {
  const DevicePlanCenter({
    super.key,
    required this.handle,
    this.toWorkspaceDraft,
  }) : expanded = false;
  const DevicePlanCenter._all({
    required this.handle,
    required this.toWorkspaceDraft,
  }) : expanded = true;

  final String handle;
  final bool expanded;
  final bool Function(String)? toWorkspaceDraft;
  @override
  State<DevicePlanCenter> createState() => _CenterState();
}

class _CenterState extends State<DevicePlanCenter> with WidgetsBindingObserver {
  final search = TextEditingController();
  final scroll = ScrollController();
  Timer? debounce;
  int epoch = 0, page = 0;
  String? peer, issue;
  String category = 'all';
  bool busy = true, hidden = false;
  OwnedPlanPage? data;
  DialogRoute<void>? child;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(read());
  }

  void detachChild() {
    final route = child;
    child = null;
    if (route != null) {
      scheduleMicrotask(() {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
  }

  void clear() {
    ++epoch;
    debounce?.cancel();
    detachChild();
    data = null;
    peer = null;
    category = 'all';
    page = 0;
    issue = null;
    search.clear();
  }

  @override
  void didUpdateWidget(DevicePlanCenter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.handle != widget.handle) {
      clear();
      if (!hidden) unawaited(read());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        hidden = true;
        clear();
      });
    } else if (hidden) {
      hidden = false;
      unawaited(read());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    clear();
    search.dispose();
    scroll.dispose();
    super.dispose();
  }

  bool current(int stamp) => mounted && !hidden && stamp == epoch;

  Future<void> read({bool restart = false}) async {
    if (!mounted || hidden || child != null) return;
    debounce?.cancel();
    final stamp = ++epoch;
    if (restart) page = 0;
    final query = search.text.trim();
    if (query.runes.length > 48) {
      setState(() {
        issue = '请将搜索内容缩短至 48 个字符以内。';
        busy = false;
        data = null;
      });
      return;
    }
    setState(() {
      issue = null;
      busy = true;
    });
    try {
      final snapshot = await listDevicePlans(
        handle: widget.handle,
        peer: peer,
        category: category,
        search: query,
        page: page,
      );
      if (!current(stamp)) return;
      final ids = snapshot.devices.map((m) => m.device.peer).toSet();
      if (snapshot.pageSize < 1 ||
          snapshot.runs.length > snapshot.pageSize ||
          snapshot.devices.any((m) => m.device.state != 'ready') ||
          snapshot.runs.any(
            (r) =>
                r.result != null ||
                r.state == 'deleted' ||
                !ids.contains(r.peer) ||
                (peer != null && peer != r.peer),
          )) {
        throw const FormatException();
      }
      setState(() {
        data = snapshot;
        page = snapshot.page;
        busy = false;
      });
      if (scroll.hasClients) scroll.jumpTo(0);
    } catch (_) {
      if (!current(stamp)) return;
      setState(() {
        issue = '无法读取本机记录，请刷新并核对设备授权。';
        data = null;
        peer = null;
        page = 0;
        busy = false;
      });
    }
  }

  void filter(String _) {
    debounce?.cancel();
    final stamp = ++epoch;
    setState(() => busy = true);
    debounce = Timer(const Duration(milliseconds: 180), () {
      if (current(stamp)) unawaited(read(restart: true));
    });
  }

  Future<void> show(Widget body) async {
    if (busy || child != null || hidden) return;
    final nav = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<void>(context: context, builder: (_) => body);
    child = route;
    final stamp = ++epoch;
    // Do not retain the plan list behind another view. Recheck after it
    // closes, including after a revoke or an uncertain operation.
    setState(() => data = null);
    await nav.push(route);
    if (!current(stamp) || child != route) return;
    child = null;
    await read();
  }

  void open(PoolMember m, OwnedRun row) {
    if (m.device.peer != row.peer || m.device.state != 'ready') return;
    unawaited(
      show(
        OwnedRunDialog(
          toWorkspaceDraft: widget.toWorkspaceDraft,
          handle: widget.handle,
          device: m.device,
          target: (id: row.id, fingerprint: row.fingerprint),
        ),
      ),
    );
  }

  int count(OwnedPlanPage d, String mode) => switch (mode) {
    'active' => d.active,
    'attention' => d.attention,
    'finished' => d.finished,
    _ => d.active + d.attention + d.finished,
  };

  String name(PoolMember m) => m.label.isNotEmpty ? m.label : m.device.endpoint;

  Widget line(OwnedPlanPage snapshot, OwnedRun row) {
    final member = snapshot.devices.firstWhere(
      (m) => m.device.peer == row.peer,
    );
    return _PlanTile(
      key: ValueKey('plan-${row.id}'),
      row: row,
      member: member,
      compact: !widget.expanded,
      open: () => open(member, row),
    );
  }

  Widget refresh() => IconButton(
    tooltip: '刷新本机记录',
    icon: const Icon(Icons.refresh, size: 19),
    onPressed: busy ? null : () => read(),
  );

  Widget compact() {
    final theme = Theme.of(context);
    final d = data;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: Text('设备计划', style: theme.textTheme.labelLarge)),
            refresh(),
          ],
        ),
        if (busy)
          const LinearProgressIndicator()
        else if (issue != null)
          Text(issue!)
        else if (d != null) ...[
          if (d.runs.isEmpty)
            Text(
              d.devices.isEmpty ? '尚未配对设备' : '暂无计划记录',
              style: theme.textTheme.bodySmall,
            )
          else ...[
            Text(
              '${d.active} 个进行中 · ${d.attention} 个待核对',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            for (final row in d.runs.take(3)) line(d, row),
          ],
          TextButton(
            key: const ValueKey('device-plans-all'),
            onPressed: () => show(
              DevicePlanCenter._all(
                handle: widget.handle,
                toWorkspaceDraft: widget.toWorkspaceDraft,
              ),
            ),
            child: Text('全部设备计划（${count(d, "all")}）'),
          ),
        ],
      ],
    );
  }

  Widget filters(OwnedPlanPage d) {
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        for (final item in const [
          ('all', '全部'),
          ('attention', '待核对'),
          ('active', '进行中'),
          ('finished', '已结束'),
        ])
          ChoiceChip(
            key: ValueKey('plan-filter-${item.$1}'),
            label: Text('${item.$2} ${count(d, item.$1)}'),
            selected: category == item.$1,
            onSelected: busy
                ? null
                : (_) {
                    category = item.$1;
                    unawaited(read(restart: true));
                  },
          ),
      ],
    );
  }

  Widget full() {
    final theme = Theme.of(context);
    final d = data;
    final total = d == null ? 0 : count(d, category);
    return Dialog(
      insetPadding: const EdgeInsets.all(18),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 740, maxHeight: 760),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 10, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text('设备计划', style: theme.textTheme.titleLarge),
                  ),
                  refresh(),
                  IconButton(
                    tooltip: '关闭设备计划',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            if (busy) const LinearProgressIndicator(),
            Expanded(
              child: ListView(
                controller: scroll,
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                children: [
                  Text(
                    '本机上次记录 · 查看列表不会连接设备。打开计划后，可手动跟踪进度或取回结果。',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const ValueKey('plan-search'),
                    controller: search,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      labelText: '搜索本机名称或计划编号',
                      border: const OutlineInputBorder(),
                      suffixIcon: search.text.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清空编号',
                              icon: const Icon(Icons.clear),
                              onPressed: () {
                                search.clear();
                                unawaited(read(restart: true));
                              },
                            ),
                    ),
                    onChanged: filter,
                    onSubmitted: (_) => read(restart: true),
                  ),
                  if (issue != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(issue!),
                    ),
                  if (d != null) ...[
                    const SizedBox(height: 8),
                    DropdownButton<String>(
                      key: const ValueKey('plan-device'),
                      isExpanded: true,
                      value: peer ?? '',
                      items: [
                        const DropdownMenuItem(
                          value: '',
                          child: Text('全部已配对设备'),
                        ),
                        for (final m in d.devices)
                          DropdownMenuItem(
                            value: m.device.peer,
                            child: Text(
                              '${name(m)} · ${ownedModelLabel(m.device.modelSha256)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: busy
                          ? null
                          : (v) {
                              peer = v == '' ? null : v;
                              unawaited(read(restart: true));
                            },
                    ),
                    filters(d),
                    const SizedBox(height: 12),
                    if (!busy) ...[
                      if (d.runs.isEmpty)
                        Text(
                          d.devices.isEmpty ? '请先在“自有设备推理”配对设备。' : '没有符合条件的计划。',
                        ),
                      for (final row in d.runs) line(d, row),
                    ],
                  ],
                ],
              ),
            ),
            if (d != null && total > d.pageSize)
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    tooltip: '上一页',
                    onPressed: busy || page == 0
                        ? null
                        : () {
                            page--;
                            unawaited(read());
                          },
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Text('第 ${d.page + 1} / ${(total / d.pageSize).ceil()} 页'),
                  IconButton(
                    tooltip: '下一页',
                    onPressed: busy || (page + 1) * d.pageSize >= total
                        ? null
                        : () {
                            page++;
                            unawaited(read());
                          },
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (hidden) return const SizedBox.shrink();
    return widget.expanded ? full() : compact();
  }
}

class _PlanTile extends StatelessWidget {
  const _PlanTile({
    super.key,
    required this.row,
    required this.member,
    required this.compact,
    required this.open,
  });
  final OwnedRun row;
  final PoolMember member;
  final bool compact;
  final VoidCallback open;

  String time(String value) {
    final seconds = int.tryParse(value);
    if (seconds == null || seconds < 0 || seconds > 8640000000000) return '未知';
    return DateTime.fromMillisecondsSinceEpoch(seconds * 1000)
        .toString()
        .substring(0, 16);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final active = canFollow(row);
    final done = row.state == 'completed';
    final title = row.waiting == null
        ? planStateLabel(row.state)
        : waitLabel(row.waiting!);
    final color = done
        ? colors.primary
        : active
        ? colors.secondary
        : colors.onSurfaceVariant;
    final device = member.device;
    final name = member.label.isEmpty ? device.endpoint : member.label;
    final ref = compact && row.id.length > 8 ? row.id.substring(0, 8) : row.id;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: compact ? colors.surface : colors.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: open,
        child: Padding(
          padding: EdgeInsets.all(compact ? 10 : 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (row.localName case final title?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 5),
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
              Row(
                children: [
                  Icon(
                    done
                        ? Icons.check_circle_outline
                        : active
                        ? Icons.schedule
                        : Icons.info_outline,
                    color: color,
                    size: 17,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      title,
                      style: theme.textTheme.labelLarge?.copyWith(color: color),
                    ),
                  ),
                  const Icon(Icons.chevron_right, size: 18),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium,
              ),
              Text(
                '${ownedModelLabel(device.modelSha256)} · ${row.completed}/${row.total} 步',
                style: theme.textTheme.bodySmall,
              ),
              if (!compact && active)
                Text(
                  '截止 ${time(row.deadlineUnix)}',
                  style: theme.textTheme.bodySmall,
                ),
              Text(
                '#$ref',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
