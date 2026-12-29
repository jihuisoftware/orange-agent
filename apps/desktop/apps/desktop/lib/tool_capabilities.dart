/// Closed vocabulary for foreground actions. Only application code creates
/// these descriptions. They carry neither arguments nor execution grants.
enum ToolEffect {
  read('只读'),
  network('联网'),
  inference('推理'),
  write('写入'),
  sandbox('隔离执行');

  const ToolEffect(this.label);
  final String label;
}

enum PersonalTool {
  document(ToolEffect.read, '选定文件', 1, '份'),
  organize(ToolEffect.write, '分类并另存副本', 8, '份'),
  editCopy(ToolEffect.write, '新建 Word 或 PDF', 1, '份'),
  compare(ToolEffect.read, '对照本机文档', 2, '份'),
  workbook(ToolEffect.write, '汇总 CSV 并生成 Excel', 1, '份'),
  pages(ToolEffect.network, '阅读清单', 3, '页'),
  snapshots(ToolEffect.read, '本机网页快照', 6, '页'),
  askLocal(ToolEffect.inference, '本机选段问答', 4, '次'),
  askDevice(ToolEffect.inference, '自有设备 9B 选段问答', 1, '次'),
  report(ToolEffect.write, '另存引用报告', 1, '份'),
  tables(ToolEffect.read, '销售表格', 8, '张'),
  office(ToolEffect.write, 'Excel 和 Word', 1, '套'),
  plugin(ToolEffect.read, '只读 MCP 文本插件', 4, '次'),
  summary(ToolEffect.inference, '本机摘要', 1, '次'),
  project(ToolEffect.read, '配对工程', 1, '个'),
  diagnose(ToolEffect.sandbox, '最多 2 步，共用', 24, '次候选试验'),
  patch(ToolEffect.write, '批准选定补丁', 1, '批');

  const PersonalTool(this.effect, this.label, this.limit, this.unit);
  final ToolEffect effect;
  final String label, unit;
  final int limit;

  ToolOffer offer({String? missing, int? calls, String? detail}) =>
      ToolOffer._(this, missing, (calls ?? limit).clamp(0, limit), detail);
}

class ToolOffer {
  const ToolOffer._(this.tool, this.missing, this.count, this.detail);
  final PersonalTool tool;
  final String? missing, detail;
  final int count;

  bool get available => missing == null && count > 0;
  String get description {
    final name = '${tool.effect.label} · ${tool.label}';
    if (!available) return '$name · 暂不可用，${missing ?? "没有可用步骤"}';
    return '$name ≤ $count ${tool.unit}${detail == null ? "" : " · $detail"}';
  }
}

/// Narrow local document tasks do not need a model or a website.
enum DocumentTask {
  organize(PersonalTool.organize, '整理文件', [
    '选择最多 8 份文件，按内容摘要核对同格式重复项。',
    '核对分类、编号和跳过项，选定目录后另存，原件不变。',
  ]),
  compare(PersonalTool.compare, '对照文档', [
    '依次打开两份本机文件，选择基准稿和对照稿。',
    '核对提取文字的增减，勾选差异段落，检查同名指标和引用。',
    '确认后将报告保存为新文件。',
  ]),
  edit(PersonalTool.editCopy, '编写文档', [
    '新建文档，或打开一份文件并编辑文字副本。',
    '核对正文和标题，另存 Word 或 PDF。不会改变原件。',
  ]),
  workbook(PersonalTool.workbook, '汇总表格', [
    '选择一份 CSV，核对分组列和求和列。',
    '检查组数与合计，再确认导出带公式和图表的 Excel。',
  ]);

  const DocumentTask(this.tool, this.label, this.steps);
  final PersonalTool tool;
  final String label;
  final List<String> steps;

  static DocumentTask? infer(String text) {
    final s = text.toLowerCase();
    if (RegExp(
      r'https?://|网页|网站|调研|搜索|联网|检索|查阅|网络|查找资料|\b(?:online|web|research|search)\b',
    ).hasMatch(s)) {
      return null;
    }
    if (RegExp(r'(?:整理|分类|改名|去重|重命名).{0,12}文件|文件.{0,12}(?:整理|分类|改名|去重|重命名)')
        .hasMatch(s)) {
      return organize;
    }
    if (RegExp('csv').hasMatch(s) &&
        RegExp(r'图表|柱状|汇总|合计|分组|求和|计数|\b(chart|sum|group)\b').hasMatch(s)) {
      return workbook;
    }
    if (!RegExp(r'文档|文稿|文件|pdf|docx|word|pptx').hasMatch(s)) return null;
    if (RegExp(r'比较|差异|改动|对照|对比|\b(compare|diff)\b').hasMatch(s)) {
      return compare;
    }
    if (RegExp(r'创建|新建|编辑|改写|撰写|修改|另存|\b(create|edit|rewrite)\b').hasMatch(s)) {
      return edit;
    }
    return null;
  }

  List<ToolOffer> offers(bool files) {
    final missing = files ? null : '需 macOS';
    return [
      if (this == workbook || this == edit)
        PersonalTool.document.offer(
          missing: missing,
          detail: this == edit ? '可选' : 'CSV',
        ),
      tool.offer(missing: missing, detail: this == organize ? '原件不变' : null),
      if (this == compare)
        PersonalTool.report.offer(missing: missing, detail: '仅勾选的差异'),
    ];
  }
}

enum ReadingModel { none, local, device }

abstract final class TaskTools {
  static List<ToolOffer> reading(bool files, ReadingModel model) => [
    PersonalTool.document.offer(missing: files ? null : '需 macOS'),
    PersonalTool.pages.offer(detail: '逐页批准'),
    PersonalTool.snapshots.offer(detail: '本机提取原文，无需模型'),
    if (model == ReadingModel.device)
      PersonalTool.askDevice.offer(detail: '另行确认发送')
    else
      PersonalTool.askLocal.offer(
        missing: model == ReadingModel.local ? null : '请先选择本机模型或已配对的 9B',
        detail: '仅多步查证时，单次最多 256 token',
      ),
    PersonalTool.report.offer(
      missing: files ? null : '需 macOS',
      detail: '每次选定保存位置',
    ),
  ];

  static List<ToolOffer> sales(bool files, bool previewOnly) => [
    PersonalTool.tables.offer(
      missing: files ? null : '需 macOS',
      detail: '本机核对，不调用模型',
    ),
    PersonalTool.office.offer(
      missing: !files
          ? '需 macOS'
          : previewOnly
          ? '当前仅预览'
          : null,
      detail: '选定目录后整套保存',
    ),
  ];

  static List<ToolOffer> engineering(bool linked) {
    final missing = linked ? null : '请关联工程并使用简短的单行需求';
    return [
      PersonalTool.project.offer(missing: missing, detail: '需核对助手授权'),
      if (linked) ...[
        PersonalTool.diagnose.offer(detail: '最多追加 1 轮修订'),
        PersonalTool.patch.offer(detail: '原件另行批准'),
      ],
    ];
  }
}
