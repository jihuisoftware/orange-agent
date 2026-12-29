import 'package:flutter/material.dart';

import 'studio_mission.dart';
import 'task_plan.dart';
import 'memory_fact.dart' show RecallHint;
import 'tool_flow_plan.dart';
import 'tool_capabilities.dart';

export 'task_plan.dart';

/// Describes the preview only. The workbench still checks the live draft,
/// project, session and privacy policy when the user requests it.
class StudioTaskShortcut extends StatelessWidget {
  const StudioTaskShortcut({
    super.key,
    required this.draft,
    required this.onPreview,
    required this.enabled,
    this.selected,
  });

  final TextEditingController draft;
  final VoidCallback onPreview;
  final bool Function() enabled;
  final TaskIntent? selected;

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: draft,
        builder: (context, value, _) {
          if (value.text.trim().isEmpty ||
              value.composing.isValid && !value.composing.isCollapsed) {
            return const SizedBox.shrink();
          }
          final intent = selected ?? TaskIntent.infer(value.text);
          final label = switch (intent) {
            TaskIntent.general => '预览任务',
            TaskIntent.tools when ToolFlowIntent.suggest(value.text) != null =>
              '预览工作流',
            _ => '预览${intent.title}',
          };
          return TextButton(
            key: const ValueKey('studio-preview-task'),
            onPressed: enabled() ? onPreview : null,
            style: TextButton.styleFrom(
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          );
        },
      );
}

class TaskPreview extends StatefulWidget {
  const TaskPreview({
    super.key,
    required this.text,
    required this.available,
    this.loadTools,
    this.loadRecall,
    this.selected,
    this.onIntentChanged,
  });

  final String text;
  final TaskAvailability available;
  final TaskIntent? selected;
  final ValueChanged<TaskIntent>? onIntentChanged;
  final Future<FlowInventory> Function()? loadTools;
  final Future<RecallHint?> Function()? loadRecall;

  @override
  State<TaskPreview> createState() => _TaskPreviewState();
}

class _TaskPreviewState extends State<TaskPreview> {
  late final inferred = TaskIntent.infer(widget.text);
  late TaskIntent intent = widget.selected ?? inferred;
  late final inventory = widget.loadTools?.call();
  late final hint = widget.loadRecall?.call();
  late bool collaboration = widget.selected == null
      ? TaskIntent.suggestsCollaboration(widget.text)
      : intent == TaskIntent.collaboration;

  @override
  Widget build(BuildContext context) {
    final available = widget.available;
    final text = widget.text,
        occupied = available.occupied,
        linked = available.linked,
        serviceLinked = available.serviceLinked;
    final plan = TaskPlan(text, intent, available);
    final size = plan.size,
        offers = plan.offers,
        tools = plan.tools,
        project = plan.project,
        sales = plan.sales,
        reader = plan.reader,
        flow = plan.flow;
    final permits = plan.permits;
    void choose(TaskDestinationChoice value) {
      if (permits(value)) {
        Navigator.of(context).pop((destination: value, intent: intent));
      }
    }

    if (collaboration && available.mission != null) {
      return StudioMissionPreview(
        plan: available.mission!,
        delegated: available.delegated,
        delegate: permits(TaskDestinationChoice.delegate)
            ? () => choose(TaskDestinationChoice.delegate)
            : null,
        back: () => setState(() => collaboration = false),
        save: () => choose(TaskDestinationChoice.mission),
      );
    }
    return AlertDialog(
      title: Row(
        children: [
          Icon(intent.icon),
          const SizedBox(width: 10),
          Expanded(
            child: DropdownButtonHideUnderline(
              child: DropdownButton<TaskIntent>(
                key: const ValueKey('task-change-intent'),
                value: intent,
                isExpanded: true,
                style: Theme.of(context).textTheme.titleLarge,
                hint: const Text('任务类型'),
                items: [
                  for (final option in TaskIntent.values)
                    DropdownMenuItem(
                      value: option,
                      child: Text(
                        option.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (option) {
                  if (option == null) return;
                  widget.onIntentChanged?.call(option);
                  setState(() {
                    intent = option;
                    collaboration = option == TaskIntent.collaboration;
                  });
                },
              ),
            ),
          ),
        ],
      ),
      scrollable: true,
      content: SizedBox(
        width: 490,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(text),
            if (plan.suggestions.isNotEmpty)
              if (permits(TaskDestinationChoice.remember))
                TextButton.icon(
                  key: const ValueKey('task-remember'),
                  icon: const Icon(Icons.bookmark_add_outlined),
                  onPressed: () => choose(TaskDestinationChoice.remember),
                  label: Text('核对 ${plan.suggestions.length} 条记忆建议'),
                )
              else
                const Text('此输入包含可保留的要求。若需保存，请先在个人记忆中授权写入。'),
            const Divider(height: 28),
            if (offers.isNotEmpty) ...[
              Text('本次工具与上限', style: Theme.of(context).textTheme.titleSmall),
              for (final offer in offers)
                Text(
                  offer.description,
                  key: ValueKey('task-tool-${offer.tool.name}'),
                ),
              const Divider(height: 18),
            ],
            if (flow != null || tools) ...[
              Text('本机工作流', style: Theme.of(context).textTheme.titleSmall),
              if (widget.loadTools != null)
                FutureBuilder<FlowInventory>(
                  future: inventory,
                  builder: (_, snapshot) {
                    final catalog = snapshot.data;
                    if (catalog == null) {
                      return Text(
                        snapshot.hasError ? '无法核对工具权限，请打开项目工具检查。' : '正在核对本机工具…',
                      );
                    }
                    final requested = flow ?? const ToolFlowIntent([], false);
                    final plan = catalog.suggest(requested);
                    final manual = requested.names.isEmpty;
                    final plugins = manual
                        ? catalog.available
                              .map((p) => p.tool.name)
                              .toSet()
                              .length
                        : plan.steps.length;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          manual
                              ? '本机有 ${catalog.available.length} 个可选文本插件 · 未发起连接'
                              : '本机配置匹配 ${plan.steps.length} / ${requested.names.length} · 未发起连接',
                          key: const ValueKey('task-tool-status'),
                        ),
                        if (plan.steps.isNotEmpty)
                          Text(
                            plan.steps
                                .map((s) => flowLabel(s.name))
                                .join(' → '),
                          ),
                        for (final issue in plan.issues) Text(issue),
                        Text(
                          PersonalTool.plugin
                              .offer(calls: plugins, detail: '每步需批准')
                              .description,
                        ),
                        if (requested.summary && catalog.summary != null)
                          Text(
                            PersonalTool.summary
                                .offer(
                                  missing: plugins == 0
                                      ? '需先选择可用插件'
                                      : !available.localModel
                                      ? '尚未连接本机模型'
                                      : null,
                                  detail: '单独批准，最多 256 token',
                                )
                                .description,
                          ),
                      ],
                    );
                  },
                ),
              if (widget.loadTools == null) const Text('未核对项目权限，请先检查工具配置。'),
              const Divider(height: 18),
            ],
            Text(
              reader
                  ? '调研步骤'
                  : project
                  ? '本机工程诊断'
                  : tools
                  ? '单次调用步骤'
                  : sales
                  ? '本机分析步骤'
                  : '建议的文本步骤',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            for (final (i, line) in plan.steps.indexed)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text('${i + 1}. $line'),
              ),
            const SizedBox(height: 14),
            Text(
              tools
                  ? '打开工具时不带入草稿、会话或文件，也不会自动连接工具服务。'
                  : sales
                  ? '带入当前需求，可修改后再选择文件。只在本机分析，保存报告需另行确认。'
                  : '仅带入当前输入，原草稿保留。不会附带对话、文件或权限，也不会调用模型。',
            ),
            if (project) const Text('本机诊断不会上传源码或自动调用模型。'),
            if (reader && plan.documentTask == null)
              Text(
                size <= 600
                    ? '问题可带入首份资料的提问框和本机报告主题。请自行选择文件或输入网址，不会用草稿搜索网页。'
                    : '问题超过 600 字节，打开资料时不带入草稿。',
              ),
            if (intent == TaskIntent.recurring)
              Text(
                permits(TaskDestinationChoice.digest)
                    ? '可带着本条要求连接独立后台，选择资料箱文件并预览具体时刻。只有批准后才启用计划。'
                    : '这里仅拟定方案，不会启动定时任务。',
              ),
            if (linked)
              const Text('这份草稿已有目标。打开可继续核对原进度，不会再次创建。')
            else if (occupied)
              const Text('已有未保存的文本目标，请先处理原草稿。')
            else if (size > 600)
              Text('当前 $size 字节，带入文本目标前请缩短到 600 字节以内。'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        if (linked)
          FilledButton.tonal(
            key: const ValueKey('task-open-linked'),
            onPressed: () => choose(TaskDestinationChoice.linked),
            child: const Text('打开已关联目标'),
          )
        else if (occupied)
          OutlinedButton(
            onPressed: () => choose(TaskDestinationChoice.existing),
            child: const Text('查看原草稿'),
          )
        else if (permits(TaskDestinationChoice.text))
          FilledButton.tonal(
            key: const ValueKey('task-to-goal'),
            onPressed: () => choose(TaskDestinationChoice.text),
            child: Text(sales || tools ? '只起草文本' : '带入文本目标'),
          ),
        if (permits(TaskDestinationChoice.recall))
          OutlinedButton.icon(
            key: const ValueKey('task-recall'),
            onPressed: () => choose(TaskDestinationChoice.recall),
            icon: const Icon(Icons.manage_search),
            label: FutureBuilder<RecallHint?>(
              future: hint,
              builder: (_, state) {
                final value = state.data;
                if (value == null) return const Text('查找已授权记忆');
                return Text(
                  '核对 ${value.count} 条相关记忆${value.conflict ? " · 有冲突" : ""}',
                );
              },
            ),
          ),
        if (permits(TaskDestinationChoice.mission) ||
            permits(TaskDestinationChoice.delegate))
          OutlinedButton.icon(
            key: const ValueKey('task-to-mission'),
            onPressed: () => available.missionLinked
                ? choose(TaskDestinationChoice.mission)
                : setState(() => collaboration = true),
            icon: const Icon(Icons.groups_outlined),
            label: Text(available.missionLinked ? '打开已关联协作' : '预览多 Agent 分工'),
          ),
        if (permits(TaskDestinationChoice.digest))
          FilledButton.icon(
            key: const ValueKey('task-to-digest'),
            onPressed: () => choose(TaskDestinationChoice.digest),
            icon: const Icon(Icons.event_repeat),
            label: const Text('安排周期摘要'),
          ),
        if (permits(TaskDestinationChoice.service))
          OutlinedButton(
            key: const ValueKey('task-to-service'),
            onPressed: () => choose(TaskDestinationChoice.service),
            child: Text(
              available.delegated
                  ? '核对原后台协作'
                  : serviceLinked
                  ? '核对原后台任务'
                  : '带入独立后台（单轮）',
            ),
          ),
        if (project)
          FilledButton(
            key: const ValueKey('task-to-project'),
            onPressed: () => choose(TaskDestinationChoice.project),
            child: const Text('带入项目工具'),
          ),
        if (reader)
          FilledButton(
            key: const ValueKey('task-to-reader'),
            onPressed: () => choose(TaskDestinationChoice.reader),
            child: Text(
              plan.documentTask?.label ??
                  (size <= 600 ? '带着问题查阅资料' : '打开文档与网页'),
            ),
          ),
        if (flow != null)
          FilledButton.icon(
            key: const ValueKey('task-to-flow'),
            onPressed: () => choose(TaskDestinationChoice.flow),
            icon: const Icon(Icons.account_tree_outlined),
            label: const Text('编排工作流'),
          ),
        if (permits(TaskDestinationChoice.tools))
          FilledButton.icon(
            key: const ValueKey('task-to-tools'),
            onPressed: () => choose(TaskDestinationChoice.tools),
            icon: const Icon(Icons.handyman_outlined),
            label: const Text('选择工具或查看记录'),
          ),
        if (sales)
          FilledButton.icon(
            key: const ValueKey('task-to-sales'),
            onPressed: () => choose(TaskDestinationChoice.sales),
            icon: const Icon(Icons.table_view),
            label: const Text('带入销售分析'),
          ),
      ],
    );
  }
}
