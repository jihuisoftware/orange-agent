import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'text_goal.dart';
import 'goal_journal.dart';
import 'mission_driver.dart';
import 'mission_panel.dart';
import 'src/rust/api/goals.dart' show GoalSummary;

class TextGoalPanel extends StatefulWidget {
  const TextGoalPanel({
    super.key,
    required this.gateway,
    this.journal,
    this.missions,
    this.toWorkspaceDraft,
  });
  final GoalJournal? journal;
  final bool Function(String)? toWorkspaceDraft;
  final ChatGateway gateway;
  final MissionDriver? missions;
  @override
  State<TextGoalPanel> createState() => _TextGoalPanelState();
}

class _TextGoalPanelState extends State<TextGoalPanel>
    with WidgetsBindingObserver {
  final task = TextEditingController(),
      check = TextEditingController(),
      plan = TextEditingController();
  late final TextGoal goal = TextGoal(widget.gateway, journal: widget.journal);
  late bool save = widget.journal != null;
  int epoch = 0;
  bool listing = false;
  bool collaborating = false;
  List<String> seed = const [];
  void collaboration({bool fromPlan = false}) {
    try {
      final steps = fromPlan ? TextGoal.parse(plan.text) : const <String>[];
      setState(() {
        hideList();
        seed = steps;
        collaborating = true;
      });
    } on FormatException catch (e) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  String? listError;
  List<GoalSummary>? records;

  void hideList() {
    epoch++;
    records = null;
    listError = null;
    listing = false;
  }

  Future<void> showList() async {
    if (listing || goal.syncing || goal.busy) return;
    final ticket = ++epoch;
    setState(() {
      listing = true;
      listError = null;
      records = null;
    });
    try {
      final rows = await widget.journal!.list();
      if (mounted && ticket == epoch) setState(() => records = rows);
    } catch (_) {
      if (mounted && ticket == epoch) {
        setState(() => listError = '无法读取本机记录，请检查本机存储。');
      }
    } finally {
      if (mounted && ticket == epoch) setState(() => listing = false);
    }
  }

  Future<void> openGoal(GoalSummary item) async {
    final ticket = ++epoch;
    setState(() {
      records = null;
      listError = null;
    });
    await goal.reopen(item.id);
    if (!mounted || ticket != epoch || goal.savedId == null) return;
    task.clear();
    check.clear();
    plan.text = goal.proposal;
  }

  Future<void> remove(GoalSummary item) async {
    final ticket = epoch;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('删除这条本机目标？'),
        content: const Text('目标、计划和已保存的步骤结果将一起删除，无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (!mounted || ticket != epoch || ok != true) return;
    setState(() {
      listing = true;
      records = null;
    });
    try {
      await widget.journal!.delete(item);
      if (!mounted || ticket != epoch) return;
      listing = false;
      await showList();
    } catch (_) {
      if (mounted && ticket == epoch) {
        setState(() {
          listing = false;
          listError = '删除未确认，请重新读取记录后核对。';
        });
      }
    }
  }

  Widget history() {
    final rows = records;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          onPressed: listing || goal.syncing
              ? null
              : rows == null
              ? showList
              : () => setState(hideList),
          icon: const Icon(Icons.history),
          label: Text(rows == null ? '查看已保存目标' : '收起已保存目标'),
        ),
        if (listing) const LinearProgressIndicator(),
        if (listError != null) Text(listError!),
        if (rows != null) ...[
          if (rows.isEmpty) const Text('本机暂无已保存的目标。'),
          for (final row in rows)
            ListTile(
              key: ValueKey('saved-${row.id}'),
              title: Text(
                row.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '${row.uncertain
                    ? "结果未确认"
                    : row.accepted
                    ? "已验收"
                    : row.total == 0
                    ? "计划草稿"
                    : row.completed == row.total
                    ? "待验收"
                    : "已暂停"} · ${row.completed}/${row.total} 步',
              ),
              onTap: () => openGoal(row),
              trailing: IconButton(
                onPressed: () => remove(row),
                tooltip: '删除本机目标',
                icon: const Icon(Icons.delete_outline),
              ),
            ),
          const Divider(),
        ],
      ],
    );
  }

  Future<void> begin({required bool manual}) async {
    final description = task.text;
    final criterion = check.text;
    setState(hideList);
    final ticket = epoch;
    await goal.plan(description, criterion, manual: manual, save: save);
    if (mounted && epoch == ticket && goal.phase == GoalPhase.review) {
      plan.text = goal.proposal;
    }
  }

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
    hideList();
    collaborating = false;
    seed = const [];
    task.clear();
    check.clear();
    plan.clear();
    goal.reset();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) clear();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: goal,
    builder: (context, _) {
      if (collaborating && widget.missions != null) {
        return MissionPanel(
          driver: widget.missions!,
          close: () => setState(() => collaborating = false),
          objective: seed.isEmpty ? task.text : goal.objective,
          requiredText: seed.isEmpty ? check.text : goal.requiredText,
          instructions: seed,
          toWorkspaceDraft: widget.toWorkspaceDraft,
        );
      }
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
              const Text('使用本机通用模型逐步写作，不访问工作区或网络。离开本页或切到后台会停止等待，保留已保存的进度。'),
              const SizedBox(height: 16),
              if (goal.syncing) ...[
                const LinearProgressIndicator(),
                const Text('正在核对本机进度…'),
              ] else if (phase == GoalPhase.draft) ...[
                if (widget.missions case final driver?)
                  ListenableBuilder(
                    listenable: driver,
                    builder: (context, _) {
                      final count = driver.rows
                          .where((r) => r.state == 'active')
                          .length;
                      return Align(
                        alignment: Alignment.centerLeft,
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('open-missions'),
                          icon: const Icon(Icons.account_tree_outlined),
                          label: Text(
                            count == 0
                                ? '多 Agent 协作'
                                : '多 Agent 协作 · $count 个已启用',
                          ),
                          onPressed: listing ? null : () => collaboration(),
                        ),
                      );
                    },
                  ),
                if (widget.journal != null) history(),
                if (!listing && records == null) ...[
                  if (widget.journal != null)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('保存到本机'),
                      subtitle: Text(
                        save
                            ? '开始后保存目标、计划和每步回答，最多 32 个目标。编辑中的草稿需手动保存。'
                            : '仅当前页面使用，离开后清除。',
                      ),
                      value: save,
                      onChanged: (v) => setState(() => save = v),
                    ),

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
                      FilledButton(
                        onPressed: () => begin(manual: false),
                        child: const Text('生成计划'),
                      ),
                      OutlinedButton(
                        onPressed: () => begin(manual: true),
                        child: const Text('自己写步骤'),
                      ),
                    ],
                  ),
                ],
              ] else ...[
                if (goal.savedId != null) const Text('已保存到本机'),
                SelectableText(goal.objective),
                if (goal.requiredText.isNotEmpty)
                  Text('必须包含「${goal.requiredText}」'),
                const Divider(height: 24),
              ],
              if (!goal.syncing && goal.uncertain)
                Text(
                  goal.steps.isEmpty
                      ? '上次生成计划的结果未确认。请自行填写计划后再批准，不会自动重试。'
                      : '第 ${outputs.length + 1} 步结果未确认。重试可能再次执行该步，之前的步骤会保留。',
                ),
              if (!goal.syncing && phase == GoalPhase.review) ...[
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
                if (widget.missions != null)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.account_tree_outlined),
                    onPressed: () => collaboration(fromPlan: true),
                    label: const Text('从此计划创建协作目标'),
                  ),
                if (goal.savedId != null)
                  OutlinedButton(
                    onPressed: () => goal.savePlan(plan.text),
                    child: const Text('保存计划草稿'),
                  ),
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
              if (goal.busy && !goal.syncing) ...[
                const LinearProgressIndicator(),
                TextButton(
                  onPressed: goal.pause,
                  child: Text(phase == GoalPhase.planning ? '停止生成计划' : '暂停执行'),
                ),
              ],
              if (!goal.syncing && phase == GoalPhase.paused)
                FilledButton(
                  onPressed: goal.uncertain
                      ? goal.retryUncertain
                      : () => goal.run(),
                  child: Text(
                    goal.uncertain
                        ? '确认重试第 ${outputs.length + 1} 步并继续'
                        : '从第 ${outputs.length + 1} 步继续',
                  ),
                ),
              if (!goal.syncing && phase == GoalPhase.check) ...[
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
              if (phase == GoalPhase.accepted) ...[
                const Text('已确认完成'),
                if (widget.toWorkspaceDraft != null) ...[
                  const Text('只将最终文本复制到空白任务草稿。不会启动任务、读取文件或继承工作区权限。'),
                  OutlinedButton.icon(
                    onPressed: () {
                      if (!widget.toWorkspaceDraft!(outputs.last)) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('任务页已有草稿或正在执行，请先处理原任务。'),
                          ),
                        );
                      }
                    },
                    icon: const Icon(Icons.drive_file_move_outline),
                    label: const Text('复制为本机任务草稿'),
                  ),
                ],
              ],
              if (!goal.busy && !goal.syncing && phase != GoalPhase.draft)
                TextButton(
                  onPressed: clear,
                  child: Text(goal.savedId != null ? '返回新建页' : '清空并新建目标'),
                ),
            ],
          ),
        ),
      );
    },
  );
}
