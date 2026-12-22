import 'package:flutter/material.dart';

import 'src/rust/api/checks.dart';

/// Read-only projection. Native revisions and fresh checks still gate actions.
class ProjectSteps {
  const ProjectSteps(this.goal, {required this.hasReport});
  final ProjectGoalView goal;
  final bool hasReport;

  bool get remotePassed {
    final r = goal.remote;
    return r == null
        ? !goal.linuxRequired
        : r.state == 'completed' && r.verdict == 'matched';
  }

  bool get requiresReview =>
      goal.schedule?.includeReview == true || goal.assessment != null;

  int get remaining => (goal.budget - goal.used).clamp(0, goal.budget);
  int get codingLeft =>
      ((goal.schedule?.codingLimit ?? goal.budget) - goal.used).clamp(
        0,
        remaining,
      );

  bool get canAccept =>
      goal.stage == 'verified' &&
      goal.pending == null &&
      !goal.paused &&
      goal.modelIssue == null &&
      remotePassed &&
      (!requiresReview ||
          (goal.assessment?.state == 'accepted' &&
              goal.assessment?.attention == false)) &&
      hasReport;

  String get next {
    final g = goal, s = g.schedule, review = g.assessment;
    if (g.pending != null) return '先核对上一次操作，结果未确认时不重试。';
    if (g.stage == 'reverted') return '已回滚，后续步骤停止。';
    if (g.stage == 'accepted') return '目标已验收。';
    if (g.paused) return '目标已暂停，恢复后重新核对调度。';
    if (g.modelIssue != null) return '请先核对模型中断记录。';
    if (g.stage == 'exhausted' || (g.stage == 'ready' && codingLeft == 0)) {
      return '编程额度已用完，不能继续生成。';
    }
    if (g.stage == 'unresolved') return '未生成合格候选，原件未写入。';
    if (g.stage == 'failed') return '复测未通过，检查失败项或核对回滚。';
    if (s != null) {
      switch (s.state) {
        case 'draft':
        case 'detached':
          return '请核对调度与当前配对，确认后才会推进。';
        case 'waiting':
          return '等待已批准的启动时间。';
        case 'expired':
        case 'blocked':
          return '调度已停止，请核对目标与上次操作。';
      }
    }
    if (g.stage == 'ready') return '下一步在隔离副本生成并复测候选。';
    if (g.stage == 'review') {
      return hasReport ? '等待逐文件核对和写入批准。' : '先核对已保存的候选，再逐文件批准。';
    }
    if (g.stage == 'verify') return '已写入，需在独立副本复测。';
    if (g.stage != 'verified') return '请核对当前目标状态。';
    if (!remotePassed) {
      return switch (g.remote?.state) {
        'uploading' || 'queued' || 'running' => '等待 Linux 复测，只查询原任务。',
        'unconfirmed' || 'unknown' => '远端结果未确认，只核对原任务，不重发。',
        'ready' => '上传完成，等待单独批准 Linux 执行。',
        null => '请先选择 Linux 设备并核对传输范围。',
        _ => '请核对 Linux 复测依据，暂不能验收。',
      };
    }
    if (!hasReport || review?.state == 'locked') return '先核对已保存的修改和复测依据。';
    if (canAccept) return '等待人工验收。';
    if (review?.attention == true) return '审阅意见存在分歧，请记录处理结论。';
    if (review?.state == 'review') return '请逐份核对审阅意见。';
    if (review?.state == 'uncertain' ||
        review?.steps.any((s) => s.state == 'uncertain') == true) {
      return '审阅结果未确认，请先核对原调用和剩余额度。';
    }
    if (review?.state == 'expired' || review?.state == 'conflict') {
      return '审阅依据已失效，请核对后重建计划。';
    }
    final needed = review?.steps.where((s) => s.state != 'passed').length ?? 3;
    if (remaining < needed) return '还需至少 $needed 次调用，剩余额度不足。';
    if (review == null || review.state == 'draft') return '请核对并批准多角色审阅计划。';
    if (review.steps.any((s) => s.state == 'failed')) {
      return '角色未通过，依赖该意见的步骤已停止。';
    }
    return '继续审阅，汇总需等待两份独立意见。';
  }
}

class ProjectStepList extends StatelessWidget {
  const ProjectStepList(this.steps, {super.key});
  final ProjectSteps steps;

  @override
  Widget build(BuildContext context) {
    final g = steps.goal, review = g.assessment;
    final verified = const {'verified', 'accepted'}.contains(g.stage);
    final applied = verified || const {'verify', 'failed'}.contains(g.stage);
    final revised = g.stage == 'reverted';
    Widget item(String name, bool done, String detail) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            done ? Icons.check_circle_outline : Icons.radio_button_unchecked,
            size: 18,
            semanticLabel: done ? '已有记录' : '未完成',
          ),
          const SizedBox(width: 8),
          Expanded(child: Text('$name · $detail')),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '目标剩余 ${steps.remaining} 次${g.stage == "ready" ? "，其中编程可用 ${steps.codingLeft} 次" : ""}',
        ),
        item(
          '原始检查',
          true,
          g.originalPassed + g.originalFailed == 0
              ? '编译未通过'
              : '通过 ${g.originalPassed}，失败 ${g.originalFailed}',
        ),
        if (revised)
          item('恢复原件', true, '此前写入与验收依据不再适用')
        else ...[
          item('隔离生成', applied || g.stage == 'review', '原始检查后执行'),
          item('写入', applied, '依赖候选通过和逐文件批准'),
          item(
            '独立复测',
            verified,
            verified ? '通过 ${g.verifiedPassed} 项' : '核对写入结果和测试清单',
          ),
          if (g.remote != null || g.linuxRequired)
            item('Linux 复测', verified && steps.remotePassed, '依赖本机复测和单独的远端授权'),
          if (steps.requiresReview)
            item('多角色审阅', review?.state == 'accepted', '用例检查、代码审阅 → 汇总 → 人工核对'),
          item('目标验收', g.stage == 'accepted', '须单独确认'),
        ],
      ],
    );
  }
}
