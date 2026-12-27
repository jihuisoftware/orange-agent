part of 'guided_goal.dart';

extension _GuideView on _GuideState {
  Widget view(BuildContext context) => AlertDialog(
    title: const Text('逐步执行'),
    scrollable: true,
    content: SizedBox(
      width: 650,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (closed)
            const Text('任务版本或权限需要重新核对，临时预览已清除。')
          else ...[
            Text('目标 ${PersonalTask.goalLabel(g.id)}'),
            SelectableText(g.objective),
            if (g.criterion.isNotEmpty) Text('定稿须包含「${g.criterion}」'),
            if (g.delivery case final d?)
              Text(
                goalRulesSummary(d.rules, guidedDevice: g.guide?.peer != null),
              ),
            const Divider(),
            if (busy) const LinearProgressIndicator(),
            if (notice != null)
              Text(notice!, key: const ValueKey('guide-notice')),
            if (g.guide case final info?) ...progress(info) else ...setup(),
          ],
        ],
      ),
    ),
    actions: [
      if (!closed && offer != null && !busy)
        TextButton(
          onPressed: () => edit(clearOffer),
          child: const Text('返回调整'),
        ),
      TextButton(
        key: const ValueKey('guide-close'),
        onPressed: () {
          if (!closed) clear();
          Navigator.pop(context);
        },
        child: Text(
          busy
              ? '停止等待并关闭'
              : finished
              ? '返回验收'
              : '关闭',
        ),
      ),
    ],
  );

  Iterable<Widget> setup() sync* {
    int count = 0;
    try {
      count = TextGoal.parse(tail.text, maximum: 12).length;
    } on FormatException {
      /* Inline validation below. */
    }
    final automatic = g.delivery?.rules.repairOnce == true;
    final cap = _maximum(count, automatic || offerRepair);
    yield TextField(
      key: const ValueKey('guide-plan'),
      controller: tail,
      minLines: 3,
      maxLines: 10,
      enabled: !busy,
      onChanged: (_) => edit(() {}),
      decoration: const InputDecoration(labelText: '计划 · 每行一步，最多 12 步'),
    );
    if (count == 0) yield const Text('每步最多 420 字节，步骤不能重复。');
    yield const SizedBox(height: 10);
    yield Wrap(
      spacing: 8,
      children: [
        ChoiceChip(
          label: const Text('本机模型'),
          selected: peer == null,
          onSelected: busy
              ? null
              : (_) => edit(() {
                  peer = null;
                  offerRepair = false;
                }),
        ),
        if (!automatic && devices == null)
          TextButton(
            key: const ValueKey('guide-devices'),
            onPressed: busy ? null : () => run(listDevices),
            child: const Text('查看自有 9B 设备'),
          ),
        for (final device in devices ?? const <OwnedDevice>[])
          ChoiceChip(
            key: ValueKey('guide-peer-${device.peer}'),
            label: Text('Qwen3.5 9B · ${device.endpoint}'),
            selected: peer == device.peer,
            onSelected: busy
                ? null
                : (_) => edit(() {
                    peer = device.peer;
                    offerRepair = false;
                  }),
          ),
      ],
    );
    if (automatic) yield const Text('本机纠正权限仅适用于本机。使用设备前请先在定稿检查中关闭。');
    if (peer != null && g.delivery != null) {
      yield CheckboxListTile(
        key: const ValueKey('guide-opt-repair'),
        contentPadding: EdgeInsets.zero,
        title: const Text('定稿未通过时提供一次设备纠正预览'),
        subtitle: const Text('核对原稿摘录与失败原因后，仍需单独批准发送。'),
        value: offerRepair,
        onChanged: busy ? null : (v) => edit(() => offerRepair = v == true),
      );
    }
    if (count > 0) {
      yield Text(
        [
          '最多 $count 步',
          if (count > 1) '可另请模型重排一次',
          if (automatic || offerRepair) '可纠正一次',
          '合计不超过 $cap 次调用、${cap * 256} 个输出 tokens',
        ].join(' · '),
      );
    }
    yield const Text('每次均需核对后批准。只引用这个目标已保存的结果，不读取文件、记忆或其他会话。执行位置保存后固定。');
    if (peer != null) {
      yield const Text('不计费。批准后设备收到预览全文，回答保存到本机目标。删除本机目标不会清除设备上的任务。');
    }
    yield FilledButton(
      key: const ValueKey('guide-freeze'),
      onPressed: busy || count == 0 ? null : () => run(start),
      child: const Text('保存逐步计划，不执行'),
    );
  }

  Iterable<Widget> progress(GoalGuide info) sync* {
    yield guideProgress(g);
    if (info.peer != null) yield SelectableText('设备配对编号 ${info.peer}');
    if (info.attempts.isNotEmpty || info.amendments.isNotEmpty) {
      yield ExpansionTile(
        title: const Text('调用记录与摘录来源'),
        children: [
          for (final attempt in info.attempts)
            ExpansionTile(
              title: Text(
                '${_kind(attempt.kind, attempt.step)} · ${_status(attempt.state)}',
              ),
              subtitle: Text('${attempt.spans.length} 段原文 · 上限 256 tokens'),
              children: [
                SelectableText('${attempt.task}\n输入校验值 ${attempt.inputDigest}'),
                for (final span in attempt.spans) excerpt(span),
              ],
            ),
          for (final (i, change) in info.amendments.indexed)
            ExpansionTile(
              title: Text('第 ${i + 1} 次调整 · 已保留 ${change.completed} 步'),
              children: [
                SelectableText('被替换的后续步骤\n${change.replaced.join("\n")}'),
              ],
            ),
        ],
      );
    }
    if (g.pending != null) {
      yield SelectableText('本次结果未确认，请核对原请求。\n${g.pending}');
      yield OutlinedButton(
        key: const ValueKey('guide-check'),
        onPressed: busy ? null : () => run(readOriginal),
        child: Text(info.peer == null ? '核对本机记录' : '查询设备原任务'),
      );
      return;
    }
    if (offer case final shown?) {
      final target = shown.deviceReview;
      yield const Divider();
      yield Text(
        '${_kind(shown.kind, nextStep)} · ${utf8.encode(shown.question).length} 字节 · 最多输出 256 tokens',
      );
      yield Text(
        target == null
            ? '本机 · ${model!.displayName}'
            : '自有 9B · ${target.endpoint} · ${target.pathLabel}\n设备将收到下方全文，回答保存到本机目标。',
      );
      yield SelectableText(shown.question, key: const ValueKey('guide-prompt'));
      if (shown.spans.isNotEmpty) {
        yield ExpansionTile(
          title: Text('核对 ${shown.spans.length} 段原文'),
          children: [for (final s in shown.spans) excerpt(s)],
        );
      }
      yield FilledButton(
        key: const ValueKey('guide-approve'),
        onPressed: busy ? null : () => run(send),
        child: Text(target == null ? '仅批准本次本机调用' : '仅发送这一次'),
      );
      return;
    }
    if (busy) {
      yield const Text('正在核对本机记录或等待已批准的请求…');
      return;
    }
    for (final (i, output) in g.outputs.indexed) {
      yield ExpansionTile(
        key: ValueKey('guide-output-$i'),
        title: Text('${i + 1}. ${g.steps[i]}'),
        initiallyExpanded: i == g.outputs.length - 1,
        children: [SelectableText(output)],
      );
    }
    if (g.delivery?.original case final first?) {
      yield ExpansionTile(
        title: const Text('未通过检查的第一版'),
        children: [
          Text(
            g.delivery!.originalIssues
                .map((v) => goalIssueLabel(v, g.delivery!.rules))
                .join('、'),
          ),
          SelectableText(first),
        ],
      );
    }
    if (finished) {
      yield Text(
        g.delivery?.issues.isNotEmpty == true ||
                !g.outputs.last.contains(g.criterion)
            ? '定稿检查未通过，已停止。'
            : '步骤已完成，请返回验收。',
      );
      return;
    }
    final last = info.attempts.lastOrNull;
    if (last != null && last.state != 'completed') {
      yield Text('${_status(last.state)}。已停止，没有重发。');
      return;
    }
    if (!correcting && info.amendments.length < 8) {
      if (info.suggestion case final idea?) {
        yield ExpansionTile(
          title: const Text('重排建议 · 需要确认后才会更改计划'),
          key: const ValueKey('guide-suggestion'),
          initiallyExpanded: last?.kind == 'replan',
          children: [
            SelectableText(idea),
            OutlinedButton(
              onPressed: () => edit(() => tail.text = idea),
              child: const Text('带入下方编辑框'),
            ),
          ],
        );
      }
      yield TextField(
        key: const ValueKey('guide-tail'),
        controller: tail,
        minLines: 2,
        maxLines: 8,
        onChanged: (_) => edit(() {}),
        decoration: InputDecoration(
          labelText:
              '剩余步骤 · 最多 ${info.maximumSteps - g.outputs.length} 步，已完成的步骤保留',
        ),
      );
      if (editing) {
        yield Wrap(
          children: [
            FilledButton(
              key: const ValueKey('guide-revise'),
              onPressed: () => run(amend),
              child: const Text('确认替换剩余步骤'),
            ),
            TextButton(
              onPressed: () => edit(() => tail.text = savedTail),
              child: const Text('放弃修改'),
            ),
          ],
        );
        return;
      }
    } else {
      yield SelectableText(savedTail);
    }
    if (g.outputs.isNotEmpty || correcting) {
      yield const Text('系统优先选取与当前步骤相关的原文、数字和约束。需要保留的文字请从上方结果中复制。');
      yield TextField(
        key: const ValueKey('guide-pin'),
        controller: pin,
        minLines: 1,
        maxLines: 4,
        autocorrect: false,
        enableSuggestions: false,
        decoration: const InputDecoration(
          labelText: '本次指定保留的连续原文 · 可选，最多 384 字节',
        ),
      );
    }
    if (!correcting &&
        g.outputs.isNotEmpty &&
        info.suggestion == null &&
        info.amendments.length < 8) {
      yield OutlinedButton(
        key: const ValueKey('guide-replan'),
        onPressed: () => run(() => preview(true)),
        child: const Text('核对一次重排请求'),
      );
    }
    yield FilledButton(
      key: const ValueKey('guide-next'),
      onPressed: () => run(() => preview(false)),
      child: Text(correcting ? '预览唯一一次纠正' : '预览第 $nextStep 步'),
    );
  }

  String _status(String state) => switch (state) {
    'completed' => '已收到结果',
    'pending' => '待核对',
    'expired' => '结果过期',
    'deleted' => '设备结果已删除',
    'cancelled' => '设备任务已取消',
    _ => '任务失败',
  };

  Widget excerpt(GoalSpan span) => ListTile(
    title: Text(
      '${span.rejected ? "未通过的第一版" : "第 ${span.step} 步"} · 字节 [${span.start}, ${span.end})${span.pinned ? " · 已指定" : ""}',
    ),
    subtitle: SelectableText(guidedExcerpt(g, span)),
  );
}
