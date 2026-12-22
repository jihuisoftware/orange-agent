import 'dart:async';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'personal_navigation.dart';
import 'src/rust/api/checks.dart';
import 'src/rust/api/host.dart';

/// Explicit native directory selection is owned by the workspace page.
/// A preview grants no write. Only the reviewed digest can cross that boundary.
class WorkspaceChecksPanel extends StatefulWidget {
  const WorkspaceChecksPanel({
    super.key,
    required this.gateway,
    required this.workspaces,
    required this.edits,
  });
  final ChatGateway gateway;
  final List<WorkspaceView> workspaces;
  final List<EditingAccessView> edits;
  @override
  State<WorkspaceChecksPanel> createState() => _WorkspaceChecksPanelState();
}

class _WorkspaceChecksPanelState extends State<WorkspaceChecksPanel>
    with WidgetsBindingObserver {
  final source = TextEditingController(),
      cases = TextEditingController(),
      instruction = TextEditingController();
  String? workspace, progress, notice;
  CheckReport? report;
  RepairReview? review;
  bool applying = false;
  Timer? timer;
  int epoch = 0;
  bool get busy => progress != null;
  bool get frozen => busy || review != null;
  String get handle => widget.gateway.handle;
  bool live(int n) => mounted && n == epoch;
  List<WorkspaceView> get available => widget.workspaces
      .where(
        (w) => w.permissionActive && w.sessionAccess && w.sessionToken != null,
      )
      .toList();
  WorkspaceView? get current =>
      available.where((w) => w.workspaceId == workspace).firstOrNull;
  EditingAccessView? get edit => widget.edits
      .where(
        (e) =>
            e.workspaceId == workspace &&
            e.permissionActive &&
            e.sessionToken != null,
      )
      .firstOrNull;
  bool get ready =>
      current != null &&
      source.text.trim().isNotEmpty &&
      cases.text.trim().isNotEmpty;
  bool get canRepair =>
      ready && edit != null && instruction.text.trim().isNotEmpty;
  bool passed(CheckReport r) =>
      r.results.isNotEmpty && r.results.every((row) => row.passed);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    source.dispose();
    cases.dispose();
    instruction.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(WorkspaceChecksPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.workspaces
        .where((w) => w.workspaceId == workspace)
        .firstOrNull;
    final grant = oldWidget.edits
        .where(
          (e) =>
              e.workspaceId == workspace &&
              e.permissionActive &&
              e.sessionToken != null,
        )
        .firstOrNull;
    if (oldWidget.gateway.handle != handle || old != current || grant != edit) {
      reset(previous: oldWidget.gateway.handle);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) setState(reset);
  }

  Future<void> discard(String owner, RepairReview pending) async {
    final discardEpoch = epoch;
    try {
      await discardWorkspaceRepair(handle: owner, runId: pending.preview.runId);
    } catch (_) {
      if (mounted && owner == handle && epoch == discardEpoch) {
        setState(() => notice = '未确认关闭原预览。不会自动执行，请核对运行记录。');
      }
    }
  }

  void reset({String? previous, bool clear = true}) {
    ++epoch;
    timer?.cancel();
    if (review != null && !applying) {
      unawaited(discard(previous ?? handle, review!));
    }
    review = null;
    progress = null;
    report = null;
    notice = null;
    applying = false;
    if (clear) {
      workspace = null;
      source.clear();
      cases.clear();
      instruction.clear();
    }
  }

  CheckSelection selection() {
    final w = current!;
    return CheckSelection(
      scope: HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      ),
      source: source.text.trim(),
      cases: cases.text.trim(),
    );
  }

  String error(Object e, {bool writing = false}) => switch (e is BridgeError
      ? e.code
      : '') {
    'CHECK_PATH' => '请填写工作区内的 .js 或 .sql 文件及 .json 用例文件。',
    'CHECK_CASES' => '请检查 JSON 用例格式。需要 1 至 16 条用例，每条提供 args 数组和 expected 标量。',
    'CHECK_SIZE' => '仅支持非空 UTF-8 文本，每个文件不超过 8 KiB。',
    'CHECK_READ' => '无法读取选定文件，请检查相对路径和当前授权。',
    'CHECK_CHANGED' ||
    'EDITING_PERMISSION_CHANGED' ||
    'CHECK_REVIEW_REQUIRED' => '文件、用例、权限或预览已变化，请重新运行测试。',
    'CHECK_CONTEXT' => '修复输入过长。请缩短源码、说明或用例，模型输入总计最多 3000 字节。',
    'CHECK_NO_PATCH' => '模型没有给出可用的完整修改。请补充要求后重试。',
    'CHECK_CANDIDATE_FAILED' => '候选代码仍有用例未通过，已停止，未写入。',
    'CHECK_PASSED' => '当前代码已通过，不需要修改。',
    'CHECK_POST_CHANGED' => '写入后文件或用例已变化。请核对目录并重新测试。',
    'CHECK_SUMMARY_FAILED' => '写入后未取得运行摘要，请核对文件并重新测试。',
    'MODEL_CAPABILITY_UNAVAILABLE' => '请切换到本机通用模型。',
    'MODEL_SERVICE_UNAVAILABLE' ||
    'MODEL_NOT_CONFIGURED' ||
    'MODEL_NOT_INSTALLED' => '请先在模型页启动本机通用模型。',
    _ => writing ? '写入结果未确认，请检查原文件和运行恢复页，不要重复提交。' : '检查未完成，请核对本机模型、授权和文件。',
  };

  Future<void> run({required bool repair}) async {
    if (frozen || !ready || (repair && !canRepair)) return;
    final ticket = ++epoch;
    final owner = handle;
    final choice = selection();
    final editing = edit;
    final goal = instruction.text.trim();
    setState(() {
      report = null;
      notice = null;
      progress = '正在运行原始用例…';
    });
    try {
      final original = await checkWorkspaceCases(
        handle: owner,
        selection: choice,
      );
      if (!live(ticket)) return;
      setState(() => report = original);
      if (passed(original)) {
        setState(() => notice = '全部用例通过，没有修改文件。');
        return;
      }
      if (!repair) return;
      setState(() => progress = '本机模型正在修复，候选代码会先在内存复测…');
      final model = await widget.gateway.localModel();
      if (!live(ticket)) return;
      final proposed = await suggestWorkspaceRepair(
        handle: owner,
        request: RepairRequest(
          selection: choice,
          edit: editing!,
          modelId: model.modelId,
          sourceSha256: original.sourceSha256,
          casesSha256: original.casesSha256,
          instruction: goal,
        ),
      );
      if (!live(ticket)) {
        await discard(owner, proposed);
        return;
      }
      if (proposed.preview.path != choice.source ||
          proposed.preview.originalSha256 != original.sourceSha256 ||
          proposed.candidate.casesSha256 != original.casesSha256 ||
          proposed.candidate.sourceSha256 != proposed.preview.resultSha256 ||
          !passed(proposed.candidate) ||
          proposed.candidate.results.length != original.results.length) {
        await discard(owner, proposed);
        throw const FormatException('Review mismatch');
      }
      setState(() => review = proposed);
      timer = Timer(const Duration(minutes: 2), () {
        if (live(ticket)) {
          setState(() {
            reset(clear: false);
            notice = '预览已过期，请重新测试。';
          });
        }
      });
    } catch (e) {
      if (live(ticket)) {
        setState(() {
          notice = error(e);
          if (e is BridgeError && e.code == 'CHECK_CHANGED') report = null;
        });
      }
    } finally {
      if (live(ticket)) setState(() => progress = null);
    }
  }

  Future<void> publish() async {
    final pending = review;
    if (pending == null || busy) return;
    final n = ++epoch;
    timer?.cancel();
    setState(() {
      applying = true;
      progress = '正在核对版本、写入并从磁盘复测…';
      notice = null;
    });
    try {
      final actual = await applyWorkspaceRepair(
        handle: handle,
        runId: pending.preview.runId,
        previewDigest: pending.preview.previewDigest,
      );
      if (!live(n)) return;
      if (actual.sourceSha256 != pending.preview.resultSha256 ||
          actual.casesSha256 != pending.candidate.casesSha256 ||
          actual.results.length != pending.candidate.results.length) {
        throw const FormatException('Version mismatch');
      }
      setState(() {
        report = actual;
        notice = passed(actual) ? '已写入，磁盘复测全部通过。' : '已写入，但磁盘复测失败。请核对文件和保留原件。';
      });
    } catch (e) {
      if (live(n)) {
        setState(() {
          report = null;
          notice = error(e, writing: true);
        });
      }
    } finally {
      if (live(n)) {
        setState(() {
          applying = false;
          review = null;
          progress = null;
        });
      }
    }
  }

  Widget field(
    TextEditingController c,
    String label,
    String hint, {
    int lines = 1,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      key: ValueKey('check-$label'),
      enabled: !frozen,
      controller: c,
      minLines: lines,
      maxLines: lines + 1,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        border: const OutlineInputBorder(),
      ),
      onChanged: (_) => setState(() {
        report = null;
        notice = null;
      }),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final baseline = report;
    final proposed = review;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('验证与修复', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            const Text('只读取选定的两个文件。测试在本机独立运行，不执行项目安装、构建脚本或终端命令。'),
            const ExpansionTile(
              title: Text('支持的文件与用例示例'),
              children: [
                SelectableText(
                  'JavaScript 纯函数示例\nfunction solve(a, b) { return a + b; }\n\nSQL 单值查询示例\nSELECT ?1 + ?2;\n\n用例文件示例\n[{"args":[2,3],"expected":5},{"args":[-4,1],"expected":-3}]\n\n每个文件最多 8 KiB，每组 1–16 条用例，每条最多 8 个标量参数。SQL 布尔参数映射为 1 或 0。',
                ),
              ],
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              key: ValueKey('scope-$workspace'),
              initialValue: current?.workspaceId,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: '测试工作区',
                border: OutlineInputBorder(),
              ),
              items: [
                for (final w in available)
                  DropdownMenuItem(
                    value: w.workspaceId,
                    child: Text(w.displayPath, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: frozen
                  ? null
                  : (value) => setState(() {
                      reset();
                      workspace = value;
                    }),
            ),
            if (current == null || edit == null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: frozen
                      ? null
                      : () => PersonalNavigation.jumpTo(
                          context,
                          PersonalSection.workspace,
                        ),
                  child: Text(
                    current == null ? '前往工作区选择文件夹' : '只读模式 · 前往工作区授予编辑权限',
                  ),
                ),
              ),
            const SizedBox(height: 12),
            field(source, '源文件', 'sum.js 或 sum.sql'),
            field(cases, '用例文件', 'sum.cases.json'),
            field(instruction, '修复要求', '例如，返回两个参数的和。仅测试时可留空。', lines: 2),
            const Text(
              '本机模型最多尝试两次。若首次修改未通过，会参考失败用例和本机运算符试算再修复。修改内容和要求记入本机运行记录。',
            ),
            if (!frozen)
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  OutlinedButton.icon(
                    onPressed: ready ? () => run(repair: false) : null,
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('只运行测试'),
                  ),
                  FilledButton.icon(
                    onPressed: canRepair ? () => run(repair: true) : null,
                    icon: const Icon(Icons.auto_fix_high),
                    label: const Text('测试并尝试修复'),
                  ),
                ],
              ),
            if (progress != null) ...[
              const LinearProgressIndicator(),
              Text(progress!),
              if (!applying)
                TextButton(
                  onPressed: () => setState(() {
                    reset(clear: false);
                    notice = '已停止等待，迟到的建议不会写入。';
                  }),
                  child: const Text('停止等待'),
                ),
            ],
            if (notice != null) SelectableText(notice!),
            if (baseline != null) ...[
              const Divider(),
              Text(
                '磁盘测试 · ${baseline.results.where((r) => r.passed).length} / ${baseline.results.length} 通过',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              for (final row in baseline.results)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    row.passed
                        ? Icons.check_circle_outline
                        : Icons.error_outline,
                    color: row.passed
                        ? Colors.green
                        : Theme.of(context).colorScheme.error,
                  ),
                  title: Text('用例 ${row.index} · 输入 ${row.arguments}'),
                  subtitle: SelectableText(
                    '预期 ${row.expected}　实际 ${row.error ?? row.actual}',
                  ),
                ),
            ],
            if (proposed != null && !applying) ...[
              const Divider(),
              Text(
                '第 ${proposed.attempts} 次修改 · ${proposed.candidate.results.length} 条用例均已通过，尚未写入',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              SelectableText(
                '文件 ${proposed.preview.path}\n原始摘要 ${proposed.preview.originalSha256}\n修改后摘要 ${proposed.preview.resultSha256}\n用例摘要 ${proposed.candidate.casesSha256}',
              ),
              const SizedBox(height: 8),
              SelectableText(
                proposed.preview.diff,
                style: const TextStyle(fontFamily: 'monospace'),
              ),
              const Text('只批准上方这一处文件替换，原件由本机保留。批准后会重新读取文件并测试。'),
              Wrap(
                spacing: 10,
                children: [
                  FilledButton(
                    onPressed: publish,
                    child: const Text('批准此修改并复测'),
                  ),
                  TextButton(
                    onPressed: () => setState(() {
                      reset(clear: false);
                      notice = '已放弃修改。';
                    }),
                    child: const Text('放弃修改'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
