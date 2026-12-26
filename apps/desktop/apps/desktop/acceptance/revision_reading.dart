// Three fresh client processes, one private test pairing. The only external
// operations are six synthetic 9B inferences over an SSH loopback tunnel.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/research/device.dart';
import 'package:orange_desktop/research/reader.dart';
import 'package:orange_desktop/research/report.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void check(bool ok, String stage) {
  if (!ok) throw StateError('workflow: $stage');
}

Future<void> denied(Future<dynamic> work, String code) async {
  try {
    await work;
  } on BridgeError catch (e) {
    check(e.code == code, 'unexpected refusal ${e.code}');
    return;
  }
  throw StateError('workflow: expected refusal $code');
}

const left = 'AMBER21', right = 'GARDEN54', replacement = 'BLUE37';
String instruction(String label) =>
    'Return exactly this one line without quotes, markdown or explanation: label = $label';
AgentAssignment part(
  String slot,
  String request, [
  List<String> inputs = const [],
]) => AgentAssignment(
  slot: slot,
  role: inputs.isEmpty ? 'writer' : 'editor',
  instruction: request,
  inputs: inputs,
  requiredText: 'label',
  forbiddenText: '',
  limit: 128,
  repairOnce: false,
);

Future<Mission> perform(
  String h,
  String peer,
  Mission current,
  int index,
  int count,
  String expected, {
  String? exclude,
}) async {
  final r = await reviewDeviceAssignment(
    handle: h,
    id: current.id,
    revision: current.revision,
  );
  final q = r.question!;
  check(
    r.peer == peer &&
        r.modelSha256 == LocalWeights.nine &&
        r.backend == 'nvidia-llama.cpp' &&
        r.outputLimit == 128 &&
        q.contains(expected) &&
        (exclude == null || !q.contains(exclude)),
    'assignment scope $count',
  );
  await confirmOwnedAction(handle: h, reviewId: r.reviewId, digest: r.digest);
  var m = await loadMission(handle: h, id: current.id);
  check(
    m.state == 'uncertain' &&
        m.spent == count * 128 &&
        m.progress[index].request == r.reviewId,
    'intent $count',
  );
  await denied(
    reviewDeviceAssignment(handle: h, id: m.id, revision: m.revision),
    'MISSION_CHANGED',
  );
  final watch = Stopwatch()..start();
  while (m.state == 'uncertain' &&
      watch.elapsed < const Duration(seconds: 70)) {
    m = await syncDeviceAssignment(handle: h, id: m.id, revision: m.revision);
    if (m.state == 'uncertain') {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }
  final p = m.progress[index];
  check(
    p.request == r.reviewId &&
        p.state == 'passed' &&
        p.output!.contains(expected) &&
        p.estimated &&
        m.spent == count * 128,
    'settled $count',
  );
  return m;
}

Future<void> create(String folder, String h) async {
  final raw = File('$folder/pair.json').readAsStringSync();
  final wire = jsonDecode(raw);
  final endpoint = Uri.parse(wire['endpoint'] as String);
  check(
    endpoint.host == '127.0.0.1' &&
        endpoint.scheme == 'https' &&
        wire['model_sha256'] == LocalWeights.nine,
    'temporary peer',
  );
  check(
    (await listOwnedDevices(handle: h)).isEmpty &&
        (await listMissions(handle: h)).isEmpty,
    'fresh',
  );
  final pair = await reviewOwnedModelPair(handle: h, offerJson: raw);
  check(
    pair.modelSha256 == LocalWeights.nine && pair.backend == 'nvidia-llama.cpp',
    '9B only',
  );
  await confirmOwnedAction(
    handle: h,
    reviewId: pair.reviewId,
    digest: pair.digest,
  );
  final peer = pair.peer;
  final draft = await createDeviceMission(
    handle: h,
    peer: peer,
    plan: MissionPlan(
      objective: 'Assemble a sample label. Return one plain text line in the form label = VALUE.',
      assignments: [
        part('left', instruction(left)),
        part('right', instruction(right)),
        part(
          'final_label',
          'Copy the first input line only, unmodified. Use no other text.',
          ['left', 'right'],
        ),
      ],
      budget: 640,
      automatic: false,
      delaySeconds: 0,
      windowSeconds: 900,
    ),
  );
  var m = await approveMission(
    handle: h,
    id: draft.id,
    revision: draft.revision,
    approval: draft.approval,
  );
  m = await perform(h, peer, m, 0, 1, left, exclude: right);
  m = await perform(h, peer, m, 1, 2, right, exclude: left);
  m = await perform(h, peer, m, 2, 3, left);
  check(
    m.state == 'review' && m.mergeConflicts.isNotEmpty,
    'independent conflict',
  );
  Future<Mission> revise([String? approval]) => reviseMissionBranch(
    handle: h,
    id: m.id,
    revision: m.revision,
    slot: 'left',
    instruction: instruction(replacement),
    approval: approval,
  );
  final preview = await revise();
  check(
    preview.progress[1].request == m.progress[1].request &&
        preview.progress[1].output == m.progress[1].output &&
        preview.progress[0].output == null &&
        preview.progress[2].output == null &&
        preview.state == 'paused' &&
        preview.spent == 384,
    'revision preview',
  );
  await denied(revise('0' * 64), 'MISSION_CHANGED');
  final saved = await revise(preview.approval);
  check(
    saved.state == 'paused' &&
        saved.expiresUnix == m.expiresUnix &&
        saved.baseline?.revision == m.revision &&
        saved.plan.budget == 640,
    'revision approval',
  );
  await denied(revise(preview.approval), 'MISSION_CHANGED');
  check(
    (await listOwnedTasks(handle: h, peer: peer)).length == 3,
    'no automatic rerun',
  );
  final ticket = File('$folder/review');
  ticket.createSync(exclusive: true);
  ticket.writeAsStringSync(saved.id, flush: true);
  stdout.writeln('WORKFLOW planned=3 paused=true stale_denied=true');
}

Future<void> revise(String folder, String h) async {
  final id = File('$folder/review').readAsStringSync();
  final peer = (await listOwnedDevices(handle: h)).single.peer;
  var m = await loadMission(handle: h, id: id);
  check(m.state == 'paused' && m.spent == 384, 'resume paused');
  final previous = await readMissionBaseline(
    handle: h,
    id: id,
    revision: m.revision,
  );
  check(
    previous.state == 'review' && previous.progress.last.output!.contains(left),
    'prior comparison',
  );
  m = await controlMission(
    handle: h,
    id: id,
    revision: m.revision,
    action: 'resume',
  );
  m = await perform(h, peer, m, 0, 4, replacement, exclude: right);
  m = await perform(h, peer, m, 2, 5, replacement, exclude: left);
  check(
    m.state == 'review' &&
        m.spent == 640 &&
        m.progress[1].request == previous.progress[1].request &&
        m.progress[1].output == previous.progress[1].output &&
        m.progress[1].attempts == 1 &&
        m.progress[0].attempts == 2 &&
        m.progress[2].attempts == 2,
    'dependent work only',
  );
  await denied(
    reviseMissionBranch(
      handle: h,
      id: id,
      revision: m.revision,
      slot: 'right',
      instruction: 'Write another label.',
    ),
    'MISSION_BUDGET',
  );
  final fields = await missionMergeFields(
    handle: h,
    id: id,
    revision: m.revision,
  );
  final field = fields.single;
  check(
    field.name == 'label' && field.options.any((v) => v.value == replacement),
    'new values',
  );
  final source = field.options.singleWhere((v) => v.value == right).source;
  final proposal = await previewMissionMerge(
    handle: h,
    id: id,
    revision: m.revision,
    picks: [source],
  );
  check(
    proposal.output.contains(right) && !proposal.output.contains(replacement),
    'merge preview',
  );
  await denied(
    acceptMissionMerge(
      handle: h,
      id: id,
      revision: m.revision,
      picks: [source],
      approval: '0' * 64,
    ),
    'MISSION_CHANGED',
  );
  final saved = await acceptMissionMerge(
    handle: h,
    id: id,
    revision: m.revision,
    picks: [source],
    approval: proposal.digest,
  );
  check(
    saved.state == 'accepted' &&
        saved.resolution?.output == proposal.output &&
        saved.progress.last.output!.contains(replacement) &&
        saved.spent == 640,
    'merged receipt',
  );
  check(
    (await listOwnedTasks(handle: h, peer: peer)).length == 5,
    'exact usage',
  );
  stdout.writeln(
    'WORKFLOW revised=2 preserved=1 spent=640 merged=true over_budget=denied',
  );
}

Future<void> reading(String folder, String h) async {
  final id = File('$folder/review').readAsStringSync();
  final m = await loadMission(handle: h, id: id);
  check(
    m.state == 'accepted' &&
        m.spent == 640 &&
        m.resolution!.output.contains(right),
    'saved merge',
  );
  final target = (await listOwnedDevices(handle: h)).single;
  final gateway = ChatGateway(h);
  final report = ResearchReport();
  const public = 'The workshop code is TULIP78.';
  const private = 'DO_NOT_FORWARD_984';
  const prompt =
      'What is the workshop code? Include the code and cite its paragraph.';
  const text = '$private\n$public';
  final page = ReadingPage.snapshot(
    name: 'temporary-note.txt',
    text: text,
    digest: sha256.convert(utf8.encode(text)).toString(),
  );
  Future<DeviceReading> preview() => DeviceReading.prepare(
    api: gateway,
    device: target,
    page: page,
    question: prompt,
    selected: {1},
    current: () => true,
  );
  final discarded = await preview();
  await discarded.discard();
  check(
    (await listOwnedTasks(handle: h, peer: target.peer)).length == 5,
    'discard',
  );
  final job = await preview();
  final envelope = job.review.question!;
  check(
    envelope.contains(public) &&
        !envelope.contains(private) &&
        !envelope.contains(page.name) &&
        !envelope.contains(right) &&
        !envelope.contains(replacement),
    'excerpt isolation',
  );
  await job.confirm(() => true);
  try {
    await job.read(() => false);
    throw StateError('workflow: hidden reader');
  } on StateError catch (e) {
    check(e.message == 'inactive reading', 'hidden reader');
  }
  final reply = await job.read(() => true);
  check(
    reply != null &&
        reply.answer.contains('TULIP78') &&
        reply.deviceExpiry != null &&
        reply.sources.single == 1,
    'device answer',
  );
  report.add(
    ResearchNote(
      page,
      reply!.sources,
      answer: reply.answer,
      question: prompt,
      deviceExpiry: reply.deviceExpiry,
    ),
  );
  final office = report.office();
  check(
    !office.contains(private) &&
        office.contains('Qwen3.5 9B') &&
        report.render().contains('[段 2]') &&
        !report.render().contains(private),
    'report',
  );
  final output = File('$folder/export.json');
  output.createSync(exclusive: true);
  output.writeAsStringSync(office, flush: true);
  final tasks = await listOwnedTasks(handle: h, peer: target.peer);
  check(
    tasks.length == 6 &&
        tasks.any(
          (r) => r.id == job.review.reviewId && r.approval == job.review.digest,
        ),
    'six unique tasks',
  );
  for (final row in tasks) {
    await forgetOwnedTask(handle: h, peer: target.peer, id: row.id);
  }
  await revokeOwnedDevice(handle: h, peer: target.peer);
  check((await gateway.devices()).isEmpty, 'revoke');
  check(
    report.removeExpired(
          paired: false,
          nowSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ) &&
        report.items.isEmpty,
    'clear dependent answer',
  );
  await deleteMission(handle: h, id: id, revision: m.revision);
  check((await listMissions(handle: h)).isEmpty, 'deleted');
  stdout.writeln(
    'WORKFLOW selected=1 discarded=1 excluded=1 requests=6 revoked=true report_cleared=true',
  );
}

Future<void> main(List<String> args) async {
  final folder = Directory(Platform.environment['ORANGE_OWNED_FIXTURE']!)
      .resolveSymbolicLinksSync();
  check(
    RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$').hasMatch(folder),
    'temporary path',
  );
  await RustLib.init(
    externalLibrary: ExternalLibrary.open(
      Platform.environment['ORANGE_OWNED_BRIDGE']!,
    ),
  );
  final h = (await openPersonalProfile('$folder/client')).handle;
  try {
    switch (args.single) {
      case 'probe':
        check(
          (await listMissions(handle: h)).isEmpty &&
              (await listOwnedDevices(handle: h)).isEmpty,
          'empty',
        );
        stdout.writeln('WORKFLOW fresh=true');
      case 'initial':
        await create(folder, h);
      case 'revise':
        await revise(folder, h);
      case 'reading':
        await reading(folder, h);
      default:
        throw StateError('invalid mode');
    }
  } on BridgeError catch (e) {
    throw StateError('workflow: bridge error ${e.code}');
  } finally {
    await closeHost(handle: h);
    RustLib.dispose();
  }
}
