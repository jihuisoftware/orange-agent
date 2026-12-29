import 'dart:convert';

import 'package:flutter/material.dart';

import 'src/rust/api/collaboration.dart';
import 'studio_mission.dart';
import 'tool_flow_plan.dart';
import 'tool_capabilities.dart';
import 'research/sales_brief.dart';

/// Local suggestions only. Neither the classification nor a suggested step
/// grants access to a model, a tool or an active workspace.
enum TaskIntent {
  writing('写作与整理', Icons.edit_note_outlined),
  engineering('工程开发', Icons.code_outlined),
  tools('工具与扩展', Icons.handyman_outlined),
  collaboration('协作规划', Icons.groups_outlined),
  sales('销售分析', Icons.insights_outlined),
  research('文档与网页', Icons.travel_explore),
  recurring('定期任务', Icons.event_repeat),
  general('文本规划', Icons.account_tree_outlined);

  const TaskIntent(this.title, this.icon);
  final String title;
  final IconData icon;

  static final _repeat = RegExp(
    r'每天|每日|每周|每月|每隔|每个?工作日|每星期|每小时|每分钟|定期|定时|\b(daily|weekly|monthly|every (day|week|month)|schedule)\b',
    caseSensitive: false,
  );
  static final _code = RegExp(
    r'编译|重构|调试|单元测试|跑测试|运行测试|修复.{0,16}(错误|报错|故障|问题|测试|bug)|代码|\b(rust|cargo|dart|flutter|typescript|python|refactor|debug|build|tests?|bug)\b',
    caseSensitive: false,
  );
  static final _read = RegExp(
    r'https?://|网页|文档|表格|网站|联网|检索|搜集|搜索|调研|查阅|\b(pdf|docx?|xlsx?|pptx?|csv|excel|word|research|search)\b',
    caseSensitive: false,
  );
  static final _tools = RegExp(
    r'\b(?:mcp|workflow)\b|工作流|(?:打开|使用|调用|查看)(?:本机|项目|我的)?(?:工具|插件|扩展)|工具记录|文字统计|统计字数|字数统计|Markdown\s*待办|CSV\s*列检查',
    caseSensitive: false,
  );
  static final _sales = RegExp(
    r'销售|营业额|营收|销量|退货统计|收入报表|\b(sales|revenue|turnover)\b',
    caseSensitive: false,
  );
  static final _write = RegExp(
    r'起草|撰写|草拟|写一|总结|整理|汇总|对比|报告|方案|写出|拟定|编写|规划|\b(draft|write|summari[sz]e|report|compare|plan)\b',
    caseSensitive: false,
  );

  static final _collaboration = RegExp(
    r'多\s*agent|协作|分工|并行|分别分析|multi[- ]agent|in parallel',
    caseSensitive: false,
  );

  static final _schedule = RegExp(
    r'自动|定时|定期|每隔|提醒|推送|发送|发给|执行|安排|\b(?:schedule|automatically|send|remind)\b',
    caseSensitive: false,
  );
  static final _salesPeriod = RegExp(
    r'(?:统计|分析|比较|对比|汇总|查看|计算).{0,16}每(?:日|天|周|月)|每(?:日|天|周|月)(?:的)?(?:销售额|营业额|收入|销量)|\b(?:daily|weekly|monthly) sales\b',
    caseSensitive: false,
  );
  static final _documentation = RegExp(
    r'查阅|查找|阅读|检索|调研|搜索|参考|官方文档|\b(?:read|search|research|documentation)\b',
    caseSensitive: false,
  );
  static final _codeAction = RegExp(
    r'修复|报错|编译|调试|重构|单元测试|运行测试|\b(?:fix|debug|refactor|compile)\b',
    caseSensitive: false,
  );

  static TaskIntent infer(String text) {
    if (RegExp(
          r'测试(?:不通过|失败|报错)|(?:检查|诊断).{0,12}(?:项目|工程).{0,16}测试|\bfailing tests?\b',
          caseSensitive: false,
        ).hasMatch(text) &&
        !_repeat.hasMatch(text)) {
      return engineering;
    }
    if (_repeat.hasMatch(text)) {
      if (_sales.hasMatch(text) &&
          _salesPeriod.hasMatch(text) &&
          !_schedule.hasMatch(text)) {
        return sales;
      }
      return recurring;
    }
    if (_read.hasMatch(text) &&
        _documentation.hasMatch(text) &&
        !_codeAction.hasMatch(text) &&
        !_sales.hasMatch(text) &&
        !_tools.hasMatch(text)) {
      return research;
    }
    if (_code.hasMatch(text)) return engineering;
    if (_tools.hasMatch(text)) return tools;
    if (_sales.hasMatch(text)) return sales;
    if (_read.hasMatch(text)) return research;
    if (_collaboration.hasMatch(text)) return collaboration;
    if (_write.hasMatch(text)) return writing;
    return general;
  }

  /// These are editable *text* assignments. Never direct a text-only run to
  /// fabricate a file, an executed test, a source, or an active schedule.
  List<String> get outline => switch (this) {
    collaboration => const [
      '列出并行工作项、依赖与各项交付要求。',
      '拟定分工方案和各分支的复核标准。',
      '整理合并方案，列出待确认的分歧，不声称已经执行。',
    ],
    writing => const [
      '从目标中提取读者、要点和格式要求，列出大纲。',
      '按大纲写出初稿，缺失的信息标成待补充。',
      '对照原目标检查遗漏，修订后只输出完整定稿。',
    ],
    sales => const [
      '确认销售资料、分组、金额和日期列，列出数据缺口。',
      '根据已提供的数据比较月度与分组表现，区分正向销售和冲减。',
      '检查结论与数字，整理销售摘要，不声称已读取或写入文件。',
    ],
    engineering => const [
      '根据需求列出待核实的问题和需要查看的源码，不假定已读文件。',
      '提出修改方案、风险与验证步骤，区分推测和已知事实。',
      '整理可执行的修复与回退清单，不声称已修改或测试。',
    ],
    tools => const [
      '列出所需工具、预期结果和可能产生的外部影响。',
      '准备待核对的参数清单，不假定工具已获授权。',
      '说明如何验收结果，不声称已经调用工具。',
    ],
    research => const [
      '拆分问题，列出需要查阅的资料和应提取的字段。',
      '仅依据目标中已提供的资料起草内容，注明证据缺口。',
      '检查每项结论，输出含待核实事项的报告，不编造来源。',
    ],
    recurring => const [
      '提取执行周期、输入、输出与需要用户授权的操作。',
      '拟定执行、去重、异常暂停和停止条件。',
      '整理为可核对的自动化方案，明确未启用调度。',
    ],
    general => const [
      '提取目标、已知条件和交付要求。',
      '按要求起草回答并标明不确定项。',
      '对照目标检查并输出修订后的完整回答。',
    ],
  };
}

enum TaskDestinationChoice {
  text,
  linked,
  existing,
  project,
  reader,
  service,
  digest,
  sales,
  tools,
  flow,
  mission,
  delegate,
  recall,
}

typedef TaskSelection = ({
  TaskDestinationChoice destination,
  TaskIntent intent,
});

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
    required this.occupied,
    required this.canUseProject,
    this.linked = false,
    this.serviceLinked = false,
    this.delegated = false,
    this.canUseService = false,
    this.canAnalyzeSales = false,
    this.mission,
    this.loadTools,
    this.readingModel = ReadingModel.none,
    this.localModel = false,
    this.localFiles = false,
    this.canRecall = false,
    this.selected,
    this.onIntentChanged,
    this.missionLinked = false,
  });

  final String text;
  final ReadingModel readingModel;
  final bool localModel, localFiles, canRecall;
  final TaskIntent? selected;
  final ValueChanged<TaskIntent>? onIntentChanged;
  final bool serviceLinked, missionLinked, delegated;
  final MissionPlan? mission;
  final Future<FlowInventory> Function()? loadTools;
  final bool occupied, canUseProject, canUseService, linked, canAnalyzeSales;

  @override
  State<TaskPreview> createState() => _TaskPreviewState();
}

class _TaskPreviewState extends State<TaskPreview> {
  late final inferred = TaskIntent.infer(widget.text);
  late TaskIntent intent = widget.selected ?? inferred;
  late final inventory = widget.loadTools?.call();
  late bool collaboration = widget.selected == null
      ? TaskIntent._collaboration.hasMatch(widget.text)
      : intent == TaskIntent.collaboration;

  @override
  Widget build(BuildContext context) {
    final text = widget.text,
        occupied = widget.occupied,
        canUseProject = widget.canUseProject,
        canUseService = widget.canUseService,
        linked = widget.linked,
        canAnalyzeSales = widget.canAnalyzeSales,
        serviceLinked = widget.serviceLinked;
    final size = utf8.encode(text).length;
    final offers = switch (intent) {
      TaskIntent.engineering => TaskTools.engineering(canUseProject),
      TaskIntent.research => TaskTools.reading(
        widget.localFiles,
        widget.readingModel,
      ),
      TaskIntent.sales => TaskTools.sales(
        canAnalyzeSales,
        SalesBrief.fromText(text).previewOnly,
      ),
      _ => const <ToolOffer>[],
    };
    bool offered(PersonalTool tool) =>
        offers.any((o) => o.tool == tool && o.available);
    final project = offered(PersonalTool.project);
    final reader = intent == TaskIntent.research;
    final sales = offered(PersonalTool.tables);
    final tools = intent == TaskIntent.tools;
    final flow = intent != TaskIntent.recurring && (intent == inferred || tools)
        ? ToolFlowIntent.suggest(text)
        : null;
    void choose(TaskDestinationChoice value) =>
        Navigator.of(context).pop((destination: value, intent: intent));
    if (collaboration && widget.mission != null) {
      return StudioMissionPreview(
        plan: widget.mission!,
        delegated: widget.delegated,
        delegate:
            canUseService && size <= 600 && (!serviceLinked || widget.delegated)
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
                                      : !widget.localModel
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
            for (final (i, line)
                in (reader
                        ? [
                            '手动搜索或添加公开网址，每页单独确认。',
                            '从已确认的快照匹配原文，复核段落与出处。',
                            if (offered(PersonalTool.report))
                              '核对引用后另存报告，回到原会话查看交付。',
                          ]
                        : project
                        ? const [
                            '配对原工程助手，核对获准目录和测试范围。',
                            '在隔离副本运行原测试，定位失败文件，能匹配时准备补丁。',
                            '按选择复测候选并展示差异，原件写入需另行批准。',
                          ]
                        : tools
                        ? const [
                            '选择工具，核对服务来源和权限。',
                            '手动填写参数，预览后单独批准本次调用。',
                            '查看返回结果或只读核对调用记录。',
                          ]
                        : sales
                        ? [
                            '选择销售文件或目录，核对识别出的字段。',
                            '计算净销售额、月度趋势和分组排名，并核对总额。',
                            if (offered(PersonalTool.office))
                              '预览后选择保存位置，导出 Excel 和 Word。',
                          ]
                        : intent.outline)
                    .indexed)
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
            if (reader)
              Text(
                size <= 600
                    ? '问题可带入首份资料的提问框和本机报告主题。请自行选择文件或输入网址，不会用草稿搜索网页。'
                    : '问题超过 600 字节，打开资料时不带入草稿。',
              ),
            if (intent == TaskIntent.recurring)
              Text(
                canUseService && size <= 600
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
        else if (size <= 600)
          FilledButton.tonal(
            key: const ValueKey('task-to-goal'),
            onPressed: () => choose(TaskDestinationChoice.text),
            child: Text(sales || tools ? '只起草文本' : '带入文本目标'),
          ),
        if (widget.canRecall && size <= 1200)
          OutlinedButton.icon(
            key: const ValueKey('task-recall'),
            onPressed: () => choose(TaskDestinationChoice.recall),
            icon: const Icon(Icons.manage_search),
            label: const Text('查找已授权记忆'),
          ),
        if (widget.missionLinked || widget.mission != null)
          OutlinedButton.icon(
            key: const ValueKey('task-to-mission'),
            onPressed: () => widget.missionLinked
                ? choose(TaskDestinationChoice.mission)
                : setState(() => collaboration = true),
            icon: const Icon(Icons.groups_outlined),
            label: Text(widget.missionLinked ? '打开已关联协作' : '预览多 Agent 分工'),
          ),
        if (canUseService && intent == TaskIntent.recurring && size <= 600)
          FilledButton.icon(
            key: const ValueKey('task-to-digest'),
            onPressed: () => choose(TaskDestinationChoice.digest),
            icon: const Icon(Icons.event_repeat),
            label: const Text('安排周期摘要'),
          ),
        if (canUseService && !sales && !tools && intent != TaskIntent.recurring)
          OutlinedButton(
            key: const ValueKey('task-to-service'),
            onPressed: () => choose(TaskDestinationChoice.service),
            child: Text(
              widget.delegated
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
            child: Text(size <= 600 ? '带着问题查阅资料' : '打开文档与网页'),
          ),
        if (flow != null)
          FilledButton.icon(
            key: const ValueKey('task-to-flow'),
            onPressed: () => choose(TaskDestinationChoice.flow),
            icon: const Icon(Icons.account_tree_outlined),
            label: const Text('编排工作流'),
          ),
        if (tools || flow != null)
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
