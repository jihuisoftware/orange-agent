import 'dart:async';

import 'package:flutter/material.dart';

import 'src/rust/api/host.dart';
import 'src/rust/api/owned_node.dart';

/// The desktop only sends selected text files with the pinned statistics module.
/// Neither the workspace token nor an absolute path is sent to the node.
class VirtualProjectDialog extends StatefulWidget {
  const VirtualProjectDialog({
    super.key,
    required this.handle,
    required this.device,
    required this.folders,
  });
  final String handle;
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
  bool busy = false;
  int epoch = 0;
  Timer? expiry, monitor;
  _Mode mode = _Mode.history;
  String? note, deleting;

  bool live(int n) => mounted && n == epoch;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(index());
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
          items = rows;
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
          paths = list;
          busy = false;
          if (list.isEmpty) note = '未找到可用的文本文件。';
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
        BridgeError(code: 'OWNED_NOT_FOUND') => '未找到该副本，或节点未开启隔离工作区。不会自动重新上传。',
        BridgeError(code: 'OWNED_DENIED') => '设备拒绝访问，请重新核对配对。',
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
                    '隔离工作区',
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
  Widget listing() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SizedBox(height: 8),
      const Text(
        '在自己的设备上统计多份文件的行数和 TODO 数量。只传选中文件的完整副本和内置程序，不共享目录访问权。需要节点已开启工作区。',
      ),
      const SizedBox(height: 12),
      FilledButton.icon(
        onPressed: folders.isEmpty
            ? null
            : () => setState(() {
                clear();
                mode = _Mode.choose;
                folder = folders.first;
                pattern.text = '**';
              }),
        icon: const Icon(Icons.add),
        label: const Text('选择文件副本'),
      ),
      if (folders.isEmpty) const Text('请先在工作区授权本机目录。'),
      for (final r in items) ...[
        const Divider(height: 24),
        Text(label(r.state)),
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
      TextField(
        controller: pattern,
        decoration: const InputDecoration(labelText: '文件筛选，例如 **/*.txt'),
      ),
      const Text('最多 16 个文本文件，每个不超过 64 KiB，总计不超过 256 KiB。仅显示筛选结果中的可用文件。'),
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
                () => reviewVirtualProject(
                  handle: handle,
                  peer: device.peer,
                  scope: scope(folder!),
                  paths: selected.toList(),
                ),
              ),
        child: Text('预览 ${selected.length} 个文件'),
      ),
      TextButton(onPressed: index, child: const Text('返回记录')),
    ],
  );
  Widget preview(VirtualProject r) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SizedBox(height: 10),
      Text(label(r.state), style: Theme.of(context).textTheme.titleMedium),
      Text('本机来源  ${match(r)?.displayPath ?? "已失效"}'),
      Text('设备指纹  ${device.device}'),
      const Text('程序在独立 WebAssembly 内存中读取输入，限制 4 MiB 线性内存。不运行文件中的代码。'),
      ExpansionTile(
        title: const Text('文件和程序摘要'),
        children: [
          SelectableText(
            '程序 SHA-256\n${r.moduleSha256}\n清单 SHA-256\n${r.fingerprint}',
          ),
          for (final f in r.files) SelectableText('${f.path}\n${f.sha256}'),
        ],
      ),
      for (final f in r.files) Text('${f.path} · ${f.bytes} 字节'),
      const SizedBox(height: 12),
      if (r.state == 'review') ...[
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
            child: const Text('批准运行统计程序'),
          ),
        ],
        if (r.state == 'uploading')
          OutlinedButton(
            onPressed: () => resume(r),
            child: const Text('续传缺失文件'),
          ),
        if (r.result != null) ...[
          SelectableText(r.result!, key: const ValueKey('workspace-output')),
          Text('结果 SHA-256  ${r.resultSha256}'),
          const Text('显示期间每 5 秒核对原文件和设备权限，最多显示两分钟。'),
        ],
        if (['queued', 'running', 'unconfirmed'].contains(r.state))
          OutlinedButton(
            onPressed: () => run(() => read(r), expected: r),
            child: const Text('同步统计结果'),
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
