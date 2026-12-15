import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/rust/api/host.dart' show BridgeError, HostWorkspaceRef;
import 'src/rust/api/workflows.dart';

class WorkflowPanel extends StatefulWidget {
  const WorkflowPanel({
    super.key,
    required this.handle,
    required this.workspace,
    required this.modelId,
  });
  final String handle;
  final HostWorkspaceRef workspace;
  final String? modelId;
  @override
  State<WorkflowPanel> createState() => _WorkflowPanelState();
}

class _WorkflowPanelState extends State<WorkflowPanel>
    with WidgetsBindingObserver {
  final files = TextEditingController(), manual = TextEditingController();
  String kind = 'code-review';
  bool expanded = false, withModel = false, busy = false, validating = false;
  WorkflowReview? preview;
  WorkflowReport? report;
  WorkflowUsage? stats;
  Timer? check;
  String? message;
  int epoch = 0;
  bool current(int ticket) => mounted && expanded && ticket == epoch;
  bool get code => kind == 'code-review';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    clear();
    files.dispose();
    manual.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        clear();
        expanded = false;
        files.clear();
        manual.clear();
        withModel = false;
        stats = null;
      });
    }
  }

  Future<void> cancel(String id) async {
    try {
      await cancelWorkflow(handle: widget.handle, id: id);
    } catch (e) {
      if (mounted && preview?.id == id) {
        setState(() => message = '停止状态未确认，已隐藏本次内容。');
      }
    }
  }

  void clear([String? notice]) {
    epoch++;
    check?.cancel();
    final v = preview;
    if (v != null) unawaited(cancel(v.id));
    preview = null;
    report = null;
    message = notice;
    busy = false;
  }

  String describe(Object e) => switch (e is BridgeError ? e.code : '') {
    'WORKFLOW_INVALID' => '请核对文件类型、数量和相对路径，不要重复选择同一路径。',
    'WORKFLOW_LIMIT' => '单个文件不能超过 64 KiB，所选文件合计不能超过 256 KiB。',
    'WORKFLOW_CONTEXT' => '内容超过模型上下文。可缩小范围或关闭模型建议。',
    'WORKFLOW_MODEL_UNCONFIRMED' => '模型结果未确认，没有自动重试。',
    'WORKFLOW_STORAGE' => '无法记录任务状态，请检查本机存储。',
    'WORKFLOW_SOURCE_UNAVAILABLE' => '无法读取完整来源，请核对文件和工作区权限。',
    'WORKFLOW_STALE' => '本次确认、版本或权限已变化，请重新核对。',
    'MODEL_CAPABILITY_UNAVAILABLE' ||
    'MODEL_NOT_CONFIGURED' ||
    'TXT_MODEL_UNAVAILABLE' => '模型建议需要连接可用的本机通用模型。',
    _ => '无法核对任务状态，已隐藏结果。请检查目录和本机服务。',
  };

  Future<void> usage() async {
    final ticket = epoch;
    try {
      final value = await workflowUsage(
        handle: widget.handle,
        workspace: widget.workspace,
        kind: kind,
      );
      if (current(ticket)) setState(() => stats = value);
    } catch (e) {
      if (current(ticket)) {
        setState(() {
          stats = null;
          clear(describe(e));
        });
      }
    }
  }

  Future<bool> valid() async {
    final v = preview;
    if (v == null || busy) return false;
    final ticket = epoch;
    try {
      await validateWorkflow(
        handle: widget.handle,
        workspace: widget.workspace,
        id: v.id,
      );
      return current(ticket);
    } catch (e) {
      if (current(ticket)) setState(() => clear(describe(e)));
      return false;
    }
  }

  void watch() {
    check?.cancel();
    check = Timer.periodic(const Duration(seconds: 4), (_) async {
      if (validating || busy) return;
      validating = true;
      try {
        await valid();
      } finally {
        validating = false;
      }
    });
  }

  Future<void> prepare() async {
    if (busy) return;
    setState(() {
      clear();
      busy = true;
    });
    final ticket = epoch;
    final paths = files.text
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    try {
      final v = await prepareWorkflow(
        handle: widget.handle,
        workspace: widget.workspace,
        kind: kind,
        files: paths,
        withModel: withModel,
      );
      if (!current(ticket)) {
        await cancel(v.id);
        return;
      }
      if (v.kind != kind ||
          v.modelId != (withModel ? widget.modelId : null) ||
          v.files.length != paths.length ||
          !List.generate(
            paths.length,
            (i) => v.files[i].path == paths[i],
          ).every((same) => same)) {
        await cancel(v.id);
        throw const FormatException('Workflow projection mismatch');
      }
      setState(() {
        preview = v;
        busy = false;
        watch();
      });
    } catch (e) {
      if (current(ticket)) setState(() => clear(describe(e)));
    }
  }

  Future<void> execute() async {
    final v = preview;
    if (v == null || busy || report != null) return;
    final baseline = manual.text.trim();
    final seconds = int.tryParse(baseline);
    if (baseline.isNotEmpty &&
        (seconds == null || seconds < 1 || seconds > 86400)) {
      setState(() => message = '人工参考耗时需为 1 到 86400 秒之间的整数，或留空。');
      return;
    }
    final n = ++epoch;
    setState(() {
      busy = true;
      message = null;
    });
    try {
      final result = await runWorkflow(
        handle: widget.handle,
        workspace: widget.workspace,
        id: v.id,
        approval: v.approval,
        manualMs: seconds == null ? null : seconds * 1000,
      );
      if (!current(n)) return;
      if (result.id != v.id) {
        throw const FormatException('Wrong workflow result');
      }
      setState(() {
        busy = false;
        report = result;
        manual.clear();
      });
      await usage();
    } catch (e) {
      if (current(n)) {
        setState(() => clear(describe(e)));
        await usage();
      }
    }
  }

  Future<void> copy() async {
    final r = report;
    if (r == null || !await valid() || r != report) return;
    try {
      await Clipboard.setData(ClipboardData(text: r.text));
      if (mounted && r == report) setState(() => message = '已复制带来源的规则报告。');
    } catch (_) {
      if (mounted && r == report) setState(() => message = '无法写入剪贴板。');
    }
  }

  String seconds(String ms) => (int.parse(ms) / 1000).toStringAsFixed(2);
  @override
  Widget build(BuildContext context) {
    final v = preview, r = report, u = stats;
    final locked = v != null || busy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: Icon(
              expanded ? Icons.expand_less : Icons.fact_check_outlined,
            ),
            label: const Text('本机工作自动化'),
            onPressed: () {
              setState(() {
                clear();
                expanded = !expanded;
                stats = null;
                withModel = false;
                files.clear();
                manual.clear();
              });
              if (expanded) unawaited(usage());
            },
          ),
        ),
        if (expanded) ...[
          Wrap(
            spacing: 8,
            children: [
              for (final entry in const {
                'code-review': '代码审阅',
                'document-outline': '文档整理',
              }.entries)
                ChoiceChip(
                  label: Text(entry.value),
                  selected: kind == entry.key,
                  onSelected: locked
                      ? null
                      : (on) {
                          if (!on) return;
                          setState(() {
                            clear();
                            kind = entry.key;
                            files.clear();
                            manual.clear();
                            stats = null;
                            withModel = false;
                          });
                          unawaited(usage());
                        },
                ),
            ],
          ),
          Text(
            code
                ? '只读定位合并标记、TODO、FIXME、调试输出、行末空白和超长行。不会运行源码。'
                : '从 Markdown 与 TXT 整理标题、待办和完成项，识别重复文件。不会移动或改写原件。',
          ),
          if (!locked) ...[
            TextField(
              controller: files,
              minLines: 2,
              maxLines: 7,
              decoration: InputDecoration(
                labelText: '相对路径，每行一个，最多 12 个',
                hintText: code ? 'src/main.rs' : 'notes.md',
              ),
            ),
            CheckboxListTile(
              value: withModel,
              title: const Text('附加本机模型建议'),
              subtitle: Text(
                widget.modelId == null
                    ? '连接通用模型后可用。规则检查无需模型。'
                    : '单独批准后发送给本机模型。不会调用工具或联网。',
              ),
              onChanged: widget.modelId == null
                  ? null
                  : (value) => setState(() => withModel = value ?? false),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton(
                onPressed: prepare,
                child: const Text('只读核对文件版本'),
              ),
            ),
          ],
          if (v != null && r == null) ...[
            for (final f in v.files)
              SelectableText('${f.path} · ${f.bytes} 字节\nSHA-256 ${f.sha256}'),
            if (v.modelInput != null) ...[
              Text('模型 ${v.modelLabel} · 下方为本机模型将收到的完整内容'),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: SingleChildScrollView(
                  primary: false,
                  child: SelectableText(v.modelInput!),
                ),
              ),
            ] else
              const Text('此次只运行本机规则，不调用模型。'),
            TextField(
              controller: manual,
              enabled: !busy,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '同一任务的人工耗时（秒，选填）'),
            ),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: busy ? null : execute,
                  child: Text(v.modelInput == null ? '运行本机规则' : '批准规则及本机推理'),
                ),
                TextButton(
                  onPressed: () =>
                      setState(() => clear(busy ? '已请求取消，未自动重试。' : '已放弃本次确认。')),
                  child: Text(busy ? '取消本次任务' : '放弃本次确认'),
                ),
              ],
            ),
          ],
          if (r != null) ...[
            Text('规则报告 · ${r.findings} 项 · ${r.elapsedMs} 毫秒'),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 300),
              child: SingleChildScrollView(
                primary: false,
                child: SelectableText(r.text),
              ),
            ),
            if (r.modelNotes != null) ...[
              const Text('模型建议 · 请对照原文核实'),
              SelectableText(r.modelNotes!),
            ],
            Wrap(
              spacing: 8,
              children: [
                TextButton(onPressed: copy, child: const Text('复制规则报告')),
                OutlinedButton(
                  onPressed: prepare,
                  child: const Text('重新核对同一批文件'),
                ),
                TextButton(
                  onPressed: () => setState(() => clear()),
                  child: const Text('更改文件'),
                ),
              ],
            ),
          ],
          if (busy) const LinearProgressIndicator(),
          if (message != null) Text(message!),
          if (u != null) ...[
            const Divider(),
            Text(
              '近 7 天 · 完成 ${u.completed}/${u.attempts} 次 · 使用 ${u.activeDays} 天 · 执行合计 ${seconds(u.executionMs)} 秒',
            ),
            if (u.comparisons > 0)
              Text(
                '${u.comparisons} 次可对比任务 · 人工记录 ${seconds(u.manualMs)} 秒 · 程序执行 ${seconds(u.comparedMs)} 秒',
              ),
          ],
        ],
      ],
    );
  }
}
