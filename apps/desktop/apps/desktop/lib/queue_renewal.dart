// Only ever restores an undispatched row. A lost acknowledgement can be
// resolved by refreshing that same job; the UI never enqueues a replacement.
import 'dart:async';

import 'package:flutter/material.dart';

import 'owned_model.dart';
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/studio.dart';

class QueueRenewalDialog extends StatefulWidget {
  const QueueRenewalDialog({
    super.key,
    required this.handle,
    required this.job,
    required this.current,
    required this.refresh,
  });
  final String handle;
  final StudioJob job;
  final bool Function() current;
  final Future<void> Function() refresh;
  @override
  State<QueueRenewalDialog> createState() => _Review();
}

class _Review extends State<QueueRenewalDialog> with WidgetsBindingObserver {
  late final String handle;
  QueueRenewal? preview;
  Timer? timer;
  bool submitted = false;
  bool closed = false;
  bool checking = false;
  String? notice;
  bool get live => mounted && !closed && widget.current();

  @override
  void initState() {
    super.initState();
    handle = widget.handle;
    WidgetsBinding.instance.addObserver(this);
    unawaited(load());
  }

  Future<void> discard(QueueRenewal row) async {
    try {
      await discardQueueRenewal(handle: handle, ticket: row.ticket);
    } catch (_) {
      // A closed host destroys its ticket. A live host also enforces expiry.
      if (mounted && closed) {
        setState(() => notice = '未能确认预览已移除。未提交批准，预览到期后失效。');
      }
    }
  }

  void invalidate(String reason) {
    if (closed || !mounted) return;
    final prior = preview;
    timer?.cancel();
    setState(() {
      closed = true;
      preview = null;
      notice = reason;
    });
    if (prior != null) unawaited(discard(prior));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    timer?.cancel();
    final prior = preview;
    if (prior != null) unawaited(discard(prior));
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      invalidate(submitted ? '请回到任务列表核对结果，不会重复提交。' : '预览已清除，请重新核对。');
    }
  }

  bool matches(QueueRenewal row) {
    final job = widget.job;
    return row.id == job.id &&
        row.project == job.project &&
        row.session == job.session &&
        row.title == job.title &&
        row.ordinal == job.ordinal &&
        row.model == job.model &&
        row.priority == job.priority &&
        row.device == job.device &&
        row.after == job.after &&
        row.codex == job.codex &&
        row.outputLimit == job.outputLimit &&
        row.input.trim().isNotEmpty &&
        row.destination.isNotEmpty &&
        (int.tryParse(row.expiresUnix) ?? 0) * 1000 >
            DateTime.now().millisecondsSinceEpoch;
  }

  Future<void> load() async {
    try {
      final row = await reviewQueueRenewal(
        handle: widget.handle,
        id: widget.job.id,
      );
      if (!live || !matches(row)) {
        await discard(row);
        invalidate('原任务已变化，请刷新任务列表。');
        return;
      }
      setState(() => preview = row);
      timer = Timer.periodic(const Duration(seconds: 3), (_) async {
        if (checking || closed || submitted || !mounted) return;
        checking = true;
        try {
          if (!matches(row)) {
            invalidate('预览已过期，请重新打开。');
            return;
          }
          await widget.refresh();
          if (!submitted && !live) invalidate('任务或权限已变化，原预览已清除。');
        } finally {
          checking = false;
        }
      });
    } catch (e) {
      invalidate(switch (e) {
        BridgeError(code: 'TEXT_LOCAL_ONLY') => '内容标记为仅本机或含疑似凭据。移出队列后可在原会话修改。',
        BridgeError(code: 'STUDIO_DEVICE_UNAVAILABLE' || 'OWNED_CHANGED') =>
          '原设备或配对不可用，不能更换设备继续。',
        BridgeError(code: 'CODEX_UNAVAILABLE' || 'STUDIO_ENGINE_CHANGED') =>
          '原引擎或版本不可用，未切换引擎。',
        BridgeError(
          code: 'MODEL_NOT_CONFIGURED' ||
              'TXT_MODEL_UNAVAILABLE' ||
              'CHAT_MODEL_CHANGED' ||
              'MODEL_SERVICE_UNAVAILABLE',
        ) =>
          '请恢复原本机模型后再核对。',
        _ => '无法核对任务、输入或授权。请刷新原任务，未重新排队。',
      });
    }
  }

  Future<void> approve(QueueRenewal row) async {
    if (submitted || !identical(row, preview)) return;
    if (!live || !matches(row)) {
      invalidate('预览已失效，请刷新。');
      return;
    }
    timer?.cancel();
    setState(() {
      submitted = true;
      preview = null;
    });
    try {
      await approveQueueRenewal(handle: widget.handle, ticket: row.ticket);
      if (mounted && !closed && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context, true);
      }
    } catch (e) {
      invalidate(
        e is BridgeError && e.code == 'STUDIO_QUEUE_REVIEW'
            ? '任务或授权已变化，请重新核对。'
            : '未确认重新排队结果，请查看原任务。不会重复提交。',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final row = preview;
    return AlertDialog(
      title: const Text('重新核对排队请求'),
      scrollable: true,
      content: SizedBox(
        width: 540,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (notice != null)
              Text(notice!)
            else if (row == null)
              const LinearProgressIndicator()
            else ...[
              Text('${row.title} · 第 ${row.ordinal} 轮'),
              Text(
                '${row.codex ? "Codex" : "Orange"} · ${row.device ? ownedModelLabel(row.model) : "本机"} · ${row.destination}',
              ),
              Text('${row.protocol} · 最多 ${row.outputLimit} 输出 tokens · 不收费'),
              Text(
                row.history.isEmpty
                    ? '不引用历史'
                    : '引用第 ${row.history.join("、")} 轮',
              ),
              if (row.after != null)
                Text('等待前置任务「${row.parentTitle}」完成，不传递前置内容。'),
              if (row.priority) const Text('保留优先处理'),
              const Divider(),
              SelectableText(
                row.input,
                key: const ValueKey('queue-renewal-input'),
              ),
              const Divider(),
              Text(
                row.device
                    ? '批准后 15 分钟内，最多向这台设备发送一次上方文本。'
                    : '批准后 15 分钟内，最多由上述本机模型处理一次。',
              ),
              const Text('沿用原任务编号。若已暂停全局调度，本次批准不会解除暂停。'),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: submitted && !closed
              ? null
              : () => Navigator.pop(context, false),
          child: Text(closed ? '关闭' : '返回'),
        ),
        if (row != null)
          FilledButton(
            key: const ValueKey('queue-renewal-approve'),
            onPressed: () => approve(row),
            child: const Text('批准原任务重新排队'),
          ),
      ],
    );
  }
}
