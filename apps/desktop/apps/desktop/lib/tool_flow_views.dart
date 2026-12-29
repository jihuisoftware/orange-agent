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
            else if (restoringSummary && run != null) ...[
              Text(
                '已完成 ${run!.completed} 步 · ${flowLabel(run!.steps.last.name)}',
              ),
              SelectableText('原调用编号 ${run!.calls.last}'),
              const Text('关闭原窗口后临时内容已清除。请粘贴最后一步的原结果，保留空格和换行。只在本机核对，不会重跑插件。'),
              TextField(
                key: const ValueKey('flow-result-copy'),
                controller: material,
                enabled: !busy,
                minLines: 2,
                maxLines: 7,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: '最后一步的原结果'),
              ),
              FilledButton.tonal(
                key: const ValueKey('flow-verify-copy'),
                onPressed: busy ? null : verifyCopy,
                child: const Text('仅核对原结果'),
              ),
            ] else ...[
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
    final revision = adjusting;
    final freeSlots = revision?.remainingPlugins ?? PersonalTool.plugin.limit;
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
    if (unresolved.isNotEmpty) {
      for (final issue in unresolved) {
        yield Text(issue);
      }
      yield TextButton(
        key: const ValueKey('flow-confirm-subset'),
        onPressed: busy || steps.isEmpty || skillNeeded && skill == null
            ? null
            : () => change(() => unresolved = []),
        child: const Text('确认采用下方步骤，不执行缺失的工具'),
      );
    }
    if (revision != null) {
      yield const Divider();
      yield Text('已完成 $offset 步，最多还能调用 $freeSlots 次插件。每步都需重新批准。');
      if (revision.state == 'tool_error') {
        yield Text(
          '已排除失败步骤「${flowLabel(revision.steps[offset].name)}」，本次失败计入上限。',
        );
      }
      for (final b in revision.steps.skip(revision.calls.length)) {
        if (plugin(b) == null) yield Text('原版本不可用 · ${flowLabel(b.name)}');
      }
      yield Text(
        '原后续步骤 · ${revision.steps.skip(offset).map((s) => flowLabel(s.name)).join(" → ")}',
      );
      yield const Text('调整后');
    }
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
        trailing: i < offset || saved && revision == null
            ? null
            : IconButton(
                tooltip: '移除步骤',
                icon: const Icon(Icons.remove_circle_outline),
                onPressed: busy ? null : () => change(() => steps.removeAt(i)),
              ),
      );
    }
    if ((!saved || revision != null) && steps.length - offset < freeSlots) {
      yield Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final p in catalog)
            if (!steps.contains(flowBinding(p)) &&
                !(revision?.spentNames.contains(p.tool.name) ?? false))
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
    if (revision != null) {
      yield FilledButton(
        key: const ValueKey('flow-save-adjustment'),
        onPressed:
            busy ||
                steps.length <= offset ||
                (steps.length == revision.steps.length &&
                    steps.indexed.every((p) => p.$2 == revision.steps[p.$1]))
            ? null
            : () => commitAdjustment(revision),
        child: const Text('保存调整，不执行'),
      );
      return;
    }
    yield Text(
      '本次最多调用 ${steps.length - offset} 次插件${skill == null ? "" : "，另有 1 次本机模板处理"}。',
    );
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
      onPressed:
          busy ||
              unresolved.isNotEmpty ||
              steps.isEmpty ||
              skillNeeded && skill == null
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
    if (run case final row?) {
      yield Text('已用 ${row.usedCalls} / ${row.callLimit} 次调用，已勾选 $approved 步。');
    }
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
      if (const bool.fromEnvironment('ORANGE_CODEX_PREVIEW')) {
        yield SwitchListTile(
          value: codex,
          onChanged: busy ? null : (v) => change(() => codex = v),
          title: const Text('仅此次摘要使用 Codex'),
          subtitle: const Text('默认 Orange。仅处理最后一项结果，不授予工具权限。'),
        );
      }
      yield FilledButton(
        onPressed: busy ? null : summarize,
        child: Text('批准 ${codex ? "Codex" : "Orange"} 本机摘要一次'),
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
      initiallyExpanded: widget.focus == row.id || stoppedId == row.id,
      title: Text(text),
      subtitle: Text(
        '${flowState(row)} · ${row.completed}/$count · ${PersonalTask.tool(scope, "flow", row.id, row.state).label}',
      ),
      children: [
        SelectableText('工作流 ${row.id}'),
        Text(
          '已用 ${row.usedCalls} / ${row.callLimit} 次调用 · 调整 ${row.adjustments.length} 次',
        ),
        if (row.summaryEngine case final engine?)
          Text('摘要引擎 · ${engine.startsWith("codex.") ? "Codex" : "Orange"}'),
        for (final edit in row.adjustments) ...[
          Text(
            '保留前 ${edit.completed} 步，替换了 ${edit.previous.map((p) => flowLabel(p.name)).join(" → ")}',
          ),
          if (edit.failedCall case final failed?)
            SelectableText('失败回执 · $failed'),
        ],
        for (final (i, call) in row.calls.indexed)
          SelectableText(
            '${i + 1}. ${i < row.completed ? "已完成" : flowState(row)} · $call',
          ),
        if (row.canRevise)
          OutlinedButton(
            key: ValueKey('flow-adjust-${row.id}'),
            onPressed: locked ? null : () => adjust(row),
            child: Text(row.state == 'tool_error' ? '跳过失败项，核对后续步骤' : '调整未派发步骤'),
          ),
        if (row.needsSummary) ...[
          const Text('工作流仅保存校验值，临时结果已清除。没有保留原文时可结束后续步骤。'),
          OutlinedButton(
            key: ValueKey('flow-restore-summary-${row.id}'),
            onPressed: locked ? null : () => restore(row, resume: true),
            child: const Text('提供原结果，继续本机摘要'),
          ),
        ],
        if (row.state == 'ready' ||
            row.state == 'tool_error' && row.remainingPlugins > 0)
          Wrap(
            children: [
              if (row.state == 'ready' && row.completed < row.steps.length)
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
