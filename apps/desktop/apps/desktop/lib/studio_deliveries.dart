import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/rust/api/studio.dart';

/// Read-only projection. The parent re-reads the exact row before navigating.
class StudioDeliveries extends StatefulWidget {
  const StudioDeliveries({
    super.key,
    required this.handle,
    required this.scope,
    required this.open,
  });
  final String handle;
  final StudioToolScope scope;
  final ValueChanged<StudioDelivery>? open;

  @override
  State<StudioDeliveries> createState() => _DeliveriesState();
}

class _DeliveriesState extends State<StudioDeliveries>
    with WidgetsBindingObserver {
  Future<List<StudioDelivery>>? rows;

  void load() =>
      rows = studioDeliveries(handle: widget.handle, scope: widget.scope);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    load();
  }

  @override
  void didUpdateWidget(StudioDeliveries old) {
    super.didUpdateWidget(old);
    if (old.handle != widget.handle || old.scope != widget.scope) load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => setState(() {
    rows = null;
    if (state == AppLifecycleState.resumed) load();
  });

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Widget entry(StudioDelivery row) {
    final repair = row.kind == 'repair';
    final heading = switch (row.kind) {
      'markdown' => '研究报告 · Markdown',
      'sales' => 'Excel 和 Word 销售报告',
      _ => '工程修复',
    };
    final label = row.digest.substring(0, 12);
    final status = switch (row.state) {
      'diagnosis_pending' => '已登记诊断，结果未确认。请核对原助手，勿重复派发',
      'compile_failed' => '编译未通过，尚未执行测试',
      'tests_failed' => '原测试失败，尚未修复',
      'unresolved' => '隔离复测未通过，原件未写入',
      'passed' => '原测试已通过',
      'proposed' => '候选补丁待审阅，尚未写入',
      'applied' => '已写入，可核对差异',
      'reverted' => '已回滚',
      'completed' => '已保存',
      'unknown' when repair => '写入或回滚待核对，不会自动重试',
      'unknown' => '保存待核对，不会重写',
      _ => '请核对原记录',
    };
    final location = switch (row.kind) {
      'markdown' => '本机 .md 文件 · 校验值 $label',
      'sales' => '本机目录 Orange-Sales-$label',
      _ =>
        '任务 ${row.id.split("-").first} · ${row.state == "diagnosis_pending" ? "待核对" : "版本 $label"}',
    };
    final actionable =
        !repair || const {'proposed', 'applied', 'unknown'}.contains(row.state);
    return ListTile(
      key: ValueKey('delivery-${row.kind}-${row.id}'),
      contentPadding: EdgeInsets.zero,
      title: Text(heading),
      subtitle: Text('$status\n$location'),
      trailing: !actionable
          ? null
          : TextButton(
              onPressed: widget.open == null ? null : () => widget.open!(row),
              child: Text(repair ? '连接核对' : '核对文件'),
            ),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<StudioDelivery>>(
    key: ObjectKey(rows),
    future: rows,
    builder: (_, snapshot) {
      if (snapshot.hasError) {
        return TextButton(
          onPressed: () => setState(load),
          child: const Text('无法核对交付记录，刷新'),
        );
      }
      final items = snapshot.data;
      if (items == null || items.isEmpty) return const SizedBox.shrink();
      return ExpansionTile(
        key: const ValueKey('studio-deliveries'),
        tilePadding: EdgeInsets.zero,
        title: Text('本会话交付 · ${items.length} 项'),
        initiallyExpanded: true,
        children: items.map(entry).toList(),
      );
    },
  );
}

/// User-selected UTF-8 Markdown, rendered as plain text only after both
/// the file digest and the current session receipt have been checked.
class ResearchReadback extends StatefulWidget {
  const ResearchReadback({
    super.key,
    required this.handle,
    required this.scope,
    required this.row,
    required this.current,
  });
  final String handle;
  final StudioToolScope scope;
  final StudioDelivery row;
  final bool Function() current;

  @override
  State<ResearchReadback> createState() => _ReadbackState();
}

class _ReadbackState extends State<ResearchReadback>
    with WidgetsBindingObserver {
  static const channel = MethodChannel('orange_agent/platform');
  String? body, notice;
  bool busy = false, revoked = false;
  int epoch = 0;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    watch();
  }

  void watch() {
    timer?.cancel();
    final ticket = epoch;
    timer = Timer(const Duration(seconds: 2), () async {
      if (!mounted || revoked || ticket != epoch) return;
      final valid = await authorized();
      if (!mounted || revoked || ticket != epoch) return;
      if (!valid) return revoke();
      watch();
    });
  }

  Future<bool> authorized() async {
    if (!mounted || revoked || !widget.current()) return false;
    try {
      final rows = await studioDeliveries(
        handle: widget.handle,
        scope: widget.scope,
      );
      return mounted &&
          !revoked &&
          widget.current() &&
          rows.any(
            (r) =>
                r.kind == 'markdown' &&
                r.id == widget.row.id &&
                r.digest == widget.row.digest,
          );
    } catch (_) {
      return false;
    }
  }

  void revoke() {
    timer?.cancel();
    if (!mounted || revoked) return;
    setState(() {
      epoch++;
      revoked = true;
      body = null;
      busy = false;
      notice = '已清除预览。请返回原会话重新核对权限。';
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) revoke();
  }

  @override
  void dispose() {
    timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> verify() async {
    if (busy || revoked) return;
    final ticket = ++epoch;
    setState(() {
      body = notice = null;
      busy = true;
    });
    try {
      if (!await authorized()) return revoke();
      final file = await channel.invokeMapMethod<String, dynamic>(
        'selectResearchDocument',
        ['md'],
      );
      if (!mounted || ticket != epoch || file == null) return;
      final text = file['text'];
      if (file['extension'] != 'md' ||
          file['sha256'] != widget.row.digest ||
          text is! String ||
          sha256.convert(utf8.encode(text)).toString() != widget.row.digest) {
        throw const FormatException();
      }
      if (!await authorized()) return revoke();
      await confirmResearchReport(
        handle: widget.handle,
        scope: widget.scope,
        id: widget.row.id,
        content: text,
      );
      if (!await authorized()) return revoke();
      if (mounted && ticket == epoch) setState(() => body = text);
    } catch (_) {
      if (mounted && ticket == epoch) {
        setState(() => notice = '文件或授权不匹配，未显示内容，也未改动文件。');
      }
    } finally {
      if (mounted && ticket == epoch) {
        setState(() => busy = false);
        watch();
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('只读核对研究报告'),
    scrollable: true,
    content: SizedBox(
      width: 580,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('请选回原 Markdown 文件，核对通过后仅显示文本。'),
          if (!revoked) SelectableText('SHA-256 ${widget.row.digest}'),
          if (busy) const LinearProgressIndicator(),
          if (notice != null) Text(notice!),
          if (body != null)
            SelectableText(body!, key: const ValueKey('research-verified')),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
      if (!revoked)
        FilledButton(
          onPressed: busy ? null : verify,
          key: const ValueKey('research-verify'),
          child: const Text('选择原文件'),
        ),
    ],
  );
}
