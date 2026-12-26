import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'owned_path.dart';
import 'owned_model.dart';

import 'chat_gateway.dart';
import 'chat_reference.dart';
import 'chat_routes.dart';
import 'owned_task_watch.dart';
import 'owned_task_status.dart';
import 'personal_navigation.dart';
import 'personal_identity.dart' show SharedTaskSource;
import 'src/rust/api/gateway.dart' show TextRoute;
import 'src/rust/api/host.dart' show BridgeError;
import 'studio_routing.dart' show ModelNeed;
import 'src/rust/api/owned_node.dart';

class ChatPanel extends StatefulWidget {
  const ChatPanel({
    super.key,
    required this.gateway,
    this.memory,
    this.knowledge,
    this.toMemory,
    this.onSharedTask,
  });
  final ChatReference? Function()? memory, knowledge;
  final ChatGateway gateway;
  final void Function(SharedTaskSource source, bool codex)? onSharedTask;
  final bool Function(String question, String answer)? toMemory;
  @override
  State<ChatPanel> createState() => _ChatPanelState();
}

class _ChatPanelState extends State<ChatPanel> with WidgetsBindingObserver {
  final draft = TextEditingController();
  final turns = <ChatTurn>[];
  final end = GlobalKey();
  List<OwnedDevice> devices = [];
  TextRoute? managed;
  Future<void> refreshModel() async {
    final ticket = generation;
    try {
      final routes = await api.routes();
      if (!live(ticket)) return;
      setState(
        () =>
            managed = routes.where((r) => r.location == 'managed').firstOrNull,
      );
    } catch (_) {
      // The pairing database may be unavailable. The active private connection is
      // independently checked just before dispatch.
      if (live(ticket)) setState(() => managed = null);
    }
  }

  OwnedDevice? selected;
  OwnedReview? review;
  ChatInput? input;
  String? modelId, localId, notice;
  String protocol = 'chat_completions';
  bool codex = false;
  int limit = 256;
  Timer? expiry, reviewExpiry, sourceCheck;
  ChatReference? reference;
  bool cancelling = false, compact = false;
  List<String> excerpts = const [];

  Future<void> attach(ChatReference? ref) async {
    if (locked || codex || selected != null || turns.isNotEmpty) return;
    if (ref == null) {
      setState(() => notice = '请先在记忆或知识库中打开一条已授权的内容。');
      return;
    }
    if (utf8.encode(ref.text).length > 3000) {
      setState(() => notice = '资料超过 3000 字节，请先在个人记忆中选段或选择更短的知识片段。');
      return;
    }
    final ticket = ++generation;
    setState(() => busy = true);
    final ok = await ref.valid();
    if (!live(ticket)) return;
    setState(() {
      busy = false;
      if (ok) {
        reference = ref;
        notice = null;
      } else {
        notice = '资料已变化或授权失效，请重新打开。';
      }
    });
    if (ok) monitor(ref);
  }

  void monitor(ChatReference ref) {
    sourceCheck?.cancel();
    sourceCheck = Timer(const Duration(seconds: 2), () async {
      if (!mounted || reference != ref) return;
      final ok = await ref.valid();
      if (!mounted || reference != ref) return;
      if (!ok) {
        invalidSource();
        return;
      }
      monitor(ref);
    });
  }

  void invalidSource() {
    setState(() {
      reset();
      notice = '引用内容或权限已变化，本页对话已清除。';
    });
  }

  int generation = 0;
  bool busy = false, history = true, submitted = false;
  ChatGateway get api => widget.gateway;
  bool get locked => busy || review != null;
  bool live(int ticket) => mounted && ticket == generation;

  late final OwnedTaskWatch watch = OwnedTaskWatch(
    read: (peer, id) => api.lookup(peer, id),
    onError: (error, delay) {
      if (!mounted) return;
      if (delay != null) {
        setState(() => notice = '设备连接中断，${delay.inSeconds} 秒后只查询原任务。');
      } else {
        fail(error);
      }
    },
    onReceipt: (row) {
      if (!mounted ||
          row.peer != selected?.peer ||
          row.id != review?.reviewId) {
        return;
      }
      if (watch.id != null) return;
      if (row.phase == 'completed' &&
          row.result != null &&
          ChatGateway.validUntil(row.expiresUnix)) {
        complete(
          ChatTurn(row.peer, input!.question, row.result!, receipt: row),
        );
      } else {
        setState(() {
          busy = false;
          submitted = false;
          review = null;
          input = null;
          cancelling = false;
          notice = row.phase == 'cancelled'
              ? '设备已确认取消。'
              : taskGuidance(row.phase) ?? '未取得完整回答，请在自有设备页查询原任务。';
        });
      }
    },
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    refresh();
  }

  Future<void> refresh() async {
    final ticket = generation;
    unawaited(refreshModel());
    try {
      final rows = await api.devices();
      if (!live(ticket)) return;
      setState(() => devices = rows);
    } catch (_) {
      if (live(ticket)) setState(() => notice = '无法读取本机配对记录，本机对话仍可使用。');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    draft.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        reset();
        devices = [];
        managed = null;
      });
    } else {
      refresh();
    }
  }

  Future<void> release({String? local, String? pending}) async {
    try {
      if (local != null) await api.cancelLocal(local);
      if (pending != null) await api.discard(pending);
    } catch (_) {
      // A completed operation may already have consumed this one-use ticket.
      // Never publish its output or infer that a device operation was stopped.
    }
  }

  void reset([OwnedDevice? device]) {
    generation++;
    expiry?.cancel();
    sourceCheck?.cancel();
    reference = null;
    cancelling = false;
    reviewExpiry?.cancel();
    watch.stop();
    unawaited(
      release(local: localId, pending: submitted ? null : review?.reviewId),
    );
    turns.clear();
    excerpts = const [];
    compact = false;
    draft.clear();
    modelId = null;
    localId = null;
    review = null;
    input = null;
    selected = device;
    notice = null;
    busy = false;
    submitted = false;
    codex = false;
    history = device == null;
  }

  void fail(Object error) {
    final code = error is BridgeError ? error.code : '';
    final remote = selected != null;
    final sent = submitted;
    final pending = review;
    watch.stop();
    reviewExpiry?.cancel();
    if (pending != null && !sent) unawaited(release(pending: pending.reviewId));
    setState(() {
      if ((remote && code != 'TEXT_LOCAL_ONLY') ||
          code == 'CHAT_MODEL_CHANGED') {
        reset();
        if (remote) devices = [];
        if (code == 'CHAT_MODEL_CHANGED') {
          managed = null;
          unawaited(refreshModel());
        }
      }
      busy = false;
      input = null;
      localId = null;
      notice = sent
          ? '远程结果未确认。请到自有设备页查询原任务，不会自动重发。'
          : error is FormatException
          ? error.message
          : switch (code) {
              'CODEX_UNAVAILABLE' =>
                '没有找到已核验的 Codex 预览程序。请检查开发配置，或手动切回 Orange。',
              'CODEX_UNCONFIRMED' => 'Codex 未返回可核对的结果。本轮已停止，未重复发送。',
              'TEXT_LOCAL_ONLY' => ModelNeed.privateNotice,
              'CHAT_LIMIT' => '上下文太长，请缩短问题或关闭引用。',
              'CHAT_MODEL_CHANGED' => '本机模型已变化，上轮对话已清除。',
              'MODEL_CAPABILITY_UNAVAILABLE' =>
                '代码模型可用于项目纯文本会话和 TXT 问答。临时对话请切换到通用模型。',
              'ROUTE_BUSY' => '模型繁忙，请稍后再试。',
              'ROUTE_BUDGET' => '模型返回的用量超出上限，本次结果未采用。',
              'ROUTE_PROTOCOL' || 'ROUTE_CHANGED' => '协议或模型不匹配，请核对当前服务。',
              'CHAT_UNCONFIRMED' => '模型没有返回完整回答，请核对本机服务。',
              'OWNED_DENIED' => '配对已失效，本机显示的远程内容已清除。',
              _ => remote ? '设备核对失败。请重新检查配对和历史回答。' : '请在模型页启动本机通用模型，再发送问题。',
            };
    });
    if (remote) unawaited(refresh());
  }

  void complete(ChatTurn turn) {
    final count = input!.history.length, omitted = input!.omitted;
    setState(() {
      excerpts = input!.excerpts;
      turns.add(turn);
      if (turns.length > 20) turns.removeAt(0);
      draft.clear();
      localId = null;
      input = null;
      review = null;
      submitted = false;
      busy = false;
      notice =
          '本轮引用 $count 轮${excerpts.isEmpty ? "" : "，另摘录 ${excerpts.length} 轮"}${omitted == 0 ? "" : "，未引用之前的 $omitted 轮"}。';
      if (turn.receipt != null) {
        expiry ??= Timer(const Duration(minutes: 2), () {
          if (mounted) {
            setState(() {
              reset();
              notice = '已清除本机显示的远程对话。可在自有设备页查询原任务。';
            });
          }
        });
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final anchor = end.currentContext;
      if (anchor != null && anchor.mounted) {
        Scrollable.ensureVisible(anchor, alignment: 1);
      }
    });
  }

  Future<void> send() async {
    if (locked || draft.text.trim().isEmpty) return;
    final ticket = ++generation;
    final device = selected;
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      if (device == null) {
        final model = await api.localModel();
        if (!live(ticket)) return;
        if ((modelId != null && modelId != model.modelId) ||
            (managed != null && managed!.identity != model.modelId)) {
          throw const BridgeError(
            code: 'CHAT_MODEL_CHANGED',
            correlationId: 'local',
          );
        }
        modelId = model.modelId;
        final value = ChatInput.compose(
          model.modelId,
          turns,
          draft.text,
          remote: false,
          localReference: codex ? null : reference?.text,
          compact: !codex && compact,
          includeHistory: !codex && history,
        );
        input = value;
        final ref = reference;
        if (ref != null && !await ref.valid()) {
          if (live(ticket)) invalidSource();
          return;
        }
        if (!live(ticket)) return;
        final id = await api.prepareLocal();
        if (!live(ticket)) {
          await release(local: id);
          return;
        }
        setState(() => localId = id);
        final reply = codex
            ? await api.codexLocal(
                id,
                model.modelId,
                value.question,
                protocol,
                limit,
              )
            : await api.localRouted(id, model.modelId, value, protocol, limit);
        if (reply.route.location != 'managed' ||
            reply.route.identity != model.modelId ||
            reply.route.model != model.displayName ||
            reply.route.protocol != protocol ||
            reply.outputLimit != limit ||
            reply.requestId != id) {
          throw const BridgeError(
            code: 'CHAT_MODEL_CHANGED',
            correlationId: 'local',
          );
        }
        if (!live(ticket)) return;
        if (ref != null && !await ref.valid()) {
          if (live(ticket)) invalidSource();
          return;
        }
        if (live(ticket)) {
          complete(
            ChatTurn(model.modelId, value.question, reply.text, usage: reply),
          );
        }
      } else {
        final value = ChatInput.compose(
          device.peer,
          turns,
          draft.text,
          remote: true,
          includeHistory: history,
        );
        final next = codex
            ? await api.codexDevicePreview(device, value, limit: limit)
            : await api.preview(device, value, limit: limit);
        if (!live(ticket)) {
          await release(pending: next.reviewId);
          return;
        }
        review = next;
        if (next.outputLimit != limit ||
            next.question != value.wire ||
            next.device != device.device ||
            next.peer != device.peer ||
            next.backend != device.backend ||
            next.modelSha256 != device.modelSha256 ||
            next.endpoint != device.endpoint ||
            !ChatGateway.validUntil(next.expiresUnix)) {
          throw const FormatException('设备或预览内容已变化，请重新核对。');
        }
        final ms =
            int.parse(next.expiresUnix) * 1000 -
            DateTime.now().millisecondsSinceEpoch;
        reviewExpiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
          if (live(ticket) && review == next && !busy) decline();
        });
        setState(() {
          input = value;
          busy = false;
        });
      }
    } catch (e) {
      if (!live(ticket)) return;
      if (e is FormatException && review == null) {
        setState(() {
          busy = false;
          notice = e.message;
        });
      } else {
        fail(e);
      }
    }
  }

  void decline() {
    final pending = review;
    reviewExpiry?.cancel();
    if (pending != null) unawaited(release(pending: pending.reviewId));
    setState(() {
      generation++;
      review = null;
      input = null;
      notice = '预览已关闭，未发送。';
    });
  }

  Future<void> approve() async {
    if (busy || review == null) return;
    final ticket = ++generation;
    final r = review!;
    reviewExpiry?.cancel();
    setState(() {
      busy = true;
      notice = '正在核对授权和引用…';
    });
    try {
      await api.confirm(
        selected!,
        r,
        input!,
        () => live(ticket),
        onSubmit: () {
          setState(() {
            submitted = true;
            draft.clear();
            notice = '正在等待设备回答，断线时只查询原任务。';
          });
        },
      );
      if (!live(ticket)) return;
      watch.start(
        OwnedTask(
          id: r.reviewId,
          peer: r.peer,
          approval: r.digest,
          phase: 'running',
        ),
      );
    } catch (e) {
      if (live(ticket)) fail(e);
    }
  }

  Future<void> stop() async {
    final id = localId;
    final pending = review;
    final ticket = ++generation;
    watch.stop();
    if (!submitted) {
      setState(() {
        busy = false;
        review = null;
        localId = null;
        input = null;
        notice = '已停止等待，迟到的结果不会进入对话。';
      });
      await release(local: id, pending: pending?.reviewId);
      return;
    }
    if (pending == null) return;
    setState(() {
      cancelling = true;
      notice = '正在请求取消…';
    });
    try {
      final row = await api.cancelRemote(pending.peer, pending.reviewId);
      if (!live(ticket)) return;
      if (row.id != pending.reviewId ||
          row.peer != pending.peer ||
          row.approval != pending.digest) {
        throw const FormatException('任务不匹配。');
      }
      setState(() {
        busy = false;
        submitted = false;
        review = null;
        input = null;
        cancelling = false;
        notice = row.phase == 'cancelled' ? '已取消。' : '请在自有设备页查询停止结果。';
      });
    } catch (e) {
      if (live(ticket)) fail(e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final device = selected;
    final r = review;
    final palette = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('多轮对话', style: Theme.of(context).textTheme.titleLarge),
                TextButton.icon(
                  onPressed: locked
                      ? null
                      : () => setState(() => reset(device)),
                  icon: const Icon(Icons.add_comment_outlined),
                  label: const Text('新对话'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  key: const ValueKey('chat-local'),
                  label: const Text('本机 · 通用模型'),
                  selected: device == null,
                  onSelected: locked
                      ? null
                      : (v) {
                          if (v) setState(() => reset());
                        },
                ),
                if (widget.onSharedTask != null)
                  PopupMenuButton<SharedTaskSource>(
                    key: const ValueKey('chat-shared-compute'),
                    enabled: !locked,
                    tooltip: '选择共享推理来源，不转移对话或草稿',
                    onSelected: (source) {
                      if (mounted && !locked) {
                        widget.onSharedTask?.call(source, codex);
                      }
                    },
                    itemBuilder: (context) => const [
                      PopupMenuItem(
                        value: SharedTaskSource.friends,
                        child: Text('好友算力 · 前往下单'),
                      ),
                      PopupMenuItem(
                        value: SharedTaskSource.public,
                        child: Text('公共算力 · 前往下单'),
                      ),
                    ],
                    child: const Chip(
                      avatar: Icon(Icons.hub_outlined),
                      label: Text('共享算力'),
                    ),
                  ),
                for (final d in devices)
                  ChoiceChip(
                    key: ValueKey('chat-peer-${d.peer}'),
                    label: Text(
                      '${d.endpoint} · ${ownedModelLabel(d.modelSha256)} · ${d.backend == "nvidia-llama.cpp" ? "GPU" : "CPU"}',
                    ),
                    selected: device?.peer == d.peer,
                    onSelected: locked
                        ? null
                        : (v) {
                            if (v) setState(() => reset(d));
                          },
                  ),
                TextButton(
                  onPressed: locked
                      ? null
                      : () => PersonalNavigation.jumpTo(
                          context,
                          PersonalSection.devices,
                        ),
                  child: const Text('管理设备'),
                ),
                if (device == null)
                  TextButton(
                    onPressed: locked
                        ? null
                        : () => PersonalNavigation.jumpTo(
                            context,
                            PersonalSection.models,
                          ),
                    child: const Text('管理本机模型'),
                  ),
                TextButton.icon(
                  onPressed: locked
                      ? null
                      : () => showDialog<void>(
                          context: context,
                          builder: (_) => LocalServiceDialog(api: api),
                        ),
                  icon: const Icon(Icons.dns_outlined),
                  label: const Text('其他本机服务'),
                ),
              ],
            ),
            if (device == null && managed != null)
              Text(
                '${managed!.model} · 私有连接 · 上下文 ${managed!.contextTokens} tokens',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            if (api.codexPreview && reference == null)
              SwitchListTile(
                key: const ValueKey('chat-codex-preview'),
                contentPadding: EdgeInsets.zero,
                title: const Text('Codex 引擎预览'),
                subtitle: Text(
                  codex
                      ? device == null
                            ? '每次只发送当前问题，使用本机模型。不会传入历史对话或项目文件。'
                            : 'Codex 在本机准备请求。默认只发送本轮问题，可选择同一设备上的上文。每次发送前单独确认。'
                      : '默认使用 Orange。新对话可以切换引擎。',
                ),
                value: codex,
                onChanged: locked || turns.isNotEmpty
                    ? null
                    : (value) => setState(() {
                        codex = value;
                        history = !value && device == null;
                        compact = false;
                        notice = null;
                      }),
              ),
            RouteControls(
              protocol: device == null ? protocol : null,
              limit: limit,
              onProtocol: locked || turns.isNotEmpty
                  ? null
                  : (p) => setState(() => protocol = p),
              onLimit: locked ? null : (n) => setState(() => limit = n),
            ),
            if (device == null && turns.isNotEmpty)
              Text('新对话可以更换协议。', style: Theme.of(context).textTheme.bodySmall),
            Text(
              codex
                  ? '预览模式不执行命令、不编辑文件。'
                  : device == null
                  ? '仅引用你选择的资料。切换位置、离开页面或切到后台会清除本页对话。'
                  : '问题经批准才发送。远程对话在本页显示最多两分钟，设备上的回答可在自有设备页删除。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (!codex && device == null && turns.isEmpty && reference == null)
              Wrap(
                spacing: 6,
                children: [
                  if (widget.memory != null)
                    TextButton.icon(
                      onPressed: locked ? null : () => attach(widget.memory!()),
                      icon: const Icon(Icons.bookmark_outline),
                      label: const Text('引用已打开的个人记忆'),
                    ),
                  if (widget.knowledge != null)
                    TextButton.icon(
                      onPressed: locked
                          ? null
                          : () => attach(widget.knowledge!()),
                      icon: const Icon(Icons.menu_book_outlined),
                      label: const Text('引用已打开的知识片段'),
                    ),
                ],
              ),
            if (reference case final ref?)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(ref.title),
                subtitle: const Text('仅在本次本机对话中使用。新对话会移除引用。'),
                children: [SelectableText(ref.text)],
              ),
            const Divider(height: 26),
            if (turns.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Text(
                  codex && device == null ? '每次提问都是独立会话。' : '写下你的问题，回答后可以继续追问。',
                  textAlign: TextAlign.center,
                ),
              ),
            for (final t in turns) ...[
              Align(
                alignment: Alignment.centerRight,
                child: Container(
                  margin: const EdgeInsets.only(left: 28, bottom: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: palette.primaryContainer,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: SelectableText(
                    t.question,
                    style: TextStyle(color: palette.onPrimaryContainer),
                  ),
                ),
              ),
              SelectableText(
                t.answer,
                style: Theme.of(context).textTheme.bodyLarge,
              ),
              if (t.usage case final usage?) UsageLine(usage),
              const SizedBox(height: 20),
            ],
            if (notice != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(notice!),
              ),
            if (busy) ...[
              const LinearProgressIndicator(),
              TextButton(
                onPressed: cancelling ? null : stop,
                child: Text(submitted ? '取消远程任务' : '停止等待'),
              ),
            ] else if (r != null) ...[
              Text(
                '发送路径 ${r.destination} · ${r.backend} · ${ownedModelLabel(r.modelSha256)}',
              ),
              Text('最多 ${r.outputLimit} tokens · 模型 ${r.modelSha256}'),
              SelectableText('设备指纹 ${r.device}'),
              Text('引用 ${input!.history.length} 轮。批准后核对所引用的设备回答，并查询本次结果。'),
              SelectableText(r.question!, key: const ValueKey('chat-payload')),
              Wrap(
                spacing: 10,
                children: [
                  FilledButton(
                    onPressed: approve,
                    child: const Text('仅批准本次并跟踪回答'),
                  ),
                  TextButton(onPressed: decline, child: const Text('返回修改')),
                ],
              ),
            ] else ...[
              if (device == null &&
                  turns.isNotEmpty &&
                  reference == null &&
                  widget.toMemory != null)
                TextButton.icon(
                  onPressed: () {
                    if (!widget.toMemory!(
                      turns.last.question,
                      turns.last.answer,
                    )) {
                      setState(
                        () => notice = '请先在个人记忆空间打开编辑访问，并处理已有草稿。没有保存任何内容。',
                      );
                    }
                  },
                  icon: const Icon(Icons.bookmark_add_outlined),
                  label: const Text('将最近一轮转到个人记忆草稿'),
                ),
              if ((!codex || device != null) && turns.isNotEmpty)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(device == null ? '引用本机上文' : '引用这台设备上的上文'),
                  subtitle: Text(
                    device == null
                        ? '最多带入最近 8 轮完整问答。'
                        : '最多带入最近 4 轮，发送前显示完整文本。',
                  ),
                  value: history,
                  onChanged: (value) => setState(() => history = value),
                ),
              if (!codex && turns.isNotEmpty && device == null && history)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('压缩较早对话'),
                  subtitle: const Text('空间不足时摘录较早问答的开头，仅在本机使用。最多保留当前页 20 轮。'),
                  value: compact,
                  onChanged: (v) => setState(() => compact = v),
                ),
              if (excerpts.isNotEmpty)
                ExpansionTile(
                  title: const Text('上次使用的历史摘录'),
                  children: [SelectableText(excerpts.join('\n'))],
                ),
              TextField(
                key: const ValueKey('chat-prompt'),
                controller: draft,
                minLines: 2,
                maxLines: 6,
                enableSuggestions: false,
                autocorrect: false,
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  hintText: '输入问题或追问',
                ),
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerRight,
                child: ValueListenableBuilder(
                  valueListenable: draft,
                  builder: (context, value, _) => FilledButton.icon(
                    onPressed: value.text.trim().isEmpty ? null : send,
                    icon: Icon(
                      device == null
                          ? Icons.send_outlined
                          : Icons.visibility_outlined,
                    ),
                    label: Text(device == null ? '在本机发送' : '预览本次发送'),
                  ),
                ),
              ),
            ],
            SizedBox(key: end, height: 4),
          ],
        ),
      ),
    );
  }
}
