import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/rust/api/host.dart';
import 'src/rust/api/local_txt.dart';

/// Session-scoped. The parent keys this by host, workspace grant and model.
class LocalTxtPanel extends StatefulWidget {
  const LocalTxtPanel({
    super.key,
    required this.handle,
    required this.workspace,
    required this.directory,
    required this.modelId,
  });
  final String handle, directory;
  final HostWorkspaceRef workspace;
  final String? modelId;
  @override
  State<LocalTxtPanel> createState() => _LocalTxtPanelState();
}

class _LocalTxtPanelState extends State<LocalTxtPanel>
    with WidgetsBindingObserver {
  final path = TextEditingController(), question = TextEditingController();
  TextHistory? history;
  TextReview? review;
  String? notice;
  bool expanded = false, busy = false, checking = false, sending = false;
  int epoch = 0;
  Timer? timer;
  static const platform = MethodChannel('orange_agent/platform');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  bool current(int n) => mounted && epoch == n;
  int get now => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  bool expired(String? value) =>
      value != null && (int.tryParse(value) ?? 0) <= now;
  String? get last =>
      history?.uncertainRequest ?? history?.turns.lastOrNull?.requestId;

  Future<void> cancel(String handle, String id) async {
    try {
      await cancelLocalTxt(handle: handle, requestId: id);
    } catch (_) {
      // The result may already be committed. Only inspection can resolve it.
      if (mounted && sending) setState(() => notice = '取消结果未知，请查询原记录。');
    }
  }

  void reset([String? message]) {
    ++epoch;
    timer?.cancel();
    final pending = review;
    if (pending != null) unawaited(cancel(widget.handle, pending.requestId));
    review = null;
    history = null;
    busy = sending = false;
    notice = message;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        reset();
        question.clear();
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    path.dispose();
    question.dispose();
    super.dispose();
  }

  String describe(Object error) {
    final code = error is BridgeError
        ? error.code
        : error is PlatformException
        ? error.code
        : '';
    return switch (code) {
      'TXT_HISTORY_CHANGED' => '记录已变化，请先查询原记录。',
      'TXT_UNCONFIRMED' => '结果未知，只查询原记录。不会自动重试。',
      'TXT_MODEL_CHANGED' => '请切回原模型，或清除旧问答后再开始。',
      'TXT_CONTEXT_LIMIT' => '文件和对话超过模型容量。请缩短文件或清除旧问答。',
      'TXT_INVALID_PATH' => '请选当前工作区内的 .txt 文件。',
      'TXT_TOO_LARGE' => '文件超过读取上限，无法完整预览。',
      'TXT_INVALID_TEXT' => '请选择非空 UTF-8 文本。',
      'TXT_SOURCE_CHANGED' => '文件版本已变化，请重新核对原文。',
      'TXT_REVIEW_STALE' => '确认已失效，请重新核对文件和问题。',
      'TXT_MODEL_UNAVAILABLE' || 'MODEL_NOT_CONFIGURED' => '请连接可用的本机模型。',
      'TXT_JOURNAL' => '无法访问本机问答记录，请检查存储空间和权限。',
      _ => '无法核对来源或权限，请检查文件、工作区授权和本地连接。',
    };
  }

  Future<void> choose() async {
    final n = ++epoch;
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      final name = await platform.invokeMethod<String>(
        'chooseLocalTxt',
        widget.directory,
      );
      if (!current(n) || name == null) return;
      path.text = name;
      question.clear();
      await inspect();
    } catch (error) {
      if (current(n)) setState(() => reset(describe(error)));
    } finally {
      if (current(n)) setState(() => busy = false);
    }
  }

  Future<TextHistory> read() => inspectLocalTxt(
    handle: widget.handle,
    workspace: widget.workspace,
    relativePath: path.text,
  );
  void watch() {
    timer?.cancel();
    timer = Timer.periodic(const Duration(seconds: 2), (_) => verify());
  }

  Future<void> verify() async {
    if (busy || checking) return;
    if (expired(review?.expiresUnix) ||
        expired(history?.turns.firstOrNull?.expiresUnix)) {
      setState(() => reset('预览或问答已过期，请重新核对。'));
      return;
    }
    final n = epoch;
    checking = true;
    try {
      final value = await read();
      if (!current(n)) return;
      final turns = review?.history ?? history?.turns;
      if (value.version != (review?.version ?? history?.version) ||
          value.uncertainRequest != history?.uncertainRequest ||
          !listEquals(value.turns, turns)) {
        setState(() => reset('文件或记录已变化，请重新查询。'));
      }
    } catch (error) {
      if (current(n)) setState(() => reset(describe(error)));
    } finally {
      checking = false;
    }
  }

  Future<void> inspect() async {
    setState(() {
      reset();
      busy = true;
    });
    final n = epoch;
    try {
      final value = await read();
      if (!current(n)) return;
      setState(() {
        history = value;
        busy = false;
        watch();
      });
    } catch (error) {
      if (current(n)) setState(() => reset(describe(error)));
    }
  }

  Future<void> preview() async {
    final n = ++epoch;
    final handle = widget.handle;
    setState(() {
      notice = null;
      busy = true;
    });
    try {
      final value = await previewLocalTxt(
        handle: handle,
        workspace: widget.workspace,
        relativePath: path.text,
        question: question.text,
        previous: last,
      );
      if (!current(n)) {
        await cancel(handle, value.requestId);
        return;
      }
      if (value.location != 'local-only' ||
          value.modelId != widget.modelId ||
          value.question != question.text ||
          value.path != path.text ||
          expired(value.expiresUnix) ||
          (history != null && value.version != history!.version) ||
          !listEquals(value.history, history?.turns ?? const <TextTurn>[])) {
        unawaited(cancel(handle, value.requestId));
        setState(() => reset('授权信息发生变化，请重新核对。'));
        return;
      }
      setState(() {
        review = value;
        busy = false;
        watch();
      });
    } catch (error) {
      if (current(n)) setState(() => reset(describe(error)));
    }
  }

  Future<void> confirm() async {
    final r = review;
    if (r == null || busy) return;
    if (expired(r.expiresUnix)) {
      setState(() => reset('预览已过期，请重新核对。'));
      return;
    }
    final n = ++epoch;
    setState(() {
      busy = sending = true;
      notice = null;
    });
    try {
      final value = await confirmLocalTxt(
        handle: widget.handle,
        workspace: widget.workspace,
        requestId: r.requestId,
        reviewDigest: r.reviewDigest,
        confirmed: true,
      );
      if (!current(n)) return;
      if (value.path != r.path ||
          value.version != r.version ||
          value.turns.lastOrNull?.requestId != r.requestId ||
          value.uncertainRequest != null) {
        setState(() => reset('结果未核实，请查询原记录。'));
        return;
      }
      setState(() {
        history = value;
        question.clear();
        review = null;
        busy = sending = false;
        watch();
      });
    } catch (error) {
      if (current(n)) {
        setState(
          () => reset(error is BridgeError ? describe(error) : '连接中断，请只查询原记录。'),
        );
      }
    }
  }

  Future<void> forget() async {
    final id = last, saved = history;
    if (id == null || saved == null) return;
    final n = epoch;
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('清除这份 TXT 的本机问答？'),
        content: const Text('删除所有轮次和待核对编号，无法恢复。源文件保持原样。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('保留'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('确认清除'),
          ),
        ],
      ),
    );
    if (yes != true || !current(n)) return;
    ++epoch;
    setState(() => busy = true);
    try {
      await forgetLocalTxt(
        handle: widget.handle,
        workspace: widget.workspace,
        relativePath: saved.path,
        version: saved.version,
        lastRequest: id,
      );
      if (current(n + 1)) {
        setState(() {
          reset('已清除本机问答。');
          question.clear();
        });
      }
    } catch (error) {
      if (current(n + 1)) setState(() => reset(describe(error)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = review, h = history;
    final content = r?.content ?? h?.source;
    final blocked = busy || r != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          icon: Icon(expanded ? Icons.expand_less : Icons.description_outlined),
          label: const Text('本机 TXT 问答'),
          onPressed: () => setState(() {
            expanded = !expanded;
            if (!expanded) {
              reset();
              path.clear();
              question.clear();
            }
          }),
        ),
        if (expanded) ...[
          const Text('只读当前工作区。预览不会调用模型或上传。问答在本机保留最多 24 小时。'),
          TextField(
            controller: path,
            enabled: !blocked,
            onChanged: (_) => setState(() {
              reset();
              question.clear();
            }),
            decoration: InputDecoration(
              labelText: 'TXT 相对路径',
              hintText: '例如 notes/日程.txt',
              suffixIcon: TextButton(
                onPressed: blocked ? null : choose,
                child: const Text('选择 TXT'),
              ),
            ),
          ),
          if (!blocked)
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: path.text.isEmpty ? null : inspect,
                  child: const Text('核对原文与记录'),
                ),
                if (last != null)
                  TextButton(onPressed: forget, child: const Text('清除问答')),
              ],
            ),
          if (content != null) ...[
            SelectableText(
              '来源  ${r?.path ?? h!.path}\nSHA-256  ${r?.version ?? h!.version}',
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: SingleChildScrollView(
                primary: false,
                child: SelectableText(content),
              ),
            ),
            for (final t in r?.history ?? h!.turns)
              SelectableText('问  ${t.question}\n答  ${t.answer}\n'),
          ],
          if (h?.uncertainRequest != null)
            SelectableText('原操作结果未知，已停止发送。编号 ${h!.uncertainRequest}')
          else ...[
            TextField(
              controller: question,
              enabled: !blocked,
              minLines: 1,
              maxLines: 4,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: last == null ? '针对这份 TXT 提问' : '继续追问',
              ),
            ),
            if (r == null) ...[
              if (widget.modelId == null) const Text('请先连接本地模型。'),
              FilledButton.tonal(
                onPressed:
                    busy ||
                        widget.modelId == null ||
                        path.text.isEmpty ||
                        question.text.trim().isEmpty
                    ? null
                    : preview,
                child: const Text('预览本次请求'),
              ),
            ] else ...[
              Text(
                '用途  仅回答上面的问题\n处理位置  本机 · ${r.modelName}\n发送给模型  完整原文（${r.bytes} 字节）和上方 ${r.history.length} 轮问答。不开启工具。',
              ),
              Wrap(
                spacing: 8,
                children: [
                  if (!sending)
                    FilledButton(
                      onPressed: confirm,
                      child: const Text('仅批准本次本机问答'),
                    ),
                  TextButton(
                    onPressed: () => setState(
                      () => reset(sending ? '已请求取消，请核对原记录。' : '已拒绝本次推理。'),
                    ),
                    child: Text(sending ? '取消推理' : '拒绝'),
                  ),
                ],
              ),
            ],
          ],
          if (busy) const LinearProgressIndicator(),
          if (notice != null) Text(notice!, semanticsLabel: notice),
        ],
      ],
    );
  }
}
