import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/personal_task.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_queue.dart';

StudioJob job(String phase, {String? issue, String session = 'room'}) =>
    StudioJob(
      codex: false,
      id: 'original',
      session: session,
      project: 'project',
      title: 'title',
      phase: phase,
      priority: false,
      model: LocalWeights.nine,
      device: true,
      ordinal: 1,
      outputLimit: 512,
      issue: issue,
    );

class RecordingQueue extends StudioQueue {
  RecordingQueue() : super('host');
  final sent = <(String, String)>[];

  @override
  Future<void> control(StudioJob job, String action) async {
    sent.add((job.id, action));
  }
}

void main() {
  testWidgets('conversation controls target only the original live task', (
    t,
  ) async {
    final queue = RecordingQueue();
    addTearDown(queue.dispose);
    Future<void> show(StudioJob row, {StudioJob? live}) async {
      queue.jobs = [live ?? row];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConversationJob(
              queue: queue,
              job: row,
              enabled: true,
              open: () {},
            ),
          ),
        ),
      );
    }

    await show(job('queued'));
    expect(find.textContaining('自有设备 · Qwen3.5 9B'), findsOneWidget);
    await t.tap(find.byTooltip('暂停排队'));
    await show(job('paused'));
    await t.tap(find.byTooltip('继续排队'));
    await show(job('running'));
    await t.tap(find.byTooltip('请求取消'));
    await show(job('running'), live: job('running', session: 'other'));
    await t.tap(find.byTooltip('请求取消'));
    await show(job('paused', issue: 'APPROVAL_EXPIRED'));
    expect(find.byTooltip('继续排队'), findsNothing);
    expect(find.text('重新核对'), findsOneWidget);
    await show(job('stopping'));
    expect(find.textContaining('正在等待结果'), findsOneWidget);
    expect(find.byTooltip('请求取消'), findsNothing);
    expect(queue.sent, [
      ('original', 'pause'),
      ('original', 'resume'),
      ('original', 'cancel'),
    ]);
  });

  test('uncertain and terminal jobs never offer queue mutations', () {
    for (final phase in [
      'unknown',
      'unconfirmed',
      'new_phase',
      'done',
      'failed',
      'cancelled',
      'stopping',
    ]) {
      final progress = DispatchProgress(phase, null);
      expect(
        progress.canCancel ||
            progress.canResume ||
            progress.canPause ||
            progress.review,
        isFalse,
        reason: phase,
      );
    }
  });
}
