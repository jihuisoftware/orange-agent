import 'dart:async';

import 'package:flutter/material.dart';

import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/resources.dart';
import 'src/rust/api/studio.dart';

String resourceSize(String bytes) {
  var amount = int.parse(bytes).toDouble();
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB'];
  var i = 0;
  while (amount >= 1024 && i < units.length - 1) {
    amount /= 1024;
    i++;
  }
  return '${amount.toStringAsFixed(amount == amount.roundToDouble() ? 0 : 1)} ${units[i]}';
}

String _error(Object error) => switch (error) {
  BridgeError(code: 'STUDIO_CHANGED') => '原会话或备份已变化，请重新选择后核对。',
  BridgeError(code: 'STUDIO_LIMIT') => '项目的会话数量已达上限，请先整理会话。',
  BridgeError(code: 'STUDIO_LOCKED') => '原工作区未授权，无法访问这份备份。',
  BridgeError(code: 'BACKUP_LIMIT') => '最多 32 份，每份不超过 2 MiB。请检查会话大小或清理旧备份。',
  BridgeError(code: 'BACKUP_DUPLICATE') => '这个版本已经备份。',
  BridgeError(code: 'BACKUP_NOT_READY') => '只能备份有已完成轮次且没有待确认请求的会话。',
  BridgeError(code: 'BACKUP_INVALID') => '备份内容无效，无法恢复。原会话未改动。',
  BridgeError(code: 'RESOURCE_DISK_LOW') => '磁盘可用空间不足，请先释放空间。',
  BridgeError(code: 'RESOURCE_DAMAGED') => '发现数据库结构或备份引用异常。请保留原件，停止清理。',
  _ => '无法完成本机存储操作。请刷新后核对结果，检查可用空间和文件权限。',
};

class ResourcesPanel extends StatefulWidget {
  const ResourcesPanel({super.key, required this.handle, this.onModels});
  final String handle;
  final VoidCallback? onModels;
  @override
  State<ResourcesPanel> createState() => _ResourcesState();
}

class _ResourcesState extends State<ResourcesPanel>
    with WidgetsBindingObserver {
  String get handle => widget.handle;
  LocalResources? usage;
  List<StudioProject> projects = [];
  List<SessionHead> sessions = [];
  List<SessionBackup> copies = [];
  StudioProject? project;
  SessionHead? room;
  String? notice;
  int epoch = 0;
  bool busy = false, hidden = false;
  bool live(int token) => mounted && !hidden && token == epoch;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    hidden =
        (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) !=
        AppLifecycleState.resumed;
    if (!hidden) {
      unawaited(refresh());
    }
  }

  void reset() {
    projects = [];
    sessions = [];
    copies = [];
    project = null;
    room = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        epoch++;
        hidden = true;
        busy = false;
        notice = null;
        usage = null;
        reset();
      });
    } else {
      hidden = false;
      unawaited(refresh());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> perform(Future<void> Function(int) action) async {
    if (hidden || busy || !mounted) {
      return;
    }
    final token = ++epoch;
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      await action(token);
    } catch (e) {
      if (live(token)) {
        reset();
        usage = null;
        notice = _error(e);
      }
    } finally {
      if (live(token)) {
        setState(() {
          busy = false;
        });
      }
    }
  }

  Future<void> measure(int n) async {
    final result = await inspectLocalResources(handle: handle);
    if (live(n)) {
      usage = result;
    }
  }

  Future<void> refresh() => perform((n) async {
    reset();
    await measure(n);
  });
  Future<void> chooseProject(int n, StudioProject p) async {
    final open = await studioSessions(
      handle: handle,
      projectId: p.id,
      query: '',
      archived: false,
    );
    if (!live(n)) {
      return;
    }
    final closed = await studioSessions(
      handle: handle,
      projectId: p.id,
      query: '',
      archived: true,
    );
    if (!live(n)) {
      return;
    }
    project = p;
    sessions = [...open, ...closed];
    room = null;
    copies = [];
  }

  Future<void> chooseRoom(int n, SessionHead head) async {
    final result = await inspectSessionBackups(
      handle: handle,
      session: head.id,
    );
    if (!live(n)) {
      return;
    }
    room = head;
    copies = result;
  }

  Future<void> library() => perform((n) async {
    final rows = await studioProjects(handle: handle);
    if (!live(n)) {
      return;
    }
    projects = rows.where((p) => !p.locked).toList();
    if (projects.isNotEmpty) {
      await chooseProject(n, projects.first);
    }
  });
  Future<void> confirm(
    String title,
    String text,
    Future<String> Function() action,
  ) async {
    final current = epoch;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('storage-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('确认$title'),
          ),
        ],
      ),
    );
    if (yes != true || !live(current)) {
      return;
    }
    await perform((n) async {
      final result = await action();
      if (!live(n)) {
        return;
      }
      final p = project, old = room;
      await measure(n);
      if (live(n) && p != null) {
        await chooseProject(n, p);
        final head = sessions.where((s) => s.id == old?.id).firstOrNull;
        if (live(n) && head != null) {
          await chooseRoom(n, head);
        }
      }
      if (live(n)) {
        notice = result;
      }
    });
  }

  Widget section(IconData icon, String title, List<Widget> content) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      elevation: 0,
      color: colors.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(icon, color: colors.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            ...content,
          ],
        ),
      ),
    );
  }

  Widget amount(String name, String bytes, Color color) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      children: [
        Icon(Icons.circle, size: 11, color: color),
        const SizedBox(width: 8),
        Expanded(child: Text(name)),
        Text(
          resourceSize(bytes),
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ],
    ),
  );
  Widget overview(LocalResources v) {
    final colors = Theme.of(context).colorScheme;
    final sizes = [
      v.modelsBytes,
      v.stagingBytes,
      v.journalsBytes,
      v.backupsBytes,
    ];
    final palette = [
      colors.primary,
      colors.tertiary,
      colors.secondary,
      colors.outline,
    ];
    final total = sizes.fold<int>(0, (sum, n) => sum + int.parse(n));
    final free = int.tryParse(v.availableBytes ?? '');
    final low =
        free != null && free < int.parse(v.reserveBytes) + 2 * 1024 * 1024;
    return section(Icons.storage_outlined, '本机存储', [
      Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        children: [
          Text(
            '${resourceSize(total.toString())} 已统计',
            style: Theme.of(context).textTheme.headlineSmall,
          ),
          Text(
            free == null ? '未取得磁盘余量' : '磁盘可用 ${resourceSize(free.toString())}',
            style: TextStyle(
              color: low ? colors.error : colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      if (total > 0)
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: SizedBox(
            height: 10,
            child: Row(
              children: [
                for (int i = 0; i < sizes.length; i++)
                  if (int.parse(sizes[i]) > 0)
                    Expanded(
                      flex: int.parse(sizes[i]),
                      child: ColoredBox(
                        color: palette[i],
                        child: const SizedBox.expand(),
                      ),
                    ),
              ],
            ),
          ),
        ),
      const SizedBox(height: 8),
      amount('已安装模型', sizes[0], palette[0]),
      amount('模型暂存', sizes[1], palette[1]),
      amount('个人数据库与日志', sizes[2], palette[2]),
      amount('会话备份 · ${v.backupCount} / 32', sizes[3], palette[3]),
      const Divider(),
      Text(
        '按文件长度统计，不含工作区、应用包和回滚原件。个人任务库内有 ${resourceSize(v.reusableBytes)} 可重复使用。核对用时 ${v.elapsedMs} ms。',
      ),
      const SizedBox(height: 8),
      if (free != null)
        Text(
          '${low ? "可用空间不足，已限制新增操作。" : ""}保留 ${resourceSize(v.reserveBytes)} 余量。下载或导入模型前还需留出整个模型的空间。',
          style: TextStyle(color: low ? colors.error : null),
        ),
      Wrap(
        spacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: busy
                ? null
                : () => perform((n) async {
                    final ms = await checkLocalResources(handle: handle);
                    if (live(n)) {
                      notice = '个人任务库和备份库结构检查通过，用时 $ms ms。选中会话时会另行验证备份内容。';
                    }
                  }),
            icon: const Icon(Icons.fact_check_outlined),
            label: const Text('检查数据库'),
          ),
          if (widget.onModels != null)
            TextButton(
              onPressed: busy ? null : widget.onModels,
              child: const Text('管理模型暂存'),
            ),
        ],
      ),
      if (v.orphanCount > 0) ...[
        const Divider(),
        Text('有 ${v.orphanCount} 份失去本机密钥的备份，共 ${resourceSize(v.orphanBytes)}。'),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton(
            onPressed: busy
                ? null
                : () => confirm(
                    '清理失效备份',
                    '将永久移除 ${v.orphanCount} 份没有对应密钥的加密记录。若个人数据库异常，请取消，先保留原件。',
                    () async {
                      final count = await cleanOrphanBackups(
                        handle: handle,
                        digest: v.orphanDigest,
                      );
                      return '已清理 $count 份失效备份。';
                    },
                  ),
            child: const Text('清理失效备份'),
          ),
        ),
      ],
    ]);
  }

  Widget selection<T>(
    String label,
    T? value,
    List<T> options,
    String Function(T) describe,
    void Function(T) pick,
  ) {
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<T>(
            key: ValueKey('pick-$label'),
            value: value,
            isExpanded: true,
            isDense: true,
            hint: Text('选择$label'),
            items: [
              for (final row in options)
                DropdownMenuItem(
                  value: row,
                  child: Text(
                    describe(row),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: busy
                ? null
                : (item) {
                    if (item != null) {
                      pick(item);
                    }
                  },
          ),
        ),
      ),
    );
  }

  Widget backup(SessionBackup b, SessionHead s) {
    final time = DateTime.fromMillisecondsSinceEpoch(
      int.parse(b.createdUnix) * 1000,
    ).toString().split('.').first;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 24),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            Text(time, style: Theme.of(context).textTheme.titleSmall),
            Text('${b.turns} 轮 · ${resourceSize(b.bytes.toString())}'),
            Text(
              b.valid ? '已验证' : '损坏或缺失',
              style: TextStyle(
                color: b.valid
                    ? Theme.of(context).colorScheme.primary
                    : Theme.of(context).colorScheme.error,
              ),
            ),
          ],
        ),
        Wrap(
          spacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: busy || !b.valid || s.unconfirmed
                  ? null
                  : () => confirm(
                      '恢复为新会话',
                      '将 $time 的 ${b.turns} 轮内容复制到原项目。原会话不变，不会发送请求。新副本独立保留，删除原会话不会同时删除副本。',
                      () async {
                        await restoreSessionBackup(
                          handle: handle,
                          id: b.id,
                          revision: b.revision,
                          sessionRevision: b.sessionRevision,
                        );
                        return '已恢复为新会话。请在原项目中查看“恢复 · ”开头的会话。';
                      },
                    ),
              icon: const Icon(Icons.restore),
              label: const Text('恢复为新会话'),
            ),
            TextButton(
              onPressed: busy
                  ? null
                  : () => confirm(
                      '删除备份',
                      '删除 $time 的这份备份和对应密钥。操作无法撤回，原会话保留。',
                      () async {
                        await forgetSessionBackup(
                          handle: handle,
                          id: b.id,
                          revision: b.revision,
                        );
                        return '已删除备份。';
                      },
                    ),
              child: const Text('删除备份'),
            ),
          ],
        ),
      ],
    );
  }

  Widget snapshots() => section(Icons.history_toggle_off, '本机会话备份', [
    const Text('仅备份已完成的问答和用量。恢复会在原项目中新建副本，不发送消息，不复制任务、文件、授权或密钥。删除原会话会使其备份失效。'),
    const SizedBox(height: 8),
    const Text('加密副本依赖本机个人数据库。原会话或项目删除后密钥随之删除。不能用于整机迁移或个人数据库丢失后的恢复。'),
    if (project == null)
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.tonal(
          onPressed: busy ? null : library,
          child: const Text('选择会话'),
        ),
      ),
    if (project != null) ...[
      selection<StudioProject>(
        '项目',
        project,
        projects,
        (p) => p.title,
        (p) => perform((n) => chooseProject(n, p)),
      ),
      if (sessions.isEmpty)
        const Padding(
          padding: EdgeInsets.only(top: 10),
          child: Text('此项目没有保存的会话。'),
        )
      else
        selection<SessionHead>(
          '会话',
          room,
          sessions,
          (s) =>
              '${s.archived ? "[归档] " : ""}${s.title} · ${s.turnCount} 轮 · ${s.id.characters.take(6)}',
          (s) => perform((n) => chooseRoom(n, s)),
        ),
      if (room case final s?) ...[
        const SizedBox(height: 12),
        if (s.unconfirmed)
          const Text('请先核对待确认的消息。')
        else if (s.turnCount == 0)
          const Text('会话中没有已完成的问答。')
        else
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              onPressed: busy
                  ? null
                  : () => confirm(
                      '备份当前版本',
                      '单独保存本次选择的 ${s.turnCount} 轮问答及用量。每份最多 2 MiB，密钥保存在本机个人任务库。',
                      () async {
                        await backupSession(
                          handle: handle,
                          session: s.id,
                          revision: s.revision,
                        );
                        return '已创建本机备份。';
                      },
                    ),
              icon: const Icon(Icons.add),
              label: const Text('备份当前版本'),
            ),
          ),
        if (copies.isEmpty) const Text('暂无备份。'),
        for (final b in copies) backup(b, s),
      ],
    ],
  ]);
  @override
  Widget build(BuildContext context) {
    if (hidden) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '存储与备份',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            IconButton(
              onPressed: busy ? null : refresh,
              tooltip: '刷新存储',
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        if (busy) const LinearProgressIndicator(),
        if (notice != null)
          Container(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.secondaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(notice!, key: const ValueKey('storage-notice')),
          ),
        const SizedBox(height: 8),
        if (usage case final v?) ...[overview(v), snapshots()],
      ],
    );
  }
}
