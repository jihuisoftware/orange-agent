part of 'extensions_panel.dart';

extension _FlowViews on _FlowState {
  Widget view(BuildContext context) => AlertDialog(
    title: const Text('本机工作流'),
    scrollable: true,
    content: SizedBox(
      width: 650,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (closed)
            const Text('资料和临时批准已清除。请重新打开并核对进度。')
          else ...[
            if (busy) const LinearProgressIndicator(),
            if (notice != null)
              Text(notice!, key: const ValueKey('flow-notice')),
            if (reviews.isNotEmpty)
              ...reviewWidgets()
            else if (answers.isNotEmpty)
              ...resultWidgets()
            else ...[
              if (widget.focus == null || runId != null) ...editor(),
              if (widget.focus == null || runId != null)
                const Divider(height: 30),
              Text(
                '${scope.sessionId == null ? "当前项目" : "当前会话"}的工作流 · ${history.length}',
              ),
              if (history.isEmpty && !busy)
                Text(widget.focus == null ? '还没有工作流。' : '原工作流已不可用，请重新核对。'),
              for (final row in history) historyRow(row),
            ],
          ],
        ],
      ),
    ),
    actions: [
      if (!closed &&
          !busy &&
          (runId != null || reviews.isNotEmpty || answers.isNotEmpty))
        TextButton(
          onPressed: () => change(reset),
          child: const Text('清除临时资料并返回列表'),
        ),
      TextButton(
        key: const ValueKey('flow-close'),
        onPressed: () {
          hide();
          Navigator.pop(context);
        },
        child: Text(busy ? '停止等待并关闭' : '关闭'),
      ),
    ],
  );

  Iterable<Widget> editor() sync* {
    final saved = runId != null;
    if (!saved) {
      yield TextField(
        key: const ValueKey('flow-description'),
        controller: request,
        autocorrect: false,
        enableSuggestions: false,
        enabled: !busy,
        decoration: const InputDecoration(
          labelText: '用一句话描述流程',
          hintText: '先统计字数，再检查 CSV 表头和空值',
        ),
      );
      yield Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: busy
              ? null
              : () => change(() {
                  final intent = ToolFlowIntent.suggest('工作流 ${request.text}');
                  if (intent != null) propose(intent);
                }),
          child: const Text('重新生成步骤并清空资料'),
        ),
      );
    }
    yield const Text('各插件按顺序读取同一份资料，前一步结果不会自动传给其他插件。仅在窗口打开时执行。');
    if (steps.isEmpty) {
      yield Text(
        catalog.isEmpty ? '请先在项目工具中安装并启用只读文本插件。' : '可根据描述生成步骤，或从下方手动选择。',
      );
    }
    for (final (i, b) in steps.indexed) {
      final p = plugin(b);
      yield ListTile(
        key: ValueKey('flow-step-$i'),
        contentPadding: EdgeInsets.zero,
        title: Text(
          '${i + 1}. ${flowLabel(b.name)}${i < offset ? " · 已执行" : ""}',
        ),
        subtitle: Text(
          '${p?.tool.server} · 127.0.0.1:${p?.tool.port} · ${b.name}',
        ),
        trailing: saved
            ? null
            : IconButton(
                tooltip: '移除步骤',
                icon: const Icon(Icons.remove_circle_outline),
                onPressed: busy ? null : () => change(() => steps.removeAt(i)),
              ),
      );
    }
    if (!saved && steps.length < 4) {
      yield Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final p in catalog)
            if (!steps.contains(flowBinding(p)))
              ActionChip(
                label: Text('+ ${flowLabel(p.tool.name)} · ${p.tool.port}'),
                onPressed: busy
                    ? null
                    : () => change(() => steps.add(flowBinding(p)!)),
              ),
        ],
      );
    }
    if (!saved && (skills.isNotEmpty || skillNeeded)) {
      yield const Divider();
      yield const Text('最后一步可用本机纯文本模板处理最后一个插件的输出。');
      if (skillNeeded && skills.isEmpty) {
        yield const Text('未找到已启用的纯文本模板。请先启用，或明确选择只运行插件。');
      }
      yield Wrap(
        spacing: 6,
        children: [
          ChoiceChip(
            label: const Text('只运行插件'),
            selected: !skillNeeded,
            onSelected: busy
                ? null
                : (_) => change(() {
                    skill = null;
                    skillNeeded = false;
                  }),
          ),
          for (final s in skills)
            ChoiceChip(
              label: Text('${s.displayName} · ${s.version}'),
              selected: skill == s,
              onSelected: busy
                  ? null
                  : (_) => change(() {
                      skill = s;
                      skillNeeded = true;
                    }),
            ),
        ],
      );
    }
    if (skill case final s?) yield skillDescription(s);
    yield TextField(
      key: const ValueKey('flow-material'),
      controller: material,
      minLines: 3,
      maxLines: 7,
      enabled: !busy,
      enableSuggestions: false,
      autocorrect: false,
      decoration: InputDecoration(
        labelText: saved ? '重新提供原资料' : '待处理资料',
        border: const OutlineInputBorder(),
      ),
    );
    yield const Text('仅保存步骤、输入摘要值和回执编号。恢复时需重新填写同一份资料。');
    yield FilledButton.tonal(
      key: const ValueKey('flow-preview'),
      onPressed: busy || steps.isEmpty || skillNeeded && skill == null
          ? null
          : preview,
      child: Text(saved ? '预览剩余步骤' : '保存工作流并预览'),
    );
  }

  Widget skillDescription(LocalSkillChoice s) => ExpansionTile(
    title: Text('${s.displayName} · 仅本机 · 一次，最多 256 个输出 token'),
    children: [
      SelectableText('${s.instruction}\n${s.digest} · 修订 ${s.revision}'),
    ],
  );

  Iterable<Widget> reviewWidgets() sync* {
    yield const Text('依次勾选本次允许的步骤。只执行勾选的部分，失败或结果未确认时停止。只读是插件声明，请核对来源和参数。');
    for (final (i, item) in reviews.indexed) {
      final t = item.plugin.tool;
      yield const Divider();
      yield Text(
        '${offset + i + 1}. ${flowLabel(t.name)} · ${t.server} ${t.version}',
      );
      yield SelectableText('127.0.0.1:${t.port} · ${t.name}\n${t.pin}');
      yield SelectableText(item.arguments, key: ValueKey('flow-arguments-$i'));
      yield CheckboxListTile(
        key: ValueKey('flow-approve-$i'),
        value: i < approved,
        onChanged: busy || i > approved
            ? null
            : (v) => change(() => approved = v == true ? i + 1 : i),
        title: Text('批准第 ${offset + i + 1} 步，仅此一次'),
      );
    }
    if (skill != null) yield const Text('本机模板在收到最后一个插件结果后另行批准。');
    yield FilledButton(
      key: const ValueKey('flow-run'),
      onPressed: busy || approved == 0 ? null : execute,
      child: Text('按顺序执行已批准的 $approved 步'),
    );
  }

  Iterable<Widget> resultWidgets() sync* {
    if (run case final current?) {
      yield SelectableText('${flowState(current)} · ${current.id}');
    }
    yield const Text('结果为插件返回的临时资料。失焦、关闭或超时会清除内容。');
    for (final (i, entry) in answers.indexed) {
      yield const Divider();
      yield Text('${offset + i + 1}. ${flowLabel(entry.$1.tool.name)}');
      yield SelectableText(entry.$2);
      yield SelectableText(entry.$3, key: ValueKey('flow-output-$i'));
    }
    if (skill case final s?
        when run?.completed == steps.length && run?.state == 'ready') {
      yield skillDescription(s);
      yield FilledButton(
        onPressed: busy ? null : summarize,
        child: const Text('仅批准本机模板处理最后一项结果'),
      );
    }
    if (summary != null) yield SelectableText(summary!);
  }

  Widget historyRow(ExtensionFlow row) {
    final count = row.steps.length + (row.skillDigest == null ? 0 : 1);
    final text = [
      for (final step in row.steps) flowLabel(step.name),
      if (row.skillDigest != null) '本机模板',
    ].join(' → ');
    return ExpansionTile(
      key: ValueKey('flow-history-${row.id}'),
      initiallyExpanded: widget.focus == row.id,
      title: Text(text),
      subtitle: Text(
        '${flowState(row)} · ${row.completed}/$count · ${PersonalTask.tool(scope, "flow", row.id, row.state).label}',
      ),
      children: [
        SelectableText('工作流 ${row.id}'),
        for (final (i, call) in row.calls.indexed)
          SelectableText(
            '${i + 1}. ${i < row.completed ? "已完成" : flowState(row)} · $call',
          ),
        if (row.state == 'ready')
          Wrap(
            children: [
              if (row.completed < row.steps.length)
                TextButton(
                  onPressed: busy ? null : () => restore(row, resume: true),
                  child: const Text('继续未派发的步骤'),
                ),
              TextButton(
                onPressed: busy ? null : () => cancel(row),
                child: const Text('结束后续步骤'),
              ),
            ],
          ),
        if (row.state == 'completed' && widget.focus == null)
          TextButton(
            onPressed: busy ? null : () => restore(row, resume: false),
            child: const Text('复用步骤，处理新资料'),
          ),
      ],
    );
  }
}
