import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_steps.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';

void main() {
  const schedule = ProjectScheduleView(
    state: 'roles',
    dueUnix: '0',
    expiresUnix: '1',
    includeReview: true,
    requireLinux: false,
    codingLimit: 6,
    confirmation: '',
  );
  ProjectSteps steps({
    String stage = 'verified',
    bool paused = false,
    String? pending,
    bool report = true,
    int used = 4,
    String? assessment,
    bool planned = false,
    bool linux = false,
    GoalRemoteView? remote,
  }) => ProjectSteps(
    ProjectGoalView(
      taskId: 'task',
      linuxRequired: linux,
      schedule: planned ? schedule : null,
      remote: remote,
      stage: stage,
      paused: paused,
      pending: pending,
      used: used,
      budget: 9,
      originalPassed: 2,
      originalFailed: 1,
      verifiedPassed: 3,
      snapshot: 's',
      revision: 'r',
      objective: 'test',
      declarations: '',
      assessment: assessment == null
          ? null
          : ProjectReviewView(
              state: assessment,
              evidence: 'e',
              confirmation: '',
              attention: false,
              spent: 0,
              tokenLimit: 768,
              steps: const [],
            ),
    ),
    hasReport: report,
  );

  test(
    'scheduled reviews reserve calls and require separate acknowledgment',
    () {
      expect(steps(stage: 'ready', planned: true).codingLeft, 2);
      expect(
        steps(stage: 'ready', planned: true, used: 6).next,
        contains('编程额度已用完'),
      );
      expect(steps(planned: true, used: 7).next, contains('额度不足'));
      expect(steps(planned: true).canAccept, isFalse);
      expect(steps(assessment: 'review').canAccept, isFalse);
      expect(steps(assessment: 'accepted', planned: true).canAccept, isTrue);
      expect(steps(assessment: 'locked').canAccept, isFalse);
      expect(steps().canAccept, isTrue);
    },
  );
  test(
    'stale evidence, missing prerequisites and unknown results stop acceptance',
    () {
      for (final model in [
        steps(paused: true),
        steps(pending: 'apply'),
        steps(report: false),
        steps(stage: 'reverted'),
        steps(stage: 'failed'),
        steps(linux: true),
        steps(assessment: 'conflict'),
        steps(assessment: 'uncertain'),
      ]) {
        expect(model.canAccept, isFalse);
        expect(model.next, isNot('等待人工验收。'));
      }
      const remote = GoalRemoteView(
        id: 'j',
        peer: 'p',
        device: 'd',
        state: 'unknown',
        fingerprint: 'f',
        verdict: 'matched',
      );
      expect(steps(remote: remote).canAccept, isFalse);
      expect(steps(remote: remote).next, contains('不重发'));
    },
  );
}
