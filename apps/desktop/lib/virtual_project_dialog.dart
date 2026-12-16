import 'dart:async';

import 'package:flutter/material.dart';

import 'src/rust/api/host.dart';
import 'src/rust/api/owned_node.dart';

/// Only selected files leave the grant. Native tests require the pinned KVM profile.
/// Neither the workspace token nor an absolute path is sent to the node.
class VirtualProjectDialog extends StatefulWidget {
  const VirtualProjectDialog({
    super.key,
    required this.handle,
    required this.device,
    this.goalRevision,
    this.goalTask,
    required this.folders,
  });
  final String handle;
  final String? goalRevision, goalTask;
  final OwnedDevice device;
  final List<WorkspaceView> folders;
  @override
  State<VirtualProjectDialog> createState() => _ProjectState();
}

enum _Mode { history, choose, inspect }

class _ProjectState extends State<VirtualProjectDialog>
    with WidgetsBindingObserver {
  late final handle = widget.handle;
  late final device = widget.device;
  List<WorkspaceView> get folders => widget.folders
      .where(
        (f) => f.permissionActive && f.sessionAccess && f.sessionToken != null,
      )
      .toList();
  final scroll = ScrollController();
  final pattern = TextEditingController(text: '**');
  final selected = <String>{};
  List<String> paths = [];
  List<VirtualProject> items = [];
  WorkspaceView? folder;
  VirtualProject? current;
  late String? boundTask = widget.goalTask;
  bool busy = false;
  bool rust = false;
  bool cargo = false;
  int delay = 0;
  int epoch = 0;
  Timer? expiry, monitor;
  _Mode mode = _Mode.history;
  String? note, deleting;

  bool live(int n) => mounted && n == epoch;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.goalRevision != null &&
        boundTask == null &&
        folders.length == 1) {
      folder = folders.single;
      rust = true;
      cargo = true;
      mode = _Mode.choose;
    } else {
      unawaited(index());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    clear();
    pattern.dispose();
    scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      setState(clear);
      if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      }
    }
  }

  void top() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && scroll.hasClients) scroll.jumpTo(0);
  });
  Future<void> discard(String id) async {
    try {
      await discardVirtualReview(handle: handle, id: id);
    } catch (_) {
      /* A consumed or expired local review cannot be dispatched. */
    }
  }

  void clear() {
    ++epoch;
    expiry?.cancel();
    monitor?.cancel();
    if (current?.state == 'review') unawaited(discard(current!.id));
    selected.clear();
    paths = [];
    items = [];
    current = null;
    folder = null;
    deleting = null;
    rust = false;
    cargo = false;
    delay = 0;
    mode = _Mode.history;
    busy = false;
    note = null;
  }

  Future<void> index([String? reason]) async {
    setState(() {
      clear();
      busy = true;
      note = reason;
    });
    final n = epoch;
    top();
    try {
      final rows = await listVirtualProjects(handle: handle, peer: device.peer);
      if (live(n)) {
        setState(() {
          items = widget.goalRevision == null
              ? rows
              : rows
                    .where(
                      (r) => r.id == boundTask && r.cargo && match(r) != null,
                    )
                    .toList();
          busy = false;
        });
      }
    } catch (_) {
      if (live(n)) {
        setState(() {
          busy = false;
          note = '无法读取记录，请重新核对设备授权。';
        });
      }
    }
  }

  HostWorkspaceRef scope(WorkspaceView f) => HostWorkspaceRef(
    workspaceId: f.workspaceId,
    permissionVersion: f.permissionVersion,
    sessionToken: f.sessionToken!,
  );
  WorkspaceView? match(VirtualProject r) => folders
      .where(
        (f) =>
            r.workspaceId == f.workspaceId &&
            r.permissionVersion == f.permissionVersion,
      )
      .firstOrNull;

  Future<void> find() async {
    final f = folder;
    if (f == null || busy) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      paths = [];
      selected.clear();
      note = null;
    });
    try {
      final list = await findVirtualInputs(
        handle: handle,
        scope: scope(f),
        pattern: pattern.text.trim(),
      );
      if (live(n)) {
        setState(() {
          paths = rust
              ? list
                    .where(
                      (name) =>
                          name.startsWith('src/') &&
                          name.endsWith('.rs') &&
                          name != 'src/lib.rs' &&
                          !name
                              .split('/')
                              .skip(1)
                              .take(name.split('/').length - 2)
                              .any((p) => p.endsWith('.rs')),
                    )
                    .toList()
              : list;
          busy = false;
          if (rust && paths.isEmpty) {
            note = '在项目根目录中选择 src/lib.rs 以外的 Rust 模块。请核对目录或缩小搜索范围。';
          } else if (paths.isEmpty) {
            note = '未找到可用的文本文件。';
          }
        });
      }
    } catch (_) {
      if (live(n)) await index('搜索失败，请检查过滤条件和目录权限。');
    }
  }

  Future<void> run(
    Future<VirtualProject> Function() send, {
    VirtualProject? expected,
  }) async {
    if (busy) return;
    final n = ++epoch;
    monitor?.cancel();
    expiry?.cancel();
    setState(() {
      busy = true;
      current = null;
      note = null;
      deleting = null;
    });
    top();
    try {
      final r = await send();
      if (!live(n)) {
        if (r.state == 'review') await discard(r.id);
        return;
      }
      if (r.peer != device.peer ||
          (expected != null &&
              (expected.id != r.id || expected.fingerprint != r.fingerprint))) {
        throw const FormatException();
      }
      if (r.state == 'deleted') {
        await index('已确认移除远程副本。');
        return;
      }
      if (match(r) == null) throw const FormatException();
      if (r.state == 'review') {
        final ms =
            int.parse(r.expiry!) * 1000 - DateTime.now().millisecondsSinceEpoch;
        expiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
          if (live(n)) unawaited(index('本机预览已过期，未发送。'));
        });
      }
      setState(() {
        busy = false;
        mode = _Mode.inspect;
        if (widget.goalRevision != null && r.state != 'review') {
          boundTask = r.id;
        }
        current = r;
      });
      if (r.state == 'completed') {
        final ms =
            int.parse(r.expiry!) * 1000 - DateTime.now().millisecondsSinceEpoch;
        expiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
          if (live(n)) unawaited(index('已收起结果。'));
        });
        observe(n, r);
      }
    } catch (e) {
      if (!live(n)) return;
      final reason = switch (e) {
        BridgeError(code: 'CARGO_LAYOUT') =>
          '无法读取完整的 Cargo 工程。请检查根目录、工作区成员、文件权限和大小。',
        BridgeError(code: 'CARGO_UNSUPPORTED') =>
          '请核对成员清单、入口文件和 Cargo.lock。所有直接与间接依赖须匹配节点离线清单或工作区成员。',
        BridgeError(code: 'OWNED_NOT_FOUND') => '未找到该副本，或节点未开启隔离工作区。不会自动重新上传。',
        BridgeError(code: 'OWNED_DENIED') => '设备拒绝访问。请检查配对、工作区开关和虚拟机镜像摘要。',
        BridgeError(code: 'OWNED_INVALID') => '请检查文件数量、类型、路径和大小。',
        BridgeError(code: 'OWNED_UNCONFIRMED') => '操作未确认，请按原编号查询。不会自动重发执行请求。',
        _ => '输入、授权或任务状态已变化，请重新核对。已收起内容。',
      };
      await index(reason);
    }
  }

  Future<VirtualProject> read(VirtualProject r) =>
      readVirtualProject(handle: handle, id: r.id, scope: scope(match(r)!));
  void observe(int n, VirtualProject r) {
    monitor = Timer(const Duration(seconds: 5), () async {
      if (!live(n)) return;
      try {
        final fresh = await read(r);
        if (!live(n)) return;
        if (fresh.state == 'completed' &&
            fresh.fingerprint == r.fingerprint &&
            fresh.resultSha256 == r.resultSha256 &&
            fresh.result == r.result) {
          observe(n, r);
          return;
        }
      } catch (_) {
        /* Hide derived results on any loss of authority. */
      }
      if (live(n)) await index('资料、权限或远端状态已变化，已收起结果。');
    });
  }

  String label(String state) => switch (state) {
    'review' => '待批准上传',
    'uploading' => '上传待核对',
    'ready' => '副本已就绪，等待执行批准',
    'unconfirmed' => '执行请求待核对',
    'queued' => '排队中',
    'running' => '执行中',
    'completed' => '已完成',
    'expired' => '已过期',
    'failed' => '未通过执行检查',
    'unknown' => '执行结果未知，不会重跑',
    'deleting' => '删除待确认',
    _ => '状态未确认',
  };

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.all(16),
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 680, maxHeight: 760),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 8, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    widget.goalRevision == null ? '隔离工作区' : '项目目标 · Linux 复测',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: '关闭隔离工作区',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          if (busy) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              controller: scroll,
              padding: const EdgeInsets.fromLTRB(18, 6, 18, 16),
              children: [
                Text(device.endpoint),
                if (note != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(note!),
                  ),
                if (!busy)
                  switch (mode) {
                    _Mode.history => listing(),
                    _Mode.choose => picker(),
                    _Mode.inspect => preview(current!),
                  },
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Widget remove(VirtualProject r) => Wrap(
    children: [
      TextButton(
        onPressed: () {
          if (deleting != r.id) {
            setState(() => deleting = r.id);
            return;
          }
          unawaited(
            run(
              () => deleteVirtualProject(
                handle: handle,
                id: r.id,
                peer: device.peer,
              ),
              expected: r,
            ),
          );
        },
        child: Text(deleting == r.id ? '确认停止并删除' : '删除远程副本'),
      ),
      if (deleting == r.id)
        TextButton(
          onPressed: () => setState(() => deleting = null),
          child: const Text('保留'),
        ),
    ],
  );
  void choose(bool native, {bool workspace = false}) {
    setState(() {
      clear();
      rust = native;
      cargo = workspace;
      mode = _Mode.choose;
      folder = folders.first;
      pattern.text = native ? 'src/**/*.rs' : '**';
    });
    top();
  }

  Widget listing() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SizedBox(height: 8),
      const Text('仅向已配对的个人设备发送选中的副本。上传和执行分别批准。'),
      const SizedBox(height: 14),
      if (widget.goalRevision != null && items.isEmpty)
        const Text('没有可核对的原任务，请关闭窗口并刷新目标。'),
      if (widget.goalRevision == null)
        Card.outlined(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Rust 项目测试',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 4),
                const Text(
                  '在自己的 Linux 设备上用一次性 KVM 虚拟机运行测试。单库模式手动选取模块，Cargo 模式按清单核对应用、库和依赖。',
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: folders.isEmpty
                          ? null
                          : () => choose(true, workspace: true),
                      icon: const Icon(Icons.account_tree_outlined),
                      label: const Text('Cargo 多包测试'),
                    ),
                    OutlinedButton.icon(
                      onPressed: folders.isEmpty ? null : () => choose(true),
                      icon: const Icon(Icons.science_outlined),
                      label: const Text('选择 Rust 项目'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      const SizedBox(height: 12),
      if (widget.goalRevision == null)
        Card.outlined(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('文件统计', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                const Text('使用内置 Wasm 程序统计行数和 TODO 数量，不执行文件中的代码。'),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: folders.isEmpty ? null : () => choose(false),
                  icon: const Icon(Icons.description_outlined),
                  label: const Text('选择文件副本'),
                ),
              ],
            ),
          ),
        ),
      const SizedBox(height: 16),
      if (folders.isEmpty) const Text('请先在工作区授权本机目录。'),
      if (items.isNotEmpty)
        Text('此设备上的任务', style: Theme.of(context).textTheme.titleMedium),
      for (final r in items) ...[
        const Divider(height: 24),
        Text(
          r.vmSha256 == null
              ? label(r.state)
              : '${r.cargo ? "Cargo 测试" : "Rust 测试"} · ${r.state == "completed" ? "报告已生成" : label(r.state)}',
        ),
        Text(r.id),
        if (match(r) == null) const Text('需要重新授权原目录才能读取结果。'),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (match(r) != null && r.state != 'deleting')
              OutlinedButton(
                onPressed: () => run(() => read(r), expected: r),
                child: const Text('核对远端状态'),
              ),
            if (match(r) != null && r.state == 'uploading')
              TextButton(
                onPressed: () => resume(r),
                child: const Text('续传缺失文件'),
              ),
            remove(r),
          ],
        ),
      ],
    ],
  );
  void resume(VirtualProject r) => unawaited(
    run(
      () => resumeVirtualProject(
        handle: handle,
        id: r.id,
        scope: scope(match(r)!),
      ),
      expected: r,
    ),
  );
  Widget picker() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (cargo) ...[
        Text('选择 Cargo 工作区根目录', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        const Text(
          '读取根 Cargo.toml 和 Cargo.lock，以及各包清单、src 与 tests 内的 Rust 文件。生成预览时不传输内容。',
        ),
        const SizedBox(height: 12),
      ] else if (rust) ...[
        Text('选择 Rust 库根目录', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        const Text(
          '入口 src/lib.rs 会一并上传。只勾选本次所需的其他模块。无需 Cargo.toml，不下载依赖，不运行构建脚本。',
        ),
        const SizedBox(height: 10),
      ],
      DropdownButtonFormField<WorkspaceView>(
        initialValue: folder,
        isExpanded: true,
        items: [
          for (final f in folders)
            DropdownMenuItem(
              value: f,
              child: Text(f.displayPath, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: (v) => setState(() {
          folder = v;
          paths = [];
          selected.clear();
        }),
      ),
      if (!cargo)
        TextField(
          controller: pattern,
          decoration: InputDecoration(
            labelText: rust ? '模块筛选，例如 src/**/*.rs' : '文件筛选，例如 **/*.txt',
          ),
        ),
      if (rust) ...[
        const SizedBox(height: 10),
        if (cargo) ...[
          const Text(
            '支持 src/main.rs 和 src/lib.rs。最多 16 个包、96 个文件，每个最多 64 KiB，合计最多 2 MiB。',
          ),
          const SizedBox(height: 8),
          const Text(
            '节点需开启 Cargo 模式。支持成员路径依赖及以下离线版本。依赖归档不会上传或在线下载。\nitoa 1.0.18、form_urlencoded 1.2.2、percent-encoding 2.3.2、ryu 1.0.23、memchr 2.8.3、base64 0.22.1、fnv 1.0.7。',
          ),
        ] else
          const Text('入口和每个模块最多 64 KiB。可选 1 至 16 个附加模块，合计最多 256 KiB。'),
        const SizedBox(height: 10),
        DropdownButtonFormField<int>(
          initialValue: delay,
          decoration: const InputDecoration(labelText: '最早执行时间'),
          items: const [
            DropdownMenuItem(value: 0, child: Text('批准后立即排队')),
            DropdownMenuItem(value: 30, child: Text('预览生成 30 秒后')),
            DropdownMenuItem(value: 300, child: Text('预览生成 5 分钟后')),
          ],
          onChanged: (value) => setState(() => delay = value ?? 0),
        ),
      ] else
        const Text('最多 16 个文本文件，每个不超过 64 KiB，总计不超过 256 KiB。仅显示筛选结果中的可用文件。'),
      if (cargo) ...[
        const SizedBox(height: 18),
        FilledButton.icon(
          onPressed: folder == null
              ? null
              : () => run(
                  () => widget.goalRevision != null
                      ? reviewGoalCargo(
                          handle: handle,
                          peer: device.peer,
                          scope: scope(folder!),
                          delaySeconds: delay,
                          goalRevision: widget.goalRevision!,
                        )
                      : reviewCargoProject(
                          handle: handle,
                          peer: device.peer,
                          scope: scope(folder!),
                          delaySeconds: delay,
                        ),
                ),
          icon: const Icon(Icons.fact_check_outlined),
          label: const Text('核对清单并预览'),
        ),
      ] else ...[
        OutlinedButton(onPressed: find, child: const Text('列出本机文件')),
        for (final path in paths)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(path),
            value: selected.contains(path),
            onChanged: selected.length >= 16 && !selected.contains(path)
                ? null
                : (v) => setState(() {
                    if (v == true) {
                      selected.add(path);
                    } else {
                      selected.remove(path);
                    }
                  }),
          ),
        FilledButton(
          onPressed: selected.isEmpty
              ? null
              : () => run(
                  () => rust
                      ? reviewRustProject(
                          handle: handle,
                          peer: device.peer,
                          scope: scope(folder!),
                          paths: ['src/lib.rs', ...selected],
                          delaySeconds: delay,
                        )
                      : reviewVirtualProject(
                          handle: handle,
                          peer: device.peer,
                          scope: scope(folder!),
                          paths: selected.toList(),
                        ),
                ),
          child: Text(
            rust ? '预览入口和 ${selected.length} 个模块' : '预览 ${selected.length} 个文件',
          ),
        ),
      ],
      TextButton(onPressed: index, child: const Text('返回记录')),
    ],
  );
  String status(VirtualProject r) {
    if (r.vmSha256 == null || r.state != 'completed') return label(r.state);
    return switch (r.testVerdict) {
      'passed' => '单元测试通过',
      'test_failed' => '存在失败的测试',
      'compile_error' => '编译失败，未运行测试',
      'incomplete' => '未执行全部测试',
      _ => '报告不可用',
    };
  }

  String startTime(VirtualProject r) {
    final date = DateTime.fromMillisecondsSinceEpoch(
      int.parse(r.startAt!) * 1000,
    );
    return date.toLocal().toString().split('.').first;
  }

  Widget testReport(VirtualProject r) {
    final colors = Theme.of(context).colorScheme;
    final styles = Theme.of(context).textTheme;
    final passed = r.testVerdict == 'passed';
    final incomplete = r.testVerdict == 'incomplete';
    final tint = passed
        ? colors.primaryContainer
        : incomplete
        ? colors.tertiaryContainer
        : colors.errorContainer;
    final ink = passed
        ? colors.onPrimaryContainer
        : incomplete
        ? colors.onTertiaryContainer
        : colors.onErrorContainer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: tint,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                Icon(
                  passed
                      ? Icons.check_circle_outline
                      : incomplete
                      ? Icons.info_outline
                      : Icons.error_outline,
                  color: ink,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        status(r),
                        style: styles.titleMedium?.copyWith(
                          color: ink,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (r.testSummary case final summary?)
                        Text(
                          summary,
                          style: styles.bodyMedium?.copyWith(color: ink),
                        ),
                      Text(
                        r.cargo
                            ? 'Cargo 1.97.1 · Linux KVM · ${r.files.length} 个文件'
                            : 'Rust 1.97.1 · Linux KVM · ${r.files.length} 个源码文件',
                        style: styles.bodySmall?.copyWith(color: ink),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        Text(
          r.testVerdict == 'compile_error' ? '编译器诊断' : '测试输出',
          style: styles.titleSmall,
        ),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: colors.surfaceContainerLowest,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: SelectableText(
            r.testLog!.trimRight(),
            key: const ValueKey('workspace-output'),
            style: TextStyle(
              fontFamily: 'Menlo',
              fontSize: 13,
              height: 1.45,
              color: colors.onSurface,
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text('结果 SHA-256  ${r.resultSha256}', style: styles.bodySmall),
        const SizedBox(height: 6),
        const Text('报告未写回本机工程。每 5 秒核对原文件和设备权限，最多显示两分钟。'),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('运行环境与源码清单'),
          children: [sourceInfo(r)],
        ),
      ],
    );
  }

  Widget sourceInfo(VirtualProject r) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('本机来源  ${match(r)?.displayPath ?? "已失效"}'),
      Text('设备指纹  ${device.device}'),
      if (r.vmSha256 != null) ...[
        const SizedBox(height: 8),
        if (r.cargo) ...[
          const Text('Cargo 1.97.1 · Linux KVM · 1 核 · 3 GiB · 最长 45 秒'),
          Text(
            '完整测试范围 · ${r.files.length} 个文件 · ${r.files.fold<int>(0, (n, f) => n + f.bytes)} 字节',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const Text('按 Cargo.lock 离线验证全部成员，不运行项目构建脚本。'),
        ] else
          const Text('Rust 1.97.1 · Linux KVM · 1 核 · 3 GiB · 最长 45 秒'),
        const Text('在一次性虚拟机中执行选中源码中的测试，不挂载宿主目录，也不提供网络设备。'),
        if (['review', 'uploading', 'ready'].contains(r.state))
          Text('最早执行时间  ${startTime(r)}（本机时间，仍需批准）')
        else
          Text('计划开始时间  ${startTime(r)}（本机时间）'),
        const SizedBox(height: 8),
        SelectableText('镜像 SHA-256\n${r.vmSha256}'),
      ] else
        const Text('程序在独立 WebAssembly 内存中读取输入，限制 4 MiB 线性内存。不运行文件中的代码。'),
      ExpansionTile(
        title: Text(r.vmSha256 == null ? '文件和程序摘要' : '文件和清单摘要'),
        children: [
          SelectableText(
            r.vmSha256 != null
                ? '清单 SHA-256\n${r.fingerprint}'
                : '程序 SHA-256\n${r.moduleSha256}\n清单 SHA-256\n${r.fingerprint}',
          ),
          for (final f in r.files) SelectableText('${f.path}\n${f.sha256}'),
        ],
      ),
      for (final f in r.files) Text('${f.path} · ${f.bytes} 字节'),
      const SizedBox(height: 12),
    ],
  );

  Widget preview(VirtualProject r) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SizedBox(height: 10),
      if (widget.goalRevision != null && r.testLog != null)
        const Text('下方为设备测试结果。关闭此窗口后，请在项目目标中核对测试清单是否一致。'),
      if (r.testLog != null)
        testReport(r)
      else ...[
        Text(status(r), style: Theme.of(context).textTheme.titleMedium),
        sourceInfo(r),
        if (r.result != null) ...[
          SelectableText(r.result!, key: const ValueKey('workspace-output')),
          Text('结果 SHA-256  ${r.resultSha256}'),
          const Text('显示期间每 5 秒核对原文件和设备权限，最多显示两分钟。'),
        ],
      ],
      if (r.state == 'review') ...[
        if (widget.goalRevision != null)
          const Text('批准上传后，目标验收还需远程用例与本机一致。关闭窗口不会取消已提交的任务。'),
        if (r.cargo)
          const Text('请逐项核对清单，确认不含密钥或隐私信息。批准后发送列表中的全部文件，暂存副本未单独加密。此步不会运行测试。')
        else if (r.vmSha256 != null)
          const Text('核对设备和镜像摘要。上传全部所列源码，设备会暂存未加密副本。请先排除密钥和隐私内容。此步不会编译或运行。')
        else
          const Text('批准后发送完整文件和程序。请排除密钥和个人隐私。设备暂存未加密的输入，上传后仍需单独批准执行。'),
        FilledButton(
          onPressed: () => run(
            () => transferVirtualProject(
              handle: handle,
              id: r.id,
              approval: r.approval!,
            ),
            expected: r,
          ),
          child: const Text('仅批准上传副本'),
        ),
      ] else ...[
        if (r.state == 'ready') ...[
          if (r.vmSha256 != null)
            const Text('批准后即使关闭桌面，节点也能独立编译和运行一次。诊断可能包含源码，结果最多保留 24 小时。')
          else
            const Text('批准后，设备可独立运行一次统计程序，执行时清除上传分片，结果最多保留 24 小时。'),
          FilledButton(
            onPressed: () => run(
              () => executeVirtualProject(
                handle: handle,
                id: r.id,
                scope: scope(match(r)!),
                approval: r.approval!,
              ),
              expected: r,
            ),
            child: Text(
              r.cargo
                  ? '批准运行 Cargo 测试'
                  : r.vmSha256 == null
                  ? '批准运行统计程序'
                  : '批准编译并运行测试',
            ),
          ),
        ],
        if (r.state == 'uploading')
          OutlinedButton(
            onPressed: () => resume(r),
            child: const Text('续传缺失文件'),
          ),
        if (['queued', 'running', 'unconfirmed'].contains(r.state))
          OutlinedButton(
            onPressed: () => run(() => read(r), expected: r),
            child: Text(r.vmSha256 == null ? '同步统计结果' : '同步测试结果'),
          ),
        remove(r),
      ],
      TextButton(
        onPressed: index,
        child: Text(r.state == 'review' ? '放弃预览' : '返回记录'),
      ),
    ],
  );
}
