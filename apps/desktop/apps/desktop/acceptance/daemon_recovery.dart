// A temporary paired profile. Never reads an installed user profile or a
// real project. Inference belongs to the matching, separately started daemon.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void check(bool ok, String stage) {
  if (!ok) throw StateError('Daemon check failed at $stage');
}

const marker = 'ORANGE_RECOVERY_924';
Future<void> main(List<String> args) async {
  final mode = args.single;
  final root = Directory(Platform.environment['ORANGE_OWNED_FIXTURE']!)
      .resolveSymbolicLinksSync();
  check(
    RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$').hasMatch(root),
    'profile',
  );
  await RustLib.init(
    externalLibrary: ExternalLibrary.open(
      Platform.environment['ORANGE_OWNED_BRIDGE']!,
    ),
  );
  String? opened;
  try {
    final handle = (await openPersonalProfile('$root/client')).handle;
    opened = handle;
    final personal = (await studioProjects(handle: handle)).single;
    check(personal.id == 'personal' && !personal.locked, 'project');
    final jobs = await studioJobs(handle: handle);
    final recovery = await studioTaskRecovery(
      handle: handle,
      projectId: personal.id,
      revision: personal.revision,
    );
    if (mode == 'probe') {
      check(
        recovery.sessions.isEmpty && jobs.isEmpty && personal.sessions == 0,
        'fresh',
      );
      stdout.writeln('DAEMON profile=fresh');
      return;
    }
    final wire = File('$root/pair.json').readAsStringSync();
    final data = jsonDecode(wire);
    final uri = Uri.parse(data['endpoint'] as String);
    check(
      uri.scheme == 'https' &&
          uri.host == '127.0.0.1' &&
          data['model_sha256'] == LocalWeights.nine,
      'loopback',
    );
    if (mode == 'pair') {
      check(
        (await listOwnedDevices(handle: handle)).isEmpty && jobs.isEmpty,
        'unused',
      );
      final preview = await reviewOwnedModelPair(
        handle: handle,
        offerJson: wire,
      );
      check(
        preview.modelSha256 == LocalWeights.nine &&
            preview.device == data['device'] &&
            preview.backend == 'nvidia-llama.cpp',
        'review',
      );
      await confirmOwnedAction(
        handle: handle,
        reviewId: preview.reviewId,
        digest: preview.digest,
      );
      check(
        (await listOwnedDevices(handle: handle)).single.peer == preview.peer,
        'paired',
      );
      stdout.writeln('DAEMON paired=temporary');
      return;
    }
    final peer = (await listOwnedDevices(handle: handle)).single;
    check(
      peer.device == data['device'] && peer.modelSha256 == LocalWeights.nine,
      'exact peer',
    );
    if (mode == 'mission-cleanup' ||
        mode == 'branch-cleanup' ||
        mode == 'chat-cleanup') {
      final rows = await listOwnedTasks(handle: handle, peer: peer.peer);
      check(
        jobs.isEmpty &&
            (mode == 'chat-cleanup'
                ? personal.sessions <= 1
                : personal.sessions == 0) &&
            rows.length <= (mode == 'branch-cleanup' ? 6 : 3),
        'isolated mission',
      );
      for (final task in rows) {
        check(
          const {
            'completed',
            'failed',
            'cancelled',
            'expired',
          }.contains(task.phase),
          'terminal receipt',
        );
        await forgetOwnedTask(handle: handle, peer: peer.peer, id: task.id);
      }
      await revokeOwnedDevice(handle: handle, peer: peer.peer);
      check(
        (await listOwnedDevices(handle: handle)).isEmpty,
        'temporary peer revoked',
      );
      stdout.writeln('DAEMON mission receipts removed revoked=true');
      return;
    }
    if (mode == 'digest-cleanup') {
      final rows = await listOwnedTasks(handle: handle, peer: peer.peer);
      check(
        jobs.isEmpty &&
            personal.sessions == 0 &&
            rows.length == 2 &&
            rows.every((t) => t.phase == 'completed'),
        'exact digest tasks',
      );
      for (final task in rows) {
        await forgetOwnedTask(handle: handle, peer: peer.peer, id: task.id);
      }
      await revokeOwnedDevice(handle: handle, peer: peer.peer);
      check(
        (await listOwnedDevices(handle: handle)).isEmpty,
        'digest pairing removed',
      );
      stdout.writeln('DAEMON digests=2 deleted=true revoked=true');
      return;
    }
    final job = jobs.single;
    final id = File('$root/job').readAsStringSync();
    check(
      job.id == id &&
          job.project == 'personal' &&
          personal.sessions == 1 &&
          job.priority &&
          job.device &&
          !job.codex &&
          job.model == LocalWeights.nine,
      'single job',
    );
    final hits = await searchStudioTurns(
      handle: handle,
      projectId: personal.id,
      projectRevision: personal.revision,
      query: marker,
    );
    final tasks = await listOwnedTasks(handle: handle, peer: peer.peer);
    if (mode == 'paused') {
      final row = recovery.sessions.single;
      check(
        job.issue == 'APPROVAL_EXPIRED' &&
            job.phase == 'paused' &&
            row.state == 'review' &&
            row.jobId == id &&
            row.head.id == job.session &&
            !row.head.unconfirmed &&
            tasks.isEmpty &&
            hits.isEmpty,
        'expired without dispatch',
      );
      stdout.writeln(
        'DAEMON stale_approval=paused private_drafts=0 pending_hits=0 requests=0',
      );
      return;
    }
    check(
      mode == 'cleanup' &&
          job.phase == 'done' &&
          recovery.sessions.isEmpty &&
          tasks.length == 1,
      'committed',
    );
    try {
      final hit = hits.single;
      final turn = await readStudioMatch(
        handle: handle,
        projectRevision: personal.revision,
        session: hit.head,
        ordinal: hit.ordinal,
      );
      final saved = (await openStudioSession(
        handle: handle,
        id: job.session,
      )).turns.single;
      check(
        hit.ordinal == 1 &&
            hit.head.id == job.session &&
            turn.question.contains(marker) &&
            turn.answer.contains(marker) &&
            turn.question == saved.question &&
            turn.answer == saved.answer &&
            saved.usage?.selection.protocol ==
                'owned:${peer.peer}:${LocalWeights.nine}',
        'committed citation',
      );
      final second = await createStudioProject(
        handle: handle,
        title: 'Isolated project',
      );
      final other = (await studioProjects(handle: handle))
          .firstWhere((p) => p.id == second);
      final separate = await searchStudioTurns(
        handle: handle,
        projectId: second,
        projectRevision: other.revision,
        query: marker,
      );
      check(separate.isEmpty, 'project isolation');
      await changeStudioSession(
        handle: handle,
        id: job.session,
        revision: hit.head.revision,
        action: 'archive',
        value: '',
      );
      try {
        await readStudioMatch(
          handle: handle,
          projectRevision: personal.revision,
          session: hit.head,
          ordinal: hit.ordinal,
        );
        throw StateError('old citation remained visible');
      } on BridgeError catch (e) {
        check(e.code == 'STUDIO_CHANGED', 'stale citation refused');
      }
    } finally {
      await forgetOwnedTask(
        handle: handle,
        peer: peer.peer,
        id: tasks.single.id,
      );
      await revokeOwnedDevice(handle: handle, peer: peer.peer);
    }
    stdout.writeln(
      'DAEMON done=1 cross_project_hits=0 stale_citation=denied revoked=true',
    );
  } finally {
    if (opened != null) await closeHost(handle: opened);
    RustLib.dispose();
  }
}
