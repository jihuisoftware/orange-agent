import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'owned_path.dart';
import 'node_availability.dart';
import 'owned_model.dart';

import 'owned_answer_guard.dart';
import 'owned_task_status.dart';

import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/owned_node.dart';
import 'studio_routing.dart' show ModelNeed;
import 'src/rust/api/extensions.dart' show ExtensionComputeInput;

String poolBackend(OwnedDevice d) =>
    d.backend == 'nvidia-llama.cpp' ? 'NVIDIA GPU' : 'CPU';
String poolTitle(PoolMember m) =>
    m.label.isEmpty ? poolBackend(m.device) : m.label;
const _statuses = {
  'idle': '空闲',
  'busy': '推理中',
  'scheduled': '计划任务优先',
  'paused': '已暂停',
  'invalid': '设备信息异常',
  'unsupported': '未开启设备池或版本较旧',
  'unreachable': '无法连接',
  'closing': '正在关闭',
  'quarantined': '等待资源回收',
  'waiting_gpu': '等待显卡释放',
  'running': '推理中',
  'completed': '回答已就绪',
  'expired': '已过期',
  'deleted': '已删除',
  'cancelling': '等待停止',
  'cancelled': '已停止',
  'failed': '失败',
};
String _problem(Object e) => switch (e) {
  BridgeError(code: 'MCP_TRANSFER_CHANGED') => '工具选段或授权已失效，请重新预览。',
  BridgeError(code: 'TEXT_LOCAL_ONLY') => ModelNeed.privateNotice,
  BridgeError(code: 'POOL_CHANGED') => '设备状态或本机选择已变化。请重新检查，旧批准不能复用。',
  BridgeError(code: 'POOL_LIMIT') => '最多加入 8 台设备。请先移出其他设备。',
  BridgeError(code: 'POOL_GPU_BUSY') => '发送前显卡已被占用，未发送。请重新检查。',
  BridgeError(code: 'POOL_MEMORY_LOW') => '发送前可用显存已不足，未发送。请重新选择设备。',
  BridgeError(code: 'POOL_PROBE_UNAVAILABLE') => '发送前未能读取显卡状态，未发送。请检查节点。',
  BridgeError(code: 'POOL_PREFLIGHT') => '发送前无法核实所选设备。问题未发送，也没有改用其他设备。',
  BridgeError(code: 'OWNED_DENIED') => '设备拒绝访问，已移除原配对。请重新核对设备。',
  BridgeError(code: 'RESOURCE_DISK_LOW') => '本机空间不足，未提交推理。',
  BridgeError(code: 'OWNED_NOT_FOUND') => '原设备没有可核对的记录。不会重新提交。',
  BridgeError(code: 'OWNED_INVALID') => '请检查设备信息、问题或名称。',
  _ => '未能确认操作结果。请在原设备上同步记录，不会自动重发。',
};

/// One physical member per row. A missing model must not silently select
/// another offer, even if the same peer has an idle profile.
Map<String, PoolObservation> poolReadings(
  List<PoolMember> members,
  List<PoolObservation> readings,
  String? requiredModel,
) {
  final selected = <String, PoolObservation>{};
  for (final member in members) {
    if (!member.included) continue;
    final d = member.device;
    final model = requiredModel ?? d.modelSha256;
    final rows = readings.where(
      (r) =>
          r.peer == d.peer &&
          r.revision == member.revision &&
          r.modelSha256 == model,
    );
    if (rows.length == 1) selected[d.peer] = rows.single;
  }
  return selected;
}

/// Suggest a destination but never authorize one. Ties remain deterministic.
List<PoolMember> rankPool(
  List<PoolMember> members,
  Map<String, PoolObservation> checks,
  String preferred,
  int now,
) {
  final eligible = members.where((m) {
    final o = checks[m.device.peer];
    return m.included &&
        m.device.state == 'ready' &&
        o?.state == 'idle' &&
        o?.revision == m.revision &&
        (int.tryParse(o?.expiresUnix ?? '') ?? 0) > now;
  }).toList();
  int priority(PoolMember m) => m.device.backend == preferred ? 0 : 1;
  eligible.sort((a, b) {
    final p = priority(a).compareTo(priority(b));
    if (p != 0) {
      return p;
    }
    final r = checks[a.device.peer]!.latencyMs.compareTo(
      checks[b.device.peer]!.latencyMs,
    );
    return r != 0 ? r : a.device.peer.compareTo(b.device.peer);
  });
  return eligible;
}

class OwnedPool extends StatefulWidget {
  const OwnedPool({super.key, required this.handle, this.extensionInput});
  final String handle;
  final ExtensionComputeInput? extensionInput;
  @override
  State<OwnedPool> createState() => _PoolState();
}

class _PoolState extends State<OwnedPool> with WidgetsBindingObserver {
  String get handle => widget.handle;
  final prompt = TextEditingController();
  final scroller = ScrollController();
  List<PoolMember> members = [];
  List<PoolObservation> profiles = [];
  String? requiredModel;
  Map<String, PoolObservation> get checks =>
      poolReadings(members, profiles, requiredModel);
  List<OwnedTask> jobs = [];
  OwnedReview? review;
  late final display = OwnedAnswerGuard(
    read: (peer, id) => inspectOwnedTask(handle: handle, peer: peer, id: id),
    onHidden: (reason) {
      if (mounted && !hidden) setState(() => note = reason);
    },
  );
  String? chosen, note;
  String preferred = '';
  bool busy = false, hidden = false;
  int epoch = 0, limit = 128;
  Timer? deadline;
  int get now => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  bool live(int n) => mounted && !hidden && epoch == n;
  bool get locked => busy || review != null;
  List<PoolMember> get candidates => rankPool(members, checks, preferred, now);
  @override
  void initState() {
    super.initState();
    if (widget.extensionInput?.destination == 'pool') {
      prompt.text = widget.extensionInput!.prompt;
    }
    WidgetsBinding.instance.addObserver(this);
    unawaited(run((n) => load(n)));
  }

  void reset() {
    epoch++;
    deadline?.cancel();
    display.clear();
    if (review case final r?) {
      unawaited(abandon(r));
    }
    review = null;
    members = [];
    jobs = [];
    profiles = [];
    chosen = null;
    note = null;
    busy = false;
    prompt.clear();
  }

  Future<void> abandon(OwnedReview r) async {
    try {
      await discardPoolTask(handle: handle, reviewId: r.reviewId);
    } catch (_) {
      if (mounted && !hidden) {
        setState(() => note = '未确认清除本机预览，请关闭设备池。');
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s != AppLifecycleState.resumed) {
      setState(() {
        hidden = true;
        reset();
      });
    } else if (hidden) {
      hidden = false;
      unawaited(run((n) => load(n)));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    hidden = true;
    reset();
    prompt.dispose();
    scroller.dispose();
    super.dispose();
  }

  void startTop() {
    if (scroller.hasClients) {
      scroller.jumpTo(0);
    }
  }

  Future<void> load(int n) async {
    final rows = await ownedPoolMembers(handle: handle);
    final tasks = await listPoolTasks(handle: handle);
    if (!live(n)) {
      return;
    }
    members = rows;
    jobs = tasks;
  }

  Future<void> run(Future<void> Function(int) work) async {
    if (busy || hidden || !mounted) {
      return;
    }
    final n = ++epoch;
    setState(() {
      busy = true;
      note = null;
      display.clear();
    });
    try {
      await work(n);
    } catch (e) {
      if (!live(n)) {
        return;
      }
      if (review case final r?) {
        unawaited(abandon(r));
      }
      review = null;
      profiles = [];
      chosen = null;
      members = [];
      jobs = [];
      note = _problem(e);
      try {
        await load(n);
      } catch (_) {
        if (live(n)) {
          note = '无法读取本机记录，请检查存储后重新打开。';
        }
      }
      if (live(n)) {
        startTop();
      }
    } finally {
      if (live(n)) {
        setState(() {
          busy = false;
        });
      }
    }
  }

  Future<void> edit(PoolMember m, bool remove) async {
    final n = epoch;
    var name = m.label;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          remove
              ? '移出算力池？'
              : m.included
              ? '修改本机名称'
              : '加入算力池？',
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText('${m.device.endpoint}\n${m.device.device}'),
              Text(
                remove
                    ? '清除设备池内的选择。原配对和已发送的任务保留，可在自有设备页查看。'
                    : '仅在手动检查时读取这个节点的状态。每次发送都需单独确认。',
              ),
              if (!remove)
                TextFormField(
                  initialValue: name,
                  maxLength: 36,
                  onChanged: (s) => name = s,
                  decoration: const InputDecoration(labelText: '本机名称（可选）'),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(remove ? '确认移出' : '确认保存'),
          ),
        ],
      ),
    );
    if (ok != true || !live(n)) {
      return;
    }
    await run((i) async {
      await configurePoolMember(
        handle: handle,
        peer: m.device.peer,
        revision: m.revision,
        included: !remove,
        label: name,
      );
      if (!live(i)) {
        return;
      }
      profiles = [];
      chosen = null;
      await load(i);
    });
  }

  Future<void> check() => run((n) async {
    final results = await probeOwnedPool(handle: handle);
    await load(n);
    if (!live(n)) {
      return;
    }
    profiles = results;
    chosen = null;
    note = candidates.isEmpty
        ? '没有空闲设备。可在原设备检查连接和启动选项。'
        : '请选择接收问题的设备。显存为检查时的快照，发送前会重新核对。';
    deadline?.cancel();
    deadline = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted || hidden || profiles.isEmpty) {
        t.cancel();
        return;
      }
      if (busy) {
        return;
      }
      if (review case final r?) {
        if (int.parse(r.expiresUnix) <= now) {
          decline();
          note = '本次预览已过期，未发送。';
        }
      } else if (!candidates.any((m) => m.device.peer == chosen)) {
        chosen = null;
      }
      setState(() {});
    });
    startTop();
  });
  void decline() {
    if (review case final r?) {
      unawaited(abandon(r));
    }
    review = null;
    chosen = null;
    profiles = [];
  }

  Future<void> preview() => run((n) async {
    final m = candidates.singleWhere((m) => m.device.peer == chosen);
    final d = m.device;
    final reading = checks[d.peer]!;
    final r = await reviewPoolProfile(
      extensionTransfer: widget.extensionInput?.transferId,
      handle: handle,
      peer: d.peer,
      observation: reading.observation,
      modelSha256: reading.modelSha256,
      text: prompt.text,
      outputLimit: limit,
    );
    if (!live(n)) {
      await abandon(r);
      return;
    }
    if (r.endpoint != d.endpoint ||
        r.device != d.device ||
        r.peer != d.peer ||
        r.backend != d.backend ||
        r.modelSha256 != reading.modelSha256 ||
        r.question != prompt.text ||
        r.outputLimit != limit) {
      await abandon(r);
      throw const FormatException();
    }
    review = r;
    startTop();
  });
  PoolMember memberFor(String peer) => members.singleWhere(
    (m) => m.included && m.device.peer == peer && m.device.state == 'ready',
  );
  Future<bool> unchanged(PoolMember member) async {
    final current = await ownedPoolMembers(handle: handle);
    return current.contains(member);
  }

  void show(OwnedTask result, PoolMember member) {
    if (result.result != null) {
      if (memberFor(result.peer) != member ||
          !jobs.any(
            (j) =>
                j.peer == result.peer &&
                j.id == result.id &&
                j.approval == result.approval &&
                (result.poolModel == null || j.poolModel == result.poolModel) &&
                j.phase == 'completed',
          )) {
        throw const FormatException();
      }
      display.show(result, allowed: () => unchanged(member));
    }
    note =
        taskStateLabel(result.phase) ?? _statuses[result.phase] ?? '请核对原设备记录。';
    startTop();
  }

  Future<void> submit(OwnedReview r) => run((n) async {
    final member = memberFor(r.peer);
    final ack = await confirmPoolTask(
      handle: handle,
      reviewId: r.reviewId,
      digest: r.digest,
    );
    if (!live(n)) {
      return;
    }
    if (ack.peer != r.peer ||
        ack.id != r.reviewId ||
        ack.poolModel != r.modelSha256 ||
        ack.approval != r.digest) {
      throw const FormatException();
    }
    review = null;
    profiles = [];
    chosen = null;
    prompt.clear();
    await load(n);
    if (live(n)) {
      show(ack, member);
    }
  });
  Future<void> act(OwnedTask task, String action) async {
    final n = epoch;
    if (action != 'sync') {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            action == 'cancel' ? '停止此任务？' : taskDeleteTitle(task.phase),
          ),
          content: Text(
            action == 'cancel' ? task.id : taskDeleteDetail(task.id),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('返回'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认操作'),
            ),
          ],
        ),
      );
      if (accepted != true || !live(n)) {
        return;
      }
    }
    await run((i) async {
      final member = memberFor(task.peer);
      if (!await display.settle(task) || !live(i) || !await unchanged(member)) {
        throw const FormatException();
      }
      if (!live(i)) return;
      final result = await switch (action) {
        'cancel' => cancelOwnedTask(
          handle: handle,
          peer: task.peer,
          id: task.id,
        ),
        'delete' => forgetOwnedTask(
          handle: handle,
          peer: task.peer,
          id: task.id,
        ),
        _ => inspectOwnedTask(handle: handle, peer: task.peer, id: task.id),
      };
      await load(i);
      if (!live(i)) {
        return;
      }
      if (result.peer != task.peer ||
          result.id != task.id ||
          result.approval != task.approval ||
          !jobs.any((j) => j.id == result.id && j.peer == task.peer)) {
        throw const FormatException();
      }
      show(result, member);
    });
  }

  Widget member(PoolMember m, PoolMember? suggested) {
    final d = m.device, o = checks[d.peer];
    final usable = candidates.contains(m),
        selected = d.peer == chosen && usable;
    final colors = Theme.of(context).colorScheme;
    final help = o?.state == 'unsupported'
        ? '请在节点上核对版本，并确认已启用算力池。'
        : availabilityHelp(o?.state ?? '');
    final status = o == null
        ? profiles.isEmpty
              ? '尚未检查'
              : '此设备没有所选模型的可核对状态'
        : o.state == 'idle'
        ? (usable ? '空闲 · ${int.parse(o.expiresUnix!) - now} 秒' : '凭证过期')
        : availabilityText(o);
    return Card(
      color: selected ? colors.primaryContainer : colors.surfaceContainerLow,
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  d.backend.startsWith('nvidia')
                      ? Icons.memory
                      : Icons.computer_outlined,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${poolTitle(m)}${m == suggested ? "  ·  推荐" : ""}',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            Text(
              '${poolBackend(d)} · ${o != null ? ownedModelLabel(o.modelSha256) : '配对模型 ${ownedModelLabel(d.modelSha256)}'} · ${d.endpoint} · ${d.device.substring(0, 12)}…',
            ),
            if (m.included)
              Text(
                '$status${o == null || o.state == "unreachable" ? "" : "  ·  ${o.latencyMs} ms"}',
                style: TextStyle(
                  color: usable ? colors.primary : colors.onSurfaceVariant,
                ),
              ),
            if (m.included && o != null && (o.state != 'idle' || usable))
              NodeMemory(reading: o),
            if (m.included && help != null)
              Text(help, style: Theme.of(context).textTheme.bodySmall),
            Wrap(
              spacing: 8,
              children: [
                if (usable)
                  FilledButton.tonalIcon(
                    key: ValueKey('choose-${d.peer}'),
                    onPressed: locked
                        ? null
                        : () => setState(() => chosen = d.peer),
                    icon: Icon(
                      selected
                          ? Icons.check_circle
                          : Icons.radio_button_unchecked,
                    ),
                    label: Text(selected ? '已选择' : '选择设备'),
                  ),
                TextButton(
                  key: ValueKey('include-${d.peer}'),
                  onPressed: locked ? null : () => edit(m, false),
                  child: Text(m.included ? '改名' : '加入算力池'),
                ),
                if (m.included)
                  TextButton(
                    onPressed: locked ? null : () => edit(m, true),
                    child: const Text('移出'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget job(OwnedTask t, PoolMember m) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Divider(),
      Text(
        '${poolTitle(m)} · ${taskStateLabel(t.phase) ?? _statuses[t.phase] ?? "待核对"}',
        style: Theme.of(context).textTheme.titleSmall,
      ),
      if (t.poolModel != null) Text('执行模型 ${ownedModelLabel(t.poolModel!)}'),
      SelectableText('${m.device.endpoint}\n${t.id}'),
      if (taskGuidance(t.phase) case final String hint)
        Text(hint, key: ValueKey('task-guidance-${t.id}')),
      Wrap(
        spacing: 8,
        children: [
          if (!['deleted', 'expired', 'cancelled', 'failed'].contains(t.phase))
            TextButton(
              key: ValueKey('sync-${t.id}'),
              onPressed: locked ? null : () => act(t, 'sync'),
              child: const Text('同步原设备'),
            ),
          if (t.phase == 'running' || t.phase == 'waiting_gpu')
            TextButton(
              onPressed: locked ? null : () => act(t, 'cancel'),
              child: const Text('停止任务'),
            ),
          if (taskDeleteLabel(t.phase) case final String title)
            TextButton(
              onPressed: locked ? null : () => act(t, 'delete'),
              child: Text(title),
            ),
        ],
      ),
    ],
  );
  List<Widget> content() {
    final r = review,
        ready = candidates,
        joined = members.where((m) => m.included).length;
    final theme = Theme.of(context).textTheme;
    final models = <String>{
      ?requiredModel,
      for (final r in profiles) r.modelSha256,
    }.toList()..sort();
    return [
      if (busy) const LinearProgressIndicator(),
      if (note != null)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(note!, key: const ValueKey('pool-message')),
        ),
      if (display.value case final a?) ...[
        Text('原设备返回', style: theme.titleMedium),
        const Text(OwnedAnswerGuard.notice),
        SelectableText(a.result!, key: const ValueKey('pool-answer')),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: () => setState(display.clear),
            child: const Text('收起回答'),
          ),
        ),
      ],
      if (r != null) ...[
        Text('核对单次授权', style: theme.titleMedium),
        SelectableText(
          '${r.destination} · ${r.backend} · ${ownedModelLabel(r.modelSha256)}\n设备指纹\n${r.device}\n模型 SHA-256\n${r.modelSha256}',
        ),
        const SizedBox(height: 10),
        Text('只发送以下问题 · 最多 ${r.outputLimit} tokens', style: theme.titleSmall),
        SelectableText(r.question!, key: const ValueKey('pool-preview')),
        Text('授权剩余 ${int.parse(r.expiresUnix) - now} 秒。确认后仅在这台设备执行，不会转给其他设备。'),
        Wrap(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: busy ? null : () => submit(r),
              child: const Text('仅批准这台设备'),
            ),
            TextButton(
              onPressed: busy ? null : () => setState(decline),
              child: const Text('返回修改'),
            ),
          ],
        ),
      ] else ...[
        Text(
          '已加入 $joined / 8  ·  当前空闲 ${ready.length}',
          style: theme.titleMedium,
        ),
        const Text('节点须单独开启 --pool。检查时只查询已加入的设备和允许的模型，不发送问题。指定模型后不自动切换，不使用积分。'),
        const SizedBox(height: 10),
        Wrap(
          spacing: 12,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilledButton.icon(
              onPressed: busy || joined == 0 ? null : check,
              icon: const Icon(Icons.sync),
              label: const Text('检查设备状态'),
            ),
            DropdownButton<String>(
              value: preferred,
              onChanged: busy
                  ? null
                  : (v) => setState(() {
                      preferred = v!;
                      chosen = null;
                    }),
              items: const [
                DropdownMenuItem(value: '', child: Text('优先低延迟')),
                DropdownMenuItem(
                  value: 'nvidia-llama.cpp',
                  child: Text('优先 NVIDIA GPU'),
                ),
                DropdownMenuItem(value: 'cpu-llama.cpp', child: Text('优先 CPU')),
              ],
            ),
          ],
        ),
        if (models.length > 1 || requiredModel != null) ...[
          Text('执行模型', style: theme.titleSmall),
          Wrap(
            spacing: 8,
            children: [
              for (final model in <String?>[null, ...models])
                ChoiceChip(
                  key: ValueKey('pool-profile-${model ?? "default"}'),
                  selected: model == requiredModel,
                  label: Text(
                    model == null ? '各设备配对模型' : ownedModelLabel(model),
                  ),
                  onSelected: locked
                      ? null
                      : (value) {
                          if (!value) return;
                          setState(() {
                            requiredModel = model;
                            chosen = null;
                            note = candidates.isEmpty
                                ? '当前选择没有空闲设备，请刷新或手动选择其他模型。'
                                : '请核对所选模型的容量，再选择设备。';
                          });
                        },
                ),
            ],
          ),
        ],
        if (members.isEmpty && !busy) const Text('请先在自有设备推理页配对。'),
        for (final m in [...ready, ...members.where((m) => !ready.contains(m))])
          member(m, ready.firstOrNull),
        if (joined > 0) ...[
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey('pool-text'),
            controller: prompt,
            readOnly: widget.extensionInput != null,
            enabled: !locked,
            minLines: 2,
            maxLines: 7,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              labelText: '单次问题',
              hintText: '只使用这里的文字，不附带聊天记录',
              border: OutlineInputBorder(),
            ),
          ),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('${utf8.encode(prompt.text).length} / 3000 字节'),
              DropdownButton<int>(
                value: limit,
                onChanged: busy ? null : (v) => setState(() => limit = v!),
                items: [
                  for (final v in [64, 128, 256, 512])
                    DropdownMenuItem(value: v, child: Text('最多 $v tokens')),
                ],
              ),
              FilledButton(
                onPressed:
                    busy ||
                        !ready.any((m) => m.device.peer == chosen) ||
                        prompt.text.trim().isEmpty ||
                        utf8.encode(prompt.text).length > 3000
                    ? null
                    : preview,
                child: const Text('预览单次分配'),
              ),
            ],
          ),
        ],
        const SizedBox(height: 16),
        Text('设备池任务', style: theme.titleMedium),
        const Text('保存原设备和任务编号。重连后手动同步，未确认的任务不会重新提交。'),
        if (jobs.isEmpty) const Text('暂无记录。'),
        for (final t in jobs)
          if (members
                  .where((m) => m.device.peer == t.peer && m.included)
                  .firstOrNull
              case final m?)
            job(t, m),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) => widget.extensionInput != null
      ? Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: hidden ? [] : content(),
        )
      : Dialog(
          insetPadding: const EdgeInsets.all(14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680, maxHeight: 790),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 10, 8, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '我的算力池',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭设备池',
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    controller: scroller,
                    padding: const EdgeInsets.fromLTRB(18, 4, 18, 22),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: hidden ? [] : content(),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
}
