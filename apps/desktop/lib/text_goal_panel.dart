import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'text_goal.dart';

class TextGoalPanel extends StatefulWidget {
  const TextGoalPanel({super.key, required this.gateway});
  final ChatGateway gateway;
  @override
  State<TextGoalPanel> createState() => _TextGoalPanelState();
}

class _TextGoalPanelState extends State<TextGoalPanel>
    with WidgetsBindingObserver {
  final task = TextEditingController(),
      check = TextEditingController(),
      plan = TextEditingController();
  late final TextGoal goal = TextGoal(widget.gateway);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    goal.dispose();
    task.dispose();
    check.dispose();
    plan.dispose();
    super.dispose();
  }

  void clear() {
    task.clear();
    check.clear();
    plan.clear();
    goal.reset();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) clear();
  }

  Future<void> propose() async {
    await goal.plan(task.text, check.text);
    if (mounted && goal.phase == GoalPhase.review && goal.proposal.isNotEmpty) {
      plan.text = goal.proposal;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: goal,
    builder: (context, _) {
      final phase = goal.phase;
      final outputs = goal.outputs;
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('本机文本目标', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 6),
              const Text(
                '使用已启动的本机通用模型。仅生成文字，不会访问文件或网络。每一步使用上一步的输出。离开本页或切到后台会停止等待并清空记录。',
              ),
              const SizedBox(height: 16),
              if (phase == GoalPhase.draft) ...[
                TextField(
                  controller: task,
                  minLines: 2,
                  maxLines: 6,
                  decoration: const InputDecoration(
                    labelText: '希望完成什么？',
                    hintText: '例如，起草一封简短的活动邀请邮件',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: check,
                  decoration: const InputDecoration(
                    labelText: '最终文本必须包含的关键词（可选）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  children: [
                    FilledButton(onPressed: propose, child: const Text('生成计划')),
                    OutlinedButton(
                      onPressed: () =>
                          goal.plan(task.text, check.text, manual: true),
                      child: const Text('自己写步骤'),
                    ),
                  ],
                ),
              ] else ...[
                SelectableText(goal.objective),
                if (goal.requiredText.isNotEmpty)
                  Text('必须包含「${goal.requiredText}」'),
                const Divider(height: 24),
              ],
              if (phase == GoalPhase.review) ...[
                TextField(
                  controller: plan,
                  minLines: 4,
                  maxLines: 10,
                  decoration: const InputDecoration(
                    labelText: '核对计划，每行一步，最多 5 步',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: () => goal.run(plan.text),
                  child: const Text('批准并依次执行'),
                ),
              ],
              if (goal.steps.isNotEmpty) ...[
                Text('已完成 ${outputs.length} / ${goal.steps.length} 步'),
                const SizedBox(height: 10),
                for (final (i, title) in goal.steps.indexed) ...[
                  Text(
                    '${i + 1}. $title',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  if (i < outputs.length) SelectableText(outputs[i]),
                  const SizedBox(height: 14),
                ],
              ],
              if (goal.message != null) Text(goal.message!),
              if (goal.busy) ...[
                const LinearProgressIndicator(),
                TextButton(
                  onPressed: goal.pause,
                  child: Text(phase == GoalPhase.planning ? '停止生成计划' : '暂停执行'),
                ),
              ],
              if (phase == GoalPhase.paused)
                FilledButton(
                  onPressed: () => goal.run(),
                  child: const Text('重新执行未完成步骤并继续'),
                ),
              if (phase == GoalPhase.check) ...[
                Text(
                  !goal.verified
                      ? '关键词未通过，请检查结果。'
                      : goal.requiredText.isEmpty
                      ? '请自行核对内容。'
                      : '关键词检查通过，请核对内容。',
                ),
                FilledButton(
                  onPressed: goal.verified ? goal.accept : null,
                  child: const Text('确认结果符合目标'),
                ),
              ],
              if (phase == GoalPhase.accepted) const Text('已确认完成'),
              if (!goal.busy && phase != GoalPhase.draft)
                TextButton(onPressed: clear, child: const Text('清空并新建目标')),
            ],
          ),
        ),
      );
    },
  );
}
