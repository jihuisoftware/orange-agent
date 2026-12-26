// A revision is a change to an existing personal goal. The host recomputes
// the affected graph and all accounting before it accepts a reviewed change.
import 'dart:convert';

import 'package:flutter/material.dart';

import 'mission_driver.dart' show missionMessage;
import 'mission_editor.dart' show roles;
import 'src/rust/api/collaboration.dart';

class MissionRevision extends StatefulWidget {
  const MissionRevision({
    super.key,
    required this.handle,
    required this.source,
    required this.locked,
    required this.current,
    required this.commit,
  });
  final String handle;
  final Mission source;
  final bool locked;
  final bool Function() current;
  final ValueChanged<Future<Mission> Function()> commit;

  @override
  State<MissionRevision> createState() => _Revision();
}

class _Revision extends State<MissionRevision> with WidgetsBindingObserver {
  final editor = TextEditingController();
  Mission? proposed, prior;
  int? selection;
  int epoch = 0;
  bool reading = false, confirmRestore = false;
  String? notice;
  bool get live => mounted && widget.current();
  bool get locked => widget.locked || reading;
  Mission get source => widget.source;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    editor.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && state != AppLifecycleState.resumed) setState(clear);
  }

  void clear() {
    ++epoch;
    editing(null);
    prior = null;
    reading = false;
    confirmRestore = false;
  }

  void editing(int? index) {
    selection = index;
    editor.text = index == null
        ? ''
        : source.plan.assignments[index].instruction;
    proposed = null;
    notice = null;
    confirmRestore = false;
  }

  Future<void> inspect({bool previous = false}) async {
    if (!live || locked) return;
    final slot = selection == null
        ? null
        : source.plan.assignments[selection!].slot;
    if (!previous && slot == null) return;
    final n = ++epoch;
    final instruction = editor.text.trim();
    setState(() {
      reading = true;
      notice = null;
      confirmRestore = false;
      proposed = null;
    });
    try {
      final result = previous
          ? await readMissionBaseline(
              handle: widget.handle,
              id: source.id,
              revision: source.revision,
            )
          : await reviseMissionBranch(
              handle: widget.handle,
              id: source.id,
              revision: source.revision,
              slot: slot!,
              instruction: instruction,
            );
      if (!live || epoch != n) return;
      if (result.id != source.id ||
          result.modelId != source.modelId ||
          result.plan.budget != source.plan.budget ||
          result.plan.engine != source.plan.engine ||
          result.expiresUnix != source.expiresUnix ||
          result.startUnix != source.startUnix) {
        throw const FormatException();
      }
      if (previous) {
        if (result.state != 'review' ||
            result.revision != source.baseline?.revision) {
          throw const FormatException();
        }
        setState(() => prior = result);
      } else {
        if (result.state != 'paused' ||
            result.baseline?.revision != source.revision ||
            result.revision != source.revision ||
            result.spent != source.spent ||
            result.baseline?.slot != slot ||
            result.approval == source.approval ||
            result.plan.assignments.length != source.plan.assignments.length ||
            result.plan.assignments[selection!].instruction != instruction ||
            editor.text.trim() != instruction) {
          throw const FormatException();
        }
        setState(() => proposed = result);
      }
    } catch (e) {
      if (live && epoch == n) setState(() => notice = missionMessage(e));
    } finally {
      if (mounted && epoch == n) setState(() => reading = false);
    }
  }

  void approve(Mission plan) {
    if (!live || locked || proposed != plan || selection == null) return;
    final step = plan.plan.assignments[selection!];
    if (editor.text.trim() != step.instruction ||
        source.revision != plan.revision) {
      return;
    }
    widget.commit(
      () => reviseMissionBranch(
        handle: widget.handle,
        id: source.id,
        revision: source.revision,
        slot: step.slot,
        instruction: step.instruction,
        approval: plan.approval,
      ),
    );
  }

  Widget impact(Mission plan) {
    final redo = <AgentAssignment>[], kept = <String>[];
    for (final (index, step) in plan.plan.assignments.indexed) {
      if (plan.progress[index].state == 'passed') {
        kept.add(step.slot);
      } else {
        redo.add(step);
      }
    }
    final reserved = redo.fold<int>(0, (sum, a) => sum + a.limit);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('重做 ${redo.length} 步 · ${redo.map((a) => a.slot).join("、")}'),
        if (kept.isNotEmpty) Text('保留 ${kept.join("、")} 的原结果'),
        Text(
          '每步各执行一次最多用 $reserved tokens。当前余量 ${plan.plan.budget - plan.spent}，纠正也计入原预算。',
        ),
        const Text('保存后保持暂停。保留最近一个旧版本供对照，不会把旧版答案自动带入新指令。'),
        if (source.baseline != null) const Text('保存将替换上一次保留的旧版。'),
        Text(
          plan.modelId.startsWith('owned-9b:')
              ? '继续后每一步仍需单独批准发送给原设备。'
              : plan.plan.automatic
              ? '点「继续目标」后，按原规则自动调度。'
              : '点「继续目标」后可手动执行下一步。',
        ),
        FilledButton(
          key: const ValueKey('mission-revise-approve'),
          onPressed: locked ? null : () => approve(plan),
          child: const Text('批准修订并保持暂停'),
        ),
      ],
    );
  }

  Widget comparison(Mission old) {
    final liveBySlot = {
      for (final (i, a) in source.plan.assignments.indexed)
        a.slot: source.progress[i],
    };
    final canRestore = const {
      'paused',
      'failed',
      'review',
    }.contains(source.state);
    final sameGraph =
        old.plan.assignments.length == source.plan.assignments.length &&
        old.plan.assignments.indexed.every(
          (item) => source.plan.assignments[item.$1].slot == item.$2.slot,
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('修订起点 · ${source.baseline!.slot}'),
        for (final (i, a) in old.plan.assignments.indexed)
          if (liveBySlot[a.slot]?.request != old.progress[i].request ||
              liveBySlot[a.slot]?.state != 'passed' ||
              a.slot == source.baseline!.slot)
            ExpansionTile(
              title: Text('原步骤 ${a.slot} · ${roles[a.role]}'),
              expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(a.instruction),
                SelectableText(old.progress[i].output!),
                if (liveBySlot[a.slot]?.output case final text?) ...[
                  const Divider(),
                  const Text('当前结果'),
                  SelectableText(text),
                ],
              ],
            ),
        if (canRestore && !sameGraph)
          const Text('修订后新增了复核步骤，只能对照原文，以免丢失额外调用的用量。'),
        if (canRestore && sameGraph) ...[
          if (confirmRestore)
            const Text('将放弃当前修订，恢复旧版指令和结果，回到待验收。累计用量、调用次数和截止时间不变。'),
          TextButton(
            key: const ValueKey('mission-restore-review'),
            onPressed: locked
                ? null
                : () {
                    if (!live ||
                        prior != old ||
                        old.revision != source.baseline?.revision) {
                      return;
                    }
                    if (!confirmRestore) {
                      setState(() => confirmRestore = true);
                      return;
                    }
                    widget.commit(
                      () => restoreMissionReview(
                        handle: widget.handle,
                        id: source.id,
                        revision: source.revision,
                        baselineDigest: source.baseline!.digest,
                      ),
                    );
                  },
            child: Text(confirmRestore ? '确认放弃修订并恢复上一版' : '恢复上一版'),
          ),
        ],
        TextButton(
          onPressed: locked ? null : () => setState(clear),
          child: const Text('关闭对照'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final steps = source.plan.assignments;
    final index = selection;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (reading) const LinearProgressIndicator(),
        if (notice != null) Text(notice!),
        if (prior case final old?)
          comparison(old)
        else if (index == null)
          Wrap(
            spacing: 8,
            children: [
              if (source.state == 'review')
                OutlinedButton.icon(
                  key: const ValueKey('mission-revise'),
                  onPressed: locked
                      ? null
                      : () => setState(() => editing(steps.length - 1)),
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('修订部分步骤'),
                ),
              if (source.baseline != null)
                OutlinedButton(
                  key: const ValueKey('mission-prior-review'),
                  onPressed: locked ? null : () => inspect(previous: true),
                  child: const Text('对照上一版'),
                ),
            ],
          )
        else ...[
          const Text('只改选中步骤的指令。依赖它的后续步骤将重新执行。'),
          DropdownButton<int>(
            key: const ValueKey('mission-revise-slot'),
            isExpanded: true,
            value: index,
            items: [
              for (final (i, a) in steps.indexed)
                DropdownMenuItem(
                  value: i,
                  child: Text(
                    '${i + 1}. ${roles[a.role]} · ${a.slot}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: locked ? null : (i) => setState(() => editing(i)),
          ),
          SelectableText(source.progress[index].output!),
          TextField(
            controller: editor,
            key: const ValueKey('mission-revise-instruction'),
            enabled: !locked,
            minLines: 2,
            maxLines: 5,
            decoration: InputDecoration(
              labelText: '修订后的完整指令',
              counterText: '${utf8.encode(editor.text.trim()).length} / 600 字节',
            ),
            onChanged: (_) => setState(() {
              proposed = null;
              notice = null;
            }),
          ),
          if (steps[index].requiredText.isNotEmpty)
            Text('仍需包含「${steps[index].requiredText}」'),
          if (steps[index].forbiddenText.isNotEmpty)
            Text('仍需排除「${steps[index].forbiddenText}」'),
          if (steps[index].quoteInput case final q?) Text('仍需保留 $q 的原文'),
          if (proposed case final plan?)
            impact(plan)
          else
            OutlinedButton(
              key: const ValueKey('mission-revise-preview'),
              onPressed:
                  locked ||
                      editor.text.trim().isEmpty ||
                      utf8.encode(editor.text.trim()).length > 600 ||
                      editor.text.trim() == steps[index].instruction.trim()
                  ? null
                  : () => inspect(),
              child: const Text('预览影响范围和预算'),
            ),
          TextButton(
            onPressed: locked ? null : () => setState(clear),
            child: const Text('放弃本次修改'),
          ),
        ],
      ],
    );
  }
}
