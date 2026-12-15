import 'dart:async';

import 'package:flutter/material.dart';

import 'model_controller.dart' show describeModelError;
import 'src/rust/api/resources.dart';

/// Deletion is a separate, time-limited operation on a host-selected snapshot.
class WeightCacheDialog extends StatefulWidget {
  const WeightCacheDialog({
    super.key,
    required this.handle,
    required this.onChanged,
  });
  final String handle;
  final Future<void> Function() onChanged;
  @override
  State<WeightCacheDialog> createState() => _WeightCacheState();
}

class _WeightCacheState extends State<WeightCacheDialog>
    with WidgetsBindingObserver {
  late final String handle = widget.handle;
  List<WeightCacheItem> items = [];
  WeightRemoval? review;
  String? notice;
  bool busy = false;
  bool committing = false;
  Timer? timer;
  int epoch = 0;
  bool current(int id) => mounted && id == epoch;
  String size(String value) {
    final n = int.parse(value);
    return n < 1024
        ? '$n 字节'
        : n < 1048576
        ? '${(n / 1024).toStringAsFixed(1)} KiB'
        : '${(n / 1048576).toStringAsFixed(1)} MiB';
  }

  String name(String kind) => switch (kind) {
    'general' => '通用模型',
    'coder' => '代码模型',
    'model' => '视觉问答模型',
    'projector' => '视觉投影',
    _ => '未知组件',
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(load());
  }

  Future<void> cancel(String id) async {
    try {
      await cancelWeightRemoval(handle: handle, ticket: id);
    } catch (_) {
      if (mounted && !committing && review == null) {
        setState(() => notice = '取消未确认。请重新核对缓存，原确认将自动过期。');
      }
    }
  }

  void forget() {
    timer?.cancel();
    final old = review;
    review = null;
    if (old != null) unawaited(cancel(old.ticket));
  }

  @override
  void dispose() {
    ++epoch;
    WidgetsBinding.instance.removeObserver(this);
    forget();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && !committing) {
      ++epoch;
      setState(() {
        forget();
        busy = false;
        items = [];
        notice = '已退出确认，请重新检查缓存。';
      });
    }
  }

  Future<void> load([String? message]) async {
    final n = ++epoch;
    setState(() {
      forget();
      busy = true;
      notice = message;
      items = [];
    });
    try {
      final list = await weightCacheItems(handle: handle);
      if (current(n)) setState(() => items = list);
    } catch (e) {
      if (current(n)) setState(() => notice = describeModelError(e));
    } finally {
      if (current(n)) setState(() => busy = false);
    }
  }

  Future<void> preview(WeightCacheItem item, bool partial) async {
    if (busy) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      final p = await reviewWeightRemoval(
        handle: handle,
        kind: item.kind,
        temporary: partial,
      );
      if (!current(n) ||
          p.filename != item.filename ||
          p.sha256 != item.sha256 ||
          p.temporary != partial ||
          p.bytes != (partial ? item.partialBytes : item.installedBytes) ||
          p.files < 1) {
        await cancel(p.ticket);
        if (current(n)) await load('缓存发生变化，请按新的占用量重新选择。');
        return;
      }
      setState(() => review = p);
      timer = Timer(const Duration(seconds: 90), () {
        if (current(n)) unawaited(load('确认已过期，没有移除文件。'));
      });
    } catch (e) {
      if (current(n)) await load(describeModelError(e));
    } finally {
      if (current(n)) setState(() => busy = false);
    }
  }

  Future<void> confirm() async {
    final p = review;
    if (busy || p == null) return;
    timer?.cancel();
    final n = ++epoch;
    final refresh = widget.onChanged;
    setState(() {
      review = null;
      busy = true;
      committing = true;
      items = [];
    });
    String message;
    try {
      final count = await confirmWeightRemoval(
        handle: handle,
        ticket: p.ticket,
        digest: p.digest,
      );
      message = count == p.bytes
          ? '已移除 ${size(count)} 的${p.temporary ? "暂存文件" : "应用内权重副本"}。'
          : '移除结果与预览不一致，请检查当前占用。';
    } catch (e) {
      message = describeModelError(e);
    }
    try {
      await refresh();
    } catch (_) {
      message = '模型状态尚未确认，请重新检查。';
    }
    if (current(n)) {
      committing = false;
      await load(message);
    }
  }

  Widget row(WeightCacheItem item) {
    final installed = item.installedBytes, partial = item.partialBytes;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(name(item.kind), style: Theme.of(context).textTheme.titleSmall),
          Text(item.filename, style: Theme.of(context).textTheme.bodySmall),
          if (installed == null && partial == null) const Text('未缓存'),
          Wrap(
            spacing: 10,
            children: [
              if (installed != null)
                TextButton(
                  key: ValueKey('remove-${item.kind}'),
                  onPressed: busy ? null : () => preview(item, false),
                  child: Text('移除权重 · ${size(installed)}'),
                ),
              if (partial != null)
                TextButton(
                  key: ValueKey('partial-${item.kind}'),
                  onPressed: busy ? null : () => preview(item, true),
                  child: Text('清除暂存 · ${size(partial)}'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = review;
    final total = items.fold<int>(
      0,
      (sum, v) =>
          sum +
          int.parse(v.installedBytes ?? '0') +
          int.parse(v.partialBytes ?? '0'),
    );
    return PopScope(
      canPop: !committing,
      child: AlertDialog(
        title: Text(
          p == null
              ? '管理模型缓存'
              : p.temporary
              ? '清除暂存文件？'
              : '移除本机权重？',
        ),
        scrollable: true,
        content: SizedBox(
          width: 490,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (busy) const LinearProgressIndicator(),
              if (notice != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(notice!, key: const ValueKey('weight-notice')),
                ),
              if (p != null) ...[
                Text(p.filename, style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Text('${p.files} 个文件 · ${size(p.bytes)} · ${p.bytes} 字节'),
                const SizedBox(height: 10),
                Text(
                  p.temporary
                      ? '仅移除此组件未完成的传输，下次需要重新传输。'
                      : '这台设备需重新下载或导入此组件才能再次使用。已生成的对话和你导入时选择的原文件都会保留。',
                ),
                const SizedBox(height: 10),
                Text(
                  '清单 SHA-256',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
                SelectableText(
                  p.sha256,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const Text('90 秒内有效。文件变更或被占用时会停止。'),
              ] else if (items.isNotEmpty) ...[
                Text('应用内文件合计 ${size(total.toString())}。只显示固定清单中的组件，使用中不能移除。'),
                const Divider(),
                for (final item in items) row(item),
              ],
            ],
          ),
        ),
        actions: [
          if (p != null) ...[
            TextButton(
              key: const ValueKey('weight-keep'),
              onPressed: () => load(),
              child: const Text('保留文件'),
            ),
            FilledButton(
              key: const ValueKey('weight-approve'),
              onPressed: busy ? null : confirm,
              child: Text(p.temporary ? '确认清除暂存' : '确认移除权重'),
            ),
          ] else ...[
            TextButton(
              onPressed: busy ? null : () => load(),
              child: const Text('重新检查'),
            ),
            TextButton(
              onPressed: committing ? null : () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        ],
      ),
    );
  }
}
