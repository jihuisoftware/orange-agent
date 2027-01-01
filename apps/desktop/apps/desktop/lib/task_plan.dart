import 'dart:convert';

import 'package:flutter/material.dart' show IconData, Icons;

import 'research/sales_brief.dart';
import 'project_progress.dart' show requestsCodexRepair;
import 'memory_fact.dart';
import 'src/rust/api/collaboration.dart' show MissionPlan;
import 'studio_routing.dart';
import 'tool_capabilities.dart';
import 'tool_flow_plan.dart';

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

  static bool suggestsCollaboration(String text) =>
      _collaboration.hasMatch(text);

  static TaskIntent infer(String text) {
    if (requestsCodexRepair(text) && !_repeat.hasMatch(text)) {
      return engineering;
    }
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
    if (_read.hasMatch(text) || DocumentTask.infer(text) != null) {
      return research;
    }
    if (_collaboration.hasMatch(text)) return collaboration;
    if (_write.hasMatch(text)) return writing;
    return general;
  }

  RoutePurpose get route => switch (this) {
    research => RoutePurpose.reading,
    engineering => RoutePurpose.project,
    collaboration => RoutePurpose.collaboration,
    sales => RoutePurpose.sales,
    tools => RoutePurpose.tools,
    _ => RoutePurpose.chat,
  };

  // An unclassified chat retains the ordinary length and reasoning heuristic.
  TextTask? get modelTask => switch (this) {
    engineering => TextTask.coding,
    research || collaboration || writing => TextTask.reasoning,
    general => null,
    sales || tools || recurring => TextTask.simple,
  };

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
  remember,
}

typedef TaskSelection = ({
  TaskDestinationChoice destination,
  TaskIntent intent,
});

/// Suggestions consume only the draft. An explicit planning action can
/// start a local model. It never grants tool access or delegates a job.
enum TaskEntry {
  records('查项目', null),
  assistant('让助手规划', null),
  reviewSales('核对差额', null),
  recall('查看记忆', TaskDestinationChoice.recall),
  workspaceSearch('查文件', null),
  terminal('终端处理', null),
  browser('浏览网页', null),
  search('搜索网页', null),
  plugin('打开工具', null),
  project('检查工程', TaskDestinationChoice.project),
  sales('分析销售', TaskDestinationChoice.sales),
  reader('查阅资料', TaskDestinationChoice.reader),
  documents('处理文档', TaskDestinationChoice.reader),
  memory('核对记忆', TaskDestinationChoice.remember),
  plan('查看计划', null);

  const TaskEntry(this.label, this.destination);
  final String label;
  final TaskDestinationChoice? destination;

  static final _prefix = RegExp(
    r'^(?:请(?:你)?\s*|麻烦(?:你)?\s*|帮我\s*|给我\s*|please\s+){0,3}',
    caseSensitive: false,
  );
  static final _question = RegExp(
    r'[?？]|^(?:如何|怎么|为什么|解释|举例|假如|如果|比如|能否|可以|是否|什么|不要|先别|不用|只需|只回答)|(?:怎么做|是什么|可以吗|吗)[。！! ]*$',
  );
  static final _records = RegExp(
    r'^(?:统计|查看|列出|找出|查找|回顾|查一下)(?:一下)?(?:当前|本|这个|我的)?项目(?:里|中|内)?(?:的)?(?:有多少|有几|有几条|有几份)?(?:会话|问答|已完成的任务|交付|定稿|成果|历史回答|已保存的报告)',
  );
  static final _discussion = RegExp(
    r'^(?:请问|想了解|讨论|先讨论|介绍|能不能|可不可以|举个例子)|(?:先别|不要|不用|暂不|禁止)(?:实际|真的|直接)?(?:执行|运行|操作|动手|调用|查找|联网|搜索|修改)|(?:只|仅)(?:是)?(?:讨论|解释|说说|给建议|给思路)|\b(?:how (?:can|do|would)|what (?:is|are)|can you explain|do not execute)\b',
    caseSensitive: false,
  );
  static final _action = RegExp(
    r'^(?:调用|打开|查阅|调研|检索|搜索|搜集|研究|对比|比较|核对|对照|整理|汇总|分析|按.{1,12}(?:统计|汇总|分析)|统计|计算|归类|分类|去重|批量|重命名|生成|制作|新建|创建|编辑|修改|重写|检查|诊断|修复|修好|跑测试|运行测试|排查|修正|撰写|用.{1,16}(?:生成|整理|分析)|(?:research|compare|analyze|fix|debug|summarize|create|edit|check)\b)',
    caseSensitive: false,
  );

  static TaskEntry? suggest(String text, {TaskIntent? selected}) {
    final request = text.trim().replaceFirst(_prefix, '');
    if (request.isEmpty ||
        _question.hasMatch(request) ||
        (_discussion.hasMatch(request) &&
            !RegExp(r'^解释(?:上次|本会话|最近)?(?:销售报告|销售月报|月报)').hasMatch(request)) ||
        ModelNeed.requiresLocal(text)) {
      return null;
    }
    final intent = selected ?? TaskIntent.infer(text);
    if (selected == null) {
      if (intent != TaskIntent.recurring &&
          !TaskIntent.suggestsCollaboration(text) &&
          RegExp(
            r'^(?:规划并执行|自主完成|自动完成|分步骤完成|完成以下任务|制定计划并执行|用项目助手)(?:[：:，, ]|.{3,})',
          ).hasMatch(request)) {
        return assistant;
      }
      if (intent == TaskIntent.engineering && requestsCodexRepair(text)) {
        return project;
      }
      if (RegExp(
        r'^(?:查看|核对|对比|回顾|分析|解释)(?:本会话|上次|上两版|原来|之前|最近)?(?:的)?(?:销售报告|销售月报|月报)(?:的)?(?:修订|版本|差额|变化|净额变化|差异)[。！! ]*$',
      ).hasMatch(request)) {
        return reviewSales;
      }
      if (RegExp(r'^(?:查找|查看|查阅|回顾|核对|引用)(?:当前|本|我的|已确认的|之前的|上次的)?(?:项目)?记忆')
          .hasMatch(request)) {
        return recall;
      }
      if (RegExp(r'^(?:在)?(?:项目|工作区)(?:文件)?(?:中|里)?(?:查找|搜索|检索)\s*[^\n]+$')
              .hasMatch(request) &&
          utf8.encode(request).length <= 144) {
        return workspaceSearch;
      }
    }
    if (selected == null &&
        request.startsWith('记住') &&
        MemoryFact.suggest(text).isNotEmpty) {
      return memory;
    }
    if (selected == null &&
        TaskIntent.suggestsCollaboration(text) &&
        (_action.hasMatch(request) || intent == TaskIntent.collaboration)) {
      return plan;
    }
    if (intent == TaskIntent.recurring &&
        RegExp(r'提醒|定时|自动|每.{1,8}(?:汇总|整理|生成)').hasMatch(request)) {
      return plan;
    }
    if (selected == null &&
        _records.hasMatch(request) &&
        !TaskIntent._codeAction.hasMatch(request) &&
        !TaskIntent._sales.hasMatch(request)) {
      return records;
    }
    if (selected == null) {
      if (intent != TaskIntent.recurring &&
          !TaskIntent.suggestsCollaboration(text) &&
          RegExp(
            r'^(?:规划并执行|自主完成|自动完成|分步骤完成|完成以下任务|制定计划并执行|用项目助手)(?:[：:，, ]|.{3,})',
          ).hasMatch(request)) {
        return assistant;
      }
      if (intent == TaskIntent.engineering && requestsCodexRepair(text)) {
        return project;
      }
      if (RegExp(r'^(?:打开|使用|用|调用|运行)(?:本机)?终端(?:文本|统计|处理|过滤|排序|去重|\s|$)')
          .hasMatch(request)) {
        return terminal;
      }
      if (RegExp(
        r'^(?:调用|使用|打开|用)(?:已配置的|本机)?\s*MCP(?:工具|插件|\s|$)',
        caseSensitive: false,
      ).hasMatch(request)) {
        return plugin;
      }
      if (RegExp(
        r'^(?:打开|访问|浏览|查阅)\s*https://',
        caseSensitive: false,
      ).hasMatch(request)) {
        return browser;
      }
      if (intent == TaskIntent.research &&
          RegExp(r'^(?:联网)?(?:搜索|搜一下|检索)[^:/\\\r\n]+$').hasMatch(request) &&
          !RegExp('项目|会话|文件|本机|工作区|生成|报告|文档对比').hasMatch(request) &&
          utf8.encode(request).length <= 144) {
        return search;
      }
    }
    if (!_action.hasMatch(request)) return null;
    return switch (intent) {
      TaskIntent.sales => sales,
      TaskIntent.research =>
        DocumentTask.infer(text) == null ? reader : documents,
      TaskIntent.engineering
          when RegExp(
            r'工程|项目|仓库|测试|编译|报错|故障|\b(?:repo|project|tests?|build|compile)\b',
            caseSensitive: false,
          ).hasMatch(request) =>
        project,
      TaskIntent.collaboration || TaskIntent.tools => plan,
      _ => null,
    };
  }

  /// Do not skip the full preview for duplicate work, unavailable
  /// capabilities, ambiguous requests or a handoff that would drop text.
  TaskSelection? resolve(TaskPlan plan) {
    final target = destination;
    final a = plan.available;
    if (target == null ||
        a.linked ||
        a.missionLinked ||
        a.serviceLinked ||
        !plan.permits(target) ||
        target == TaskDestinationChoice.reader && plan.size > 600 ||
        target == TaskDestinationChoice.remember && !a.canRecall) {
      return null;
    }
    return (destination: target, intent: plan.intent);
  }
}

/// Snapshot of routing inputs only. No permission tokens, file handles or
/// device credentials may be retained by the planner.
class TaskAvailability {
  const TaskAvailability({
    this.occupied = false,
    this.linked = false,
    this.serviceLinked = false,
    this.missionLinked = false,
    this.delegated = false,
    this.canUseProject = false,
    this.canUseService = false,
    this.canAnalyzeSales = false,
    this.canRecall = false,
    this.canRecord = false,
    this.localFiles = false,
    this.localModel = false,
    this.readingModel = ReadingModel.none,
    this.mission,
  });
  final bool occupied,
      linked,
      serviceLinked,
      missionLinked,
      delegated,
      canUseProject,
      canUseService,
      canAnalyzeSales,
      canRecall,
      canRecord,
      localFiles,
      localModel;
  final ReadingModel readingModel;
  final MissionPlan? mission;
}

/// Used at preview and rebuilt against the live editor immediately before
/// handoff. Authoritative approval and receipts remain in each Rust host.
class TaskPlan {
  TaskPlan(this.text, this.intent, this.available);
  final String text;
  final TaskIntent intent;
  final TaskAvailability available;
  late final int size = utf8.encode(text).length;
  late final documentTask = intent == TaskIntent.research
      ? DocumentTask.infer(text)
      : null;
  late final offers = switch (intent) {
    TaskIntent.engineering => TaskTools.engineering(available.canUseProject),
    TaskIntent.research =>
      documentTask?.offers(available.localFiles) ??
          TaskTools.reading(available.localFiles, available.readingModel),
    TaskIntent.sales => TaskTools.sales(
      available.canAnalyzeSales,
      SalesBrief.fromText(text).previewOnly,
    ),
    _ => const <ToolOffer>[],
  };
  bool offered(PersonalTool tool) =>
      offers.any((o) => o.tool == tool && o.available);
  late final suggestions = MemoryFact.suggest(text);
  bool get reader =>
      intent == TaskIntent.research &&
      (documentTask == null || available.localFiles);
  bool get sales => offered(PersonalTool.tables);
  bool get project => offered(PersonalTool.project);
  bool get tools => intent == TaskIntent.tools;
  late final flow =
      intent != TaskIntent.recurring &&
          (intent == TaskIntent.infer(text) || tools)
      ? ToolFlowIntent.suggest(text)
      : null;
  List<String> get steps =>
      documentTask?.steps ??
      (reader
          ? [
              '手动搜索或添加公开网址，每页单独确认。',
              '从已确认的快照匹配原文，复核段落与出处。',
              if (offered(PersonalTool.report)) '核对引用后另存报告，回到原会话查看交付。',
            ]
          : project
          ? const [
              '配对原工程助手，核对获准目录和测试范围。',
              '在隔离副本运行原测试，定位失败文件，能匹配时准备补丁。',
              '按选择复测候选并展示差异，原件写入需另行批准。',
            ]
          : tools
          ? const ['选择工具，核对服务来源和权限。', '手动填写参数，预览后单独批准本次调用。', '查看返回结果或只读核对调用记录。']
          : sales
          ? [
              '选择销售文件或目录，核对识别出的字段。',
              '计算净销售额、月度趋势和分组排名，并核对总额。',
              if (offered(PersonalTool.office)) '预览后选择保存位置，导出 Excel 和 Word。',
            ]
          : intent.outline);

  bool permits(TaskDestinationChoice choice) {
    if (text.trim().isEmpty) return false;
    final a = available;
    return switch (choice) {
      TaskDestinationChoice.text => !a.linked && !a.occupied && size <= 600,
      TaskDestinationChoice.linked => a.linked,
      TaskDestinationChoice.existing => !a.linked && a.occupied,
      TaskDestinationChoice.mission =>
        a.missionLinked || a.mission != null && !a.delegated,
      TaskDestinationChoice.delegate =>
        a.canUseService &&
            size <= 600 &&
            a.mission != null &&
            (!a.serviceLinked || a.delegated),
      TaskDestinationChoice.remember => a.canRecord && suggestions.isNotEmpty,
      TaskDestinationChoice.recall => a.canRecall && size <= 1200,
      TaskDestinationChoice.digest =>
        a.canUseService && intent == TaskIntent.recurring && size <= 600,
      TaskDestinationChoice.service =>
        a.canUseService &&
            !sales &&
            !tools &&
            documentTask == null &&
            intent != TaskIntent.recurring,
      TaskDestinationChoice.project => project,
      TaskDestinationChoice.reader => reader,
      TaskDestinationChoice.sales => sales,
      TaskDestinationChoice.tools => tools || flow != null,
      TaskDestinationChoice.flow => flow != null,
    };
  }
}
