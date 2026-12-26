import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'owned_path.dart';
import 'node_availability.dart';
import 'nearby_pair.dart';
import 'owned_model.dart';
import 'owned_network_link.dart';

import 'owned_task_watch.dart';
import 'owned_task_status.dart';
import 'owned_answer_guard.dart';
import 'owned_pool.dart';
import 'owned_run_dialog.dart';
import 'virtual_project_dialog.dart';
import 'src/rust/api/host.dart' show BridgeError, WorkspaceView;
import 'studio_routing.dart' show ModelNeed;
import 'src/rust/api/owned_node.dart';

/// A separate explicit destination. Local chat and TXT never call this transport.
class OwnedNodePanel extends StatefulWidget {
  const OwnedNodePanel({
    super.key,
    required this.handle,
    this.onChat,
    this.workspaces = const [],
    this.toWorkspaceDraft,
  });
  final List<WorkspaceView> workspaces;
  final bool Function(String)? toWorkspaceDraft;
  final String handle;
  final ValueChanged<OwnedDevice>? onChat;
  @override
  State<OwnedNodePanel> createState() => _OwnedNodePanelState();
}

enum _TaskAction { read, cancel, delete }

enum _ReviewSource { file, paste, question }

String _identityProblem(Object e) => switch (e is BridgeError ? e.code : '') {
  'OWNED_CHECK_TIMEOUT' => '设备核对超时。请确认设备已唤醒、网络可用，再手动核对。',
  'OWNED_CHECK_CONNECT' =>
    '未能建立可信连接。请检查节点是否运行、两端网络和地址端口是否仍然匹配。若节点换了证书，请先在原设备上核对指纹。',
  'OWNED_CHECK_INTERRUPTED' => '读取设备信息时连接中断。请在网络恢复后重新核对。',
  'OWNED_CHECK_BUSY' => '节点暂时无法响应。请稍后手动核对。',
  'OWNED_CHECK_PROTOCOL' => '节点接口或响应格式不匹配。请核对个人节点版本与地址。',
  'OWNED_CHECK_MODEL' => '节点的模型、推理后端或上下文规格与配对要求不一致。请在原设备上检查配置。',
  'OWNED_CHECK_IDENTITY' => '设备身份与原配对不符。请停止发送，先在原设备上逐字核对指纹。',
  'OWNED_CHECK_SERVICE' => '节点未正常响应。请在原设备上检查个人节点服务状态。',
  'OWNED_DENIED' => '设备已拒绝本次访问，本机配对已失效。需要继续使用时，请在原设备上生成新的配对文件。',
  'OWNED_STORAGE' => '本机无法核对配对记录。请检查存储空间和应用目录权限。',
  'OWNED_INVALID' => '本机配对地址或证书无效。请检查原设备提供的配对资料。',
  _ => '未能确认原配对状态。请重新选择设备并核对。',
};

class _OwnedNodePanelState extends State<OwnedNodePanel>
    with WidgetsBindingObserver {
  final offer = TextEditingController(), question = TextEditingController();
  List<OwnedDevice> devices = [];
  List<OwnedTask> tasks = [];
  OwnedDevice? selected;
  OwnedReview? review;
  late final display = OwnedAnswerGuard(
    read: (peer, id) => inspectOwnedTask(handle: handle, peer: peer, id: id),
    onHidden: (reason) {
      if (mounted && expanded) setState(() => message = reason);
    },
  );
  String? message;
  String? checkNote;
  PoolObservation? readiness;
  bool checked = false;
  Timer? freshness;

  void forgetCheck() {
    freshness?.cancel();
    checkNote = null;
    readiness = null;
    checked = false;
  }

  bool busy = false, expanded = false;
  late final watch = OwnedTaskWatch(
    read: (peer, id) => inspectOwnedTask(handle: handle, peer: peer, id: id),
    onReceipt: (item) {
      if (!mounted || !expanded || selected?.peer != item.peer) return;
      setState(() {
        tasks = [
          for (final row in tasks)
            if (row.id == item.id)
              OwnedTask(
                id: item.id,
                peer: item.peer,
                approval: item.approval,
                phase: item.phase,
              )
            else
              row,
        ];
        message = watchStatus(item);
        if (item.phase == 'completed') {
          try {
            display.show(item);
          } on FormatException {
            message = OwnedAnswerGuard.changed;
          }
        }
      });
    },
    onError: (error, delay) {
      if (!mounted || !expanded) return;
      setState(() {
        display.clear();
        message = delay == null
            ? describe(error)
            : '连接中断，${delay.inSeconds} 秒后重连。只查询原任务，不重发问题。';
      });
    },
  );
  String watchStatus(OwnedTask item) {
    if (watch.id != null) return '${label(item.phase)}，正在自动查询。';
    if (item.phase == 'running' ||
        item.phase == 'waiting_gpu' ||
        item.phase == 'cancelling') {
      return '已停止自动查询。任务仍在设备上，可手动查询。';
    }
    return label(item.phase);
  }

  void follow(OwnedTask row) {
    if (busy ||
        review != null ||
        selected?.peer != row.peer ||
        selected?.state != 'ready' ||
        !expanded) {
      return;
    }
    setState(() {
      display.clear();
      expiry?.cancel();
      if (watch.id == row.id) {
        watch.stop();
        message = '已停止自动查询，不影响设备上的任务。';
      } else {
        message = '正在查询原任务，断线时会自动重连。';
        watch.start(row);
      }
    });
  }

  Timer? expiry;
  int epoch = 0;
  String get handle => widget.handle;
  bool live(int ticket) => mounted && expanded && epoch == ticket;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    offer.dispose();
    question.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        reset();
        expanded = false;
      });
    }
  }

  List<NearbyNode> nearby = [];
  NearbyRequest? pendingPair;
  int searchId = 0;
  bool searching = false;
  String? discoveryHint;

  Future<void> discover() async {
    if (!expanded ||
        searching ||
        Theme.of(context).platform != TargetPlatform.macOS) {
      return;
    }
    final id = ++searchId;
    setState(() {
      searching = true;
      nearby = [];
      discoveryHint = null;
    });
    try {
      final result = await NearbyNode.browse();
      if (!mounted || searchId != id) return;
      setState(() {
        nearby = result;
        if (result.isEmpty) {
          discoveryHint = '在 Ubuntu 应用菜单打开“Orange Agent 配对”，然后刷新。';
        }
      });
    } catch (_) {
      if (mounted && searchId == id) {
        setState(() => discoveryHint = '无法查找设备，请检查本地网络权限，或使用配对文件。');
      }
    } finally {
      if (mounted && searchId == id) setState(() => searching = false);
    }
  }

  Future<void> requestNearby(NearbyNode node) => run((ticket) async {
    if (review != null ||
        !nearby.contains(node) ||
        devices.any((d) => d.device == node.device)) {
      return;
    }
    final request = NearbyRequest(node);
    setState(() => pendingPair = request);
    String? payload;
    try {
      payload = await request.receive().timeout(const Duration(seconds: 58));
    } catch (_) {
      if (live(ticket)) {
        setState(() => message = '配对窗口已关闭或连接失败。请在 Ubuntu 重新打开后刷新。');
      }
      return;
    } finally {
      request.cancel();
      if (live(ticket)) {
        setState(() {
          pendingPair = null;
          nearby.remove(node);
        });
      }
    }
    if (!live(ticket)) return;
    if (payload == null) {
      setState(() => message = '对方已拒绝，或等待同意超时。');
      return;
    }
    final pair = await reviewOwnedModelPair(handle: handle, offerJson: payload);
    if (!live(ticket) || !node.accepts(pair)) {
      await discard(pair.reviewId);
      if (live(ticket)) setState(() => message = '设备或模型发生变化，已停止配对。');
      return;
    }
    await confirmOwnedAction(
      handle: handle,
      reviewId: pair.reviewId,
      digest: pair.digest,
    );
    if (!live(ticket)) return;
    await load(ticket, pair.peer);
    if (live(ticket)) {
      setState(
        () => message = selected?.state == 'ready'
            ? '配对成功。现在可以向这台设备提问。'
            : '配对状态待核对。',
      );
    }
  });

  void reset() {
    searchId++;
    searching = false;
    nearby = [];
    pendingPair?.cancel();
    pendingPair = null;
    discoveryHint = null;
    watch.stop();
    forgetCheck();
    ++epoch;
    busy = false;
    expiry?.cancel();
    final r = review;
    if (r != null) unawaited(discard(r.reviewId));
    offer.clear();
    question.clear();
    tasks = [];
    devices = [];
    selected = null;
    review = null;
    display.clear();
    message = null;
  }

  Future<void> discard(String id) async {
    try {
      await discardOwnedReview(handle: handle, reviewId: id);
    } catch (_) {
      // Only an in-memory review can be discarded. No dispatch on failure.
      if (mounted && review?.reviewId == id) {
        setState(() => message = '本机预览未能清除，请关闭后重新打开。');
      }
    }
  }

  String describe(Object e) => switch (e is BridgeError ? e.code : '') {
    'NETWORK_AUTH_CHANGED' => '跨网授权失效，未切换设备。请核对原登记。',
    'NETWORK_OFFLINE' || 'NETWORK_LINK_PENDING' => '跨网连接尚不可用，请核对中继。未重发任务。',
    'OWNED_INVALID' => '请核对配对信息、证书和问题长度。仅支持指定的本机或私有 IPv4 地址。',
    'TEXT_LOCAL_ONLY' => ModelNeed.privateNotice,
    'OWNED_CHANGED' => '原授权或记录已变化，请重新核对。',
    'OWNED_DENIED' => '配对码或访问许可无效，请核对原设备。',
    'OWNED_NOT_FOUND' => '未查到原操作。不会自动重新发送。',
    'OWNED_STORAGE' => '本机无法保存或核对操作记录。',
    _ => '结果未确认，请查询原操作。不会自动重发或切换设备。',
  };

  Future<void> load(int ticket, String? peer) async {
    final all = await listOwnedDevices(handle: handle);
    if (!live(ticket)) return;
    final device = all.where((d) => d.peer == peer).firstOrNull;
    final history = device?.state == 'ready'
        ? await listOwnedTasks(handle: handle, peer: device!.peer)
        : <OwnedTask>[];
    if (!live(ticket)) return;
    setState(() {
      if (selected?.peer != device?.peer || device?.state != 'ready') {
        question.clear();
      }
      devices = all;
      selected = device;
      tasks = history;
    });
  }

  Future<void> run(Future<void> Function(int) action) async {
    if (busy || !expanded) return;
    watch.stop();
    final ticket = ++epoch;
    setState(() {
      forgetCheck();
      busy = true;
      message = null;
      display.clear();
    });
    try {
      await action(ticket);
    } catch (e) {
      if (live(ticket)) {
        setState(() {
          forgetCheck();
          message = describe(e);
        });
        try {
          await load(ticket, selected?.peer);
        } catch (_) {
          if (live(ticket)) {
            setState(() {
              devices = [];
              question.clear();
              forgetCheck();
              tasks = [];
              selected = null;
              message = '无法读取本机记录，请重新打开面板。';
            });
          }
        }
      }
    } finally {
      if (live(ticket)) setState(() => busy = false);
    }
  }

  Future<void> checkReadiness(OwnedDevice device) => run((ticket) async {
    setState(() => checkNote = '正在检查所选设备的可用性…');
    final info = await inspectOwnedReadiness(handle: handle, peer: device.peer);
    if (!live(ticket)) return;
    await load(ticket, device.peer);
    if (!live(ticket)) return;
    if (selected != device ||
        info.peer != device.peer ||
        info.expiresUnix != null) {
      setState(() => checkNote = '设备已变化，请重新选择。');
      return;
    }
    final help = availabilityHelp(info.state);
    setState(() {
      checked = info.state == 'idle';
      readiness = info;
      checkNote = [
        '${ownedModelLabel(device.modelSha256)} · ${availabilityText(info)}',
        ?help,
        if (info.state == 'unsupported') '请使用支持可用性检查的个人节点。',
        if (checked) '检查结果只反映当前状态，未预留资源。',
      ].join('\n');
    });
    freshness = Timer(const Duration(seconds: 30), () {
      if (live(ticket)) setState(forgetCheck);
    });
  });

  Future<void> checkDevice(OwnedDevice device) => run((ticket) async {
    setState(() => checkNote = '正在核对所选设备的身份与配置…');
    final clock = Stopwatch()..start();
    OwnedDevice? verified;
    String? issue;
    try {
      verified = await inspectOwnedDevice(handle: handle, peer: device.peer);
    } catch (error) {
      issue = _identityProblem(error);
    }
    clock.stop();
    if (!live(ticket)) return;
    await load(ticket, device.peer);
    if (!live(ticket)) return;
    final current = selected;
    final matches =
        verified != null &&
        current != null &&
        current.peer == device.peer &&
        verified.peer == device.peer &&
        current.device == device.device &&
        verified.device == device.device &&
        current.endpoint == device.endpoint &&
        verified.endpoint == device.endpoint &&
        current.backend == device.backend &&
        verified.backend == device.backend &&
        current.modelSha256 == device.modelSha256 &&
        verified.modelSha256 == device.modelSha256 &&
        current.state == verified.state;
    setState(() {
      checked = matches && current.state == 'ready';
      checkNote =
          issue ??
          (checked
              ? '已核对设备身份。\n${backend(device.backend)} · 模型与上下文规格匹配 · 本次核对耗时 ${clock.elapsedMilliseconds} ms。可单独检查此设备的可用性。'
              : matches && current.state == 'revoke_required'
              ? '原设备仍保留配对。请再次点击“撤销配对”完成撤销，期间不可提交任务。'
              : '设备信息已变化。请重新选择并核对。');
    });
    freshness = Timer(const Duration(minutes: 1), () {
      if (live(ticket)) setState(forgetCheck);
    });
  });

  void deadline(String? unix, VoidCallback hide) {
    expiry?.cancel();
    final instant = int.tryParse(unix ?? '') ?? 0;
    final remaining = instant * 1000 - DateTime.now().millisecondsSinceEpoch;
    expiry = Timer(Duration(milliseconds: remaining.clamp(0, 120000)), () {
      if (mounted) setState(hide);
    });
  }

  Future<void> preview(_ReviewSource source) => run((ticket) async {
    final pairing = source != _ReviewSource.question;
    String? snapshot;
    if (source == _ReviewSource.file) {
      try {
        snapshot = await const MethodChannel('orange_agent/platform')
            .invokeMethod<String>('chooseOwnedPair');
      } catch (_) {
        if (live(ticket)) {
          setState(
            () => message = '无法读取配对文件。请选择本机仅本人可读的 pair.json 原件，最多 20,000 字节。',
          );
        }
        return;
      }
      if (snapshot == null || !live(ticket)) return;
    }
    final raw = snapshot ?? offer.text;
    if (pairing) offer.clear();
    final request = pairing
        ? await reviewOwnedModelPair(handle: handle, offerJson: raw)
        : await reviewOwnedText(
            handle: handle,
            peer: selected!.peer,
            text: question.text,
          );
    if (!live(ticket)) {
      await discard(request.reviewId);
      return;
    }
    if (pairing && (request.question != null || request.outputLimit != null)) {
      await discard(request.reviewId);
      throw const FormatException('Unexpected text approval');
    }
    if (!pairing &&
        (request.device != selected?.device ||
            request.backend != selected?.backend ||
            request.modelSha256 != selected?.modelSha256 ||
            request.question != question.text ||
            request.peer != selected?.peer)) {
      await discard(request.reviewId);
      throw const FormatException('Mismatched review');
    }
    setState(() {
      review = request;
      offer.clear();
      deadline(request.expiresUnix, () {
        if (review?.reviewId == request.reviewId) {
          decline();
          message = '预览已过期，请重新核对。';
        }
      });
    });
  });

  void decline() {
    final r = review;
    if (r != null) unawaited(discard(r.reviewId));
    review = null;
    expiry?.cancel();
    message = '已放弃本次请求，未联网。';
  }

  Future<void> send() => run((ticket) async {
    final r = review!;
    expiry?.cancel();
    setState(() {
      review = null;
      question.clear();
    });
    await confirmOwnedAction(
      handle: handle,
      reviewId: r.reviewId,
      digest: r.digest,
    );
    if (!live(ticket)) return;
    await load(ticket, r.peer);
    if (live(ticket)) {
      setState(
        () => message = r.question == null
            ? '配对成功。发送任务前请再次核对。'
            : '已提交到所选设备，请查询原任务。',
      );
    }
  });

  Future<bool> confirm(String title, String body) async {
    setState(watch.stop);
    final before = epoch;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    return ok == true && live(before);
  }

  Future<void> revoke(OwnedDevice d) async {
    if (!await confirm('撤销本机与这台设备的配对？', '停止此配对的任务，并清除设备上的对应回答。')) return;
    await run((ticket) async {
      question.clear();
      await revokeOwnedDevice(handle: handle, peer: d.peer);
      if (!live(ticket)) return;
      await load(ticket, null);
      if (live(ticket)) setState(() => message = '已撤销设备配对。');
    });
  }

  Future<void> act(OwnedTask row, _TaskAction action) async {
    if (action == _TaskAction.delete &&
        !await confirm(taskDeleteTitle(row.phase), taskDeleteDetail(row.id))) {
      return;
    }
    await run((ticket) async {
      if (!await display.settle(row)) throw const FormatException();
      if (!live(ticket) || selected?.peer != row.peer) return;
      final r = await switch (action) {
        _TaskAction.read => inspectOwnedTask(
          handle: handle,
          peer: row.peer,
          id: row.id,
        ),
        _TaskAction.cancel => cancelOwnedTask(
          handle: handle,
          peer: row.peer,
          id: row.id,
        ),
        _TaskAction.delete => forgetOwnedTask(
          handle: handle,
          peer: row.peer,
          id: row.id,
        ),
      };
      if (!live(ticket)) return;
      if (r.id != row.id ||
          r.peer != selected?.peer ||
          r.approval != row.approval) {
        throw const FormatException('Unexpected receipt');
      }
      await load(ticket, row.peer);
      if (live(ticket)) {
        setState(() {
          if (action == _TaskAction.read && r.phase == 'completed') {
            if (!tasks.any(
              (item) =>
                  item.id == r.id &&
                  item.peer == r.peer &&
                  item.approval == r.approval &&
                  item.phase == 'completed',
            )) {
              throw const FormatException();
            }
            display.show(r);
          }
          message = label(r.phase);
        });
      }
    });
  }

  String backend(String value) => switch (value) {
    'cpu-llama.cpp' => 'CPU',
    'nvidia-llama.cpp' => 'NVIDIA GPU',
    _ => '未识别的后端',
  };

  String label(String state) =>
      taskStateLabel(state) ??
      switch (state) {
        'pairing' => '等待核对配对',
        'ready' => '已配对',
        'revoking' => '撤销结果待核对',
        'revoke_required' => '仍需撤销',
        'waiting_gpu' => '等待显卡释放',
        'running' => '推理中',
        'cancelling' => '等待停止',
        'completed' => '回答已就绪',
        'failed' => '任务失败',
        'deleted' => '回答已删除',
        'expired' => '回答已过期',
        'cancelled' => '已停止',
        _ => '状态待核对',
      };

  @override
  Widget build(BuildContext context) {
    final r = review, d = selected;
    final locked = r != null || busy;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextButton.icon(
              onPressed: () {
                setState(() {
                  expanded = !expanded;
                  reset();
                });
                if (expanded) {
                  unawaited(run((ticket) => load(ticket, null)));
                  unawaited(discover());
                }
              },
              icon: Icon(expanded ? Icons.expand_less : Icons.devices_outlined),
              label: const Text('自有设备推理'),
            ),
            if (expanded) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  onPressed: locked
                      ? null
                      : () => run((ticket) async {
                          await showDialog<void>(
                            context: context,
                            builder: (_) => OwnedPool(handle: handle),
                          );
                          if (live(ticket)) {
                            await load(ticket, selected?.peer);
                          }
                        }),
                  icon: const Icon(Icons.hub_outlined),
                  label: const Text('我的算力池'),
                ),
              ),
              const Text('在这里管理配对和设备。问答请在“项目与会话”选择模型。自有设备不使用积分。'),
              const SizedBox(height: 12),
              if (r == null) ...[
                if (Theme.of(context).platform == TargetPlatform.macOS) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          searching ? '正在查找附近设备…' : '附近的设备',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                      ),
                      IconButton(
                        tooltip: '刷新附近设备',
                        onPressed: busy || searching ? null : discover,
                        icon: const Icon(Icons.refresh),
                      ),
                    ],
                  ),
                  if (pendingPair case final pending?)
                    Text(
                      '等待 Ubuntu 同意 · ${pending.label}\n两端标识应一致。无需输入，请保持此窗口打开。',
                    )
                  else ...[
                    if (discoveryHint != null) Text(discoveryHint!),
                    for (final node in nearby)
                      if (!devices.any((d) => d.device == node.device))
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.computer),
                          title: Text(
                            'Ubuntu · ${ownedModelLabel(node.model)}',
                          ),
                          subtitle: Text(
                            '${node.ip} · ${node.device.substring(0, 12)}',
                          ),
                          trailing: FilledButton(
                            onPressed: busy ? null : () => requestNearby(node),
                            child: const Text('请求连接'),
                          ),
                        ),
                  ],
                  const Divider(),
                  const Text('也可手动配对。配对文件含一次性凭据，请勿分享。'),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      key: const ValueKey('owned-pair-file'),
                      onPressed: busy
                          ? null
                          : () => preview(_ReviewSource.file),
                      icon: const Icon(Icons.file_open_outlined),
                      label: const Text('选择 pair.json'),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                TextField(
                  controller: offer,
                  enabled: !busy,
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '粘贴设备生成的 pair.json',
                    border: OutlineInputBorder(),
                  ),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton(
                    onPressed: busy ? null : () => preview(_ReviewSource.paste),
                    child: const Text('本机核对配对信息'),
                  ),
                ),
              ],
              if (devices.isNotEmpty && r == null) ...[
                for (final item in devices)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    selected: item.peer == d?.peer,
                    leading: const Icon(Icons.computer),
                    title: Text(item.endpoint),
                    subtitle: Text(
                      '${label(item.state)} · ${backend(item.backend)} · ${ownedModelLabel(item.modelSha256)} · ${item.device.substring(0, 12)}…',
                    ),
                    onTap: locked
                        ? null
                        : () => run((ticket) async {
                            question.clear();
                            offer.clear();
                            await load(ticket, item.peer);
                          }),
                  ),
              ],
              if (checkNote case final note?)
                Semantics(
                  liveRegion: true,
                  child: ListTile(
                    key: const ValueKey('owned-identity-report'),
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      checked ? Icons.verified_outlined : Icons.info_outline,
                    ),
                    title: Text(note),
                    subtitle: const Text('仅核对所选设备，不发送问题或文件，不切换设备。'),
                  ),
                ),
              if (readiness case final sample?) NodeMemory(reading: sample),
              if (d != null && r == null) ...[
                SelectableText('设备指纹 SHA-256\n${d.device}'),
                if (d.state == 'ready')
                  OwnedNetworkLink(
                    key: ValueKey((handle, d.peer)),
                    handle: handle,
                    peer: d.peer,
                    busy: busy,
                    run: run,
                  ),
                Wrap(
                  spacing: 10,
                  children: [
                    TextButton(
                      onPressed: busy ? null : () => checkDevice(d),
                      child: const Text('联网核对设备'),
                    ),
                    if (d.state == 'ready')
                      OutlinedButton.icon(
                        key: const ValueKey('owned-check-readiness'),
                        onPressed: busy ? null : () => checkReadiness(d),
                        icon: const Icon(Icons.speed_outlined),
                        label: const Text('检查可用性'),
                      ),
                    if (d.state == 'ready')
                      OutlinedButton.icon(
                        onPressed: busy
                            ? null
                            : () => showDialog<void>(
                                context: context,
                                barrierDismissible: false,
                                builder: (_) => OwnedRunDialog(
                                  handle: handle,
                                  device: d,
                                  toWorkspaceDraft: widget.toWorkspaceDraft,
                                ),
                              ),
                        icon: const Icon(Icons.schedule),
                        label: const Text('设备计划任务'),
                      ),
                    if (d.state == 'ready')
                      OutlinedButton.icon(
                        onPressed: busy
                            ? null
                            : () => showDialog<void>(
                                context: context,
                                barrierDismissible: false,
                                builder: (_) => VirtualProjectDialog(
                                  handle: handle,
                                  device: d,
                                  folders: widget.workspaces,
                                ),
                              ),
                        icon: const Icon(Icons.folder_copy_outlined),
                        label: const Text('隔离工作区'),
                      ),
                    if (d.state != 'revoking')
                      TextButton(
                        onPressed: busy ? null : () => revoke(d),
                        child: const Text('撤销配对'),
                      ),
                  ],
                ),
                if (d.state == 'ready' && widget.onChat != null)
                  FilledButton.icon(
                    onPressed: busy ? null : () => widget.onChat!(d),
                    icon: const Icon(Icons.chat_outlined),
                    label: const Text('在项目与会话中使用'),
                  )
                else if (d.state == 'ready') ...[
                  TextField(
                    controller: question,
                    minLines: 2,
                    maxLines: 6,
                    enabled: !busy,
                    decoration: const InputDecoration(
                      labelText: '只发送本次问题，最多 3000 个 UTF-8 字节',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.tonal(
                      onPressed: busy
                          ? null
                          : () => preview(_ReviewSource.question),
                      child: const Text('预览发送内容'),
                    ),
                  ),
                ],
              ],
              if (r != null) ...[
                SelectableText(
                  '接收设备  ${r.destination}\n处理位置  ${backend(r.backend)}\n模型  ${ownedModelLabel(r.modelSha256)}\n设备指纹  ${r.device}\n模型摘要  ${r.modelSha256}',
                ),
                if (r.question == null)
                  const Text('请与设备上显示的指纹逐字核对。确认后建立连接并将私有访问凭据保存在本机。本次不发送问题。')
                else ...[
                  const Text(
                    '用途为一次文本问答。仅向该设备发送下方文本，回答最多保留 24 小时。不传工作区、记忆或聊天历史。',
                  ),
                  SelectableText(r.question!),
                ],
                Wrap(
                  spacing: 12,
                  children: [
                    FilledButton(
                      onPressed: busy ? null : send,
                      child: Text(r.question == null ? '确认联网配对' : '仅批准本次发送'),
                    ),
                    TextButton(
                      onPressed: busy ? null : () => setState(decline),
                      child: const Text('放弃'),
                    ),
                  ],
                ),
              ],
              if (busy) const LinearProgressIndicator(),
              if (message != null) Text(message!),
              if (display.value case final answer?) ...[
                const Text(OwnedAnswerGuard.notice),
                SelectableText(
                  '${answer.id}\n${answer.result}',
                  key: const ValueKey('device-answer'),
                ),
                TextButton(
                  onPressed: () => setState(display.clear),
                  child: const Text('收起回答'),
                ),
              ],
              if (r == null && tasks.isNotEmpty) ...[
                const Divider(),
                const Text('最近任务 · 选择自动查询后，仅重连原设备。收起面板或切到后台即停止。'),
                for (final row in tasks) ...[
                  if (taskGuidance(row.phase) case final String hint)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Text(
                        hint,
                        key: ValueKey('task-guidance-${row.id}'),
                      ),
                    ),
                  Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      SelectableText('${label(row.phase)} · ${row.id}'),
                      if (row.phase != 'deleted')
                        TextButton(
                          key: ValueKey('owned-query-${row.id}'),
                          onPressed: busy
                              ? null
                              : () => act(row, _TaskAction.read),
                          child: const Text('查询原任务'),
                        ),
                      if ([
                        'waiting_gpu',
                        'running',
                        'cancelling',
                        'unconfirmed',
                        'cancel_pending',
                        'delete_pending',
                      ].contains(row.phase))
                        TextButton.icon(
                          onPressed: busy ? null : () => follow(row),
                          icon: Icon(
                            watch.id == row.id
                                ? Icons.pause_circle_outline
                                : Icons.sync,
                          ),
                          label: Text(
                            watch.id == row.id ? '停止自动查询' : '自动查询并重连',
                          ),
                        ),
                      if (row.phase == 'running' || row.phase == 'waiting_gpu')
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => act(row, _TaskAction.cancel),
                          child: const Text('取消推理'),
                        ),
                      if (taskDeleteLabel(row.phase) case final String title)
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => act(row, _TaskAction.delete),
                          child: Text(title),
                        ),
                    ],
                  ),
                ],
              ],
            ],
          ],
        ),
      ),
    );
  }
}
