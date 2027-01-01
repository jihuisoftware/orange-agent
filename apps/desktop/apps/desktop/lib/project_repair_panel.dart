part of 'project_report_panel.dart';

class _RepairPanel extends StatefulWidget {
  const _RepairPanel({
    required super.key,
    required this.handle,
    required this.goal,
    required this.request,
    required this.resolve,
    this.package = false,
  });
  final bool package;
  final String handle;
  final TextEditingController goal;
  final ProjectRepairRequest Function(String) request;
  final Future<void> Function(ProjectRepairRequest, String) resolve;
  @override
  State<_RepairPanel> createState() => _RepairPanelState();
}

class _RepairPanelState extends State<_RepairPanel> {
  static const model =
      '02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d';
  node.OwnedReview? review;
  ProjectRepairRequest? bound;
  String? message;
  bool working = false, codex = false;
  int used = 0;
  ProjectRepairStatus? stored;
  int refresh = 0;
  @override
  void initState() {
    super.initState();
    codex = requestsCodexRepair(widget.goal.text);
    loadStatus();
  }

  Future<void> loadStatus() async {
    final text = widget.goal.text.trim();
    if (!validProjectInput(text)) return;
    final generation = ++refresh;
    try {
      final row = await projectRepairStatus(
        handle: widget.handle,
        request: widget.request(text),
      );
      if (mounted &&
          generation == refresh &&
          !working &&
          review == null &&
          text == widget.goal.text.trim()) {
        setState(() => stored = row);
      }
    } on BridgeError {
      // Preview and dispatch revalidate the full request independently.
    }
  }

  Future<void> cancel(ProjectRepairStatus pending) async {
    if (working || pending.phase != 'waiting') return;
    final q = widget.request(widget.goal.text.trim()), handle = widget.handle;
    setState(() {
      working = true;
      message = null;
    });
    try {
      final row = await projectRepairStatus(handle: handle, request: q);
      if (!mounted || row != pending) return;
      final actual = await node.inspectOwnedTask(
        handle: handle,
        peer: pending.peer,
        id: pending.task,
      );
      if (!mounted) return;
      if (actual.phase == 'running' || actual.phase == 'waiting_gpu') {
        await node.cancelOwnedTask(
          handle: handle,
          peer: pending.peer,
          id: pending.task,
        );
      }
      if (mounted) setState(() => message = '请查询原任务确认最终状态。未提交新的请求。');
    } catch (_) {
      if (mounted) setState(() => message = '无法确认取消结果。请查询原任务。');
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Timer? expiry;
  List<node.OwnedDevice> choices = const [];

  static Future<void> discard(String handle, String id) async {
    try {
      await node.discardOwnedReview(handle: handle, reviewId: id);
    } on BridgeError {
      // The host also expires the one-use review when disconnected.
    }
  }

  void clear(String handle) {
    expiry?.cancel();
    final v = review;
    review = null;
    bound = null;
    choices = const [];
    if (v != null) unawaited(discard(handle, v.reviewId));
  }

  @override
  void dispose() {
    clear(widget.handle);
    super.dispose();
  }

  Future<void> preview([node.OwnedDevice? selected]) async {
    if (working || review != null) return;
    final goal = widget.goal.text.trim();
    if (goal.isEmpty || utf8.encode(goal).length > 800) {
      setState(() => message = '请填写修复需求，最多 800 字节。');
      return;
    }
    if (codex && !const bool.fromEnvironment('ORANGE_CODEX_PREVIEW')) {
      setState(() => message = '本构建不能使用 Codex。请打开含 Codex 的个人版，或明确改用 Orange。');
      return;
    }
    final handle = widget.handle;
    final q = widget.request(goal);
    setState(() {
      working = true;
      message = null;
      choices = const [];
    });
    try {
      final status = await projectRepairStatus(handle: handle, request: q);
      if (!mounted) return;
      if (status?.phase == 'retesting') {
        setState(() {
          stored = status;
          message = '上次隔离复测尚未确认，请先核对工程助手中的原记录。未向设备重发。';
        });
        return;
      }
      if (status?.phase == 'waiting') {
        await widget.resolve(q, status!.task);
        return;
      }
      if (status != null && status.used >= status.budget) {
        setState(() => message = '本次需求已用完设备调用次数，仍可手动修复。');
        return;
      }
      used = status?.used ?? 0;
      final devices = (await node.listOwnedDevices(handle: handle))
          .where((d) => d.state == 'ready' && d.backend == 'nvidia-llama.cpp')
          .toList();
      if (!mounted) return;
      final device = selected ?? (devices.length == 1 ? devices.single : null);
      if (device == null || !devices.contains(device)) {
        setState(() {
          choices = devices;
          message = devices.isEmpty ? '请先配对有 9B 模型的自有 GPU 设备。' : '选择运行 9B 的设备';
        });
        return;
      }
      final prepare = codex ? reviewCodexDeviceRepairV2 : reviewProjectRepair;
      final view = await prepare(handle: handle, request: q, peer: device.peer);
      if (!mounted ||
          view.peer != device.peer ||
          view.endpoint != device.endpoint ||
          view.modelSha256 != model ||
          view.question == null ||
          widget.goal.text.trim() != goal) {
        await discard(handle, view.reviewId);
        if (mounted) setState(() => message = '设备或需求已变化，请重新核对。');
        return;
      }
      setState(() {
        review = view;
        bound = q;
      });
      final deadline = DateTime.fromMillisecondsSinceEpoch(
        int.parse(view.expiresUnix) * 1000,
      );
      expiry = Timer(deadline.difference(DateTime.now()), () {
        if (mounted && review == view) {
          setState(() {
            clear(handle);
            message = '发送预览已过期，未发送。';
          });
        }
      });
    } catch (e) {
      if (mounted) {
        setState(
          () => message = switch (e is BridgeError ? e.code : '') {
            'TEXT_LOCAL_ONLY' => '需求或选段仅限本机，未交给设备。',
            'CODEX_UNAVAILABLE' ||
            'CODEX_UNCONFIRMED' => '无法用已核验的 Codex 生成本次预览，未发送或切换引擎。',
            'REPAIR_NO_MATCH' => '未找到可安全修改的相关行，请检查测试范围。',
            'PROJECT_CHANGED' => '项目或测试已变化，请重新验证。',
            'REPAIR_UNCONFIRMED' => '原复测结果未确认，未发起新请求。请核对原工程记录。',
            'REPAIR_PENDING' => '上次结果未确认，请查询原任务。',
            _ => '无法生成预览，请检查设备是否空闲、9B 是否可用以及项目权限。',
          },
        );
      }
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> approve() async {
    final v = review, q = bound;
    if (v == null || q == null || working) return;
    final handle = widget.handle;
    if (widget.goal.text.trim() != q.objective ||
        widget.request(q.objective) != q) {
      setState(() {
        clear(handle);
        message = '项目或需求已变化，请重新预览。';
      });
      return;
    }
    setState(() {
      working = true;
      review = null;
      bound = null;
      expiry?.cancel();
    });
    try {
      await node.confirmOwnedAction(
        handle: handle,
        reviewId: v.reviewId,
        digest: v.digest,
      );
      if (mounted) await widget.resolve(q, v.reviewId);
    } catch (_) {
      if (mounted) setState(() => message = '提交未确认。请核对原任务，系统不会自动重发。');
    } finally {
      if (mounted) {
        setState(() => working = false);
        unawaited(loadStatus());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = review, pending = stored?.phase == 'waiting' ? stored : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        if (v == null) ...[
          if (widget.package)
            const Text(
              '请说明函数名和预期结果。仅支持简单的数值、布尔表达式与基本返回类型。每个项目快照下同一需求最多发送 3 次。',
            ),
          if (const bool.fromEnvironment('ORANGE_CODEX_PREVIEW') &&
              pending == null)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              key: const ValueKey('repair-codex'),
              title: const Text('使用本机 Codex 核对修复请求与回执'),
              subtitle: Text(
                widget.package
                    ? '本机 Codex 只读核对编号片段和测试依据。批准后才发送给 9B，返回的修改先在本机校验。'
                    : '预览时在本机核对片段。批准后才交给设备，回执一致才允许隔离复测。',
              ),
              value: codex,
              onChanged: working ? null : (v) => setState(() => codex = v),
            ),
          if (widget.package &&
              !const bool.fromEnvironment('ORANGE_CODEX_PREVIEW'))
            if (codex)
              TextButton(
                onPressed: working || pending != null
                    ? null
                    : () => setState(() => codex = false),
                child: const Text('当前构建未启用 Codex · 改用 Orange'),
              )
            else
              const Text('当前构建未启用 Codex。使用 Orange 准备请求，不会自动切换引擎。'),
          TextField(
            key: const ValueKey('repair-goal'),
            controller: widget.goal,
            enabled: !working && pending == null,
            onChanged: (value) {
              refresh++;
              if (requestsCodexRepair(value) && !codex) {
                setState(() => codex = true);
              }
              if (stored != null || choices.isNotEmpty || message != null) {
                setState(() {
                  stored = null;
                  choices = const [];
                  message = null;
                });
              }
            },
            decoration: const InputDecoration(
              labelText: '用自有设备修复',
              hintText: '描述期望行为',
            ),
          ),
          if (stored case final row?)
            Text(
              '${taskLabel(row.task)} · 9B 已调用 ${row.used}/${row.budget} · ${switch (row.phase) {
                'waiting' => '待核对',
                'retesting' => '隔离复测未确认，不重发',
                'claimed' => '已取回建议',
                'failed' => '设备未完成',
                _ => '建议未通过校验',
              }}',
            ),
          if (working)
            const LinearProgressIndicator()
          else if (pending != null)
            Wrap(
              children: [
                FilledButton.icon(
                  key: const ValueKey('repair-resume'),
                  onPressed: () => widget.resolve(
                    widget.request(widget.goal.text.trim()),
                    pending.task,
                  ),
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('继续查询并在本机复测'),
                ),
                TextButton(
                  key: const ValueKey('repair-cancel'),
                  onPressed: () => cancel(pending),
                  child: const Text('取消设备任务'),
                ),
              ],
            )
          else
            OutlinedButton.icon(
              key: const ValueKey('repair-preview'),
              onPressed: () => preview(),
              icon: const Icon(Icons.manage_search),
              label: const Text('预览发给 9B 的片段或查询原任务'),
            ),
          if (message != null)
            Text(message!, key: const ValueKey('repair-message')),
          for (final d in choices)
            TextButton(onPressed: () => preview(d), child: Text(d.endpoint)),
        ] else ...[
          Text(
            '${codex ? "Codex · " : ""}Qwen3.5 9B · ${v.destination} · 第 ${used + 1}/3 次',
          ),
          Text(
            '仅发送下列需求和片段，不附加历史。输入 ${utf8.encode(v.question!).length}/3000 字节，预留 ${v.outputLimit} 个输出令牌。批准后生成建议并在本机复测，写入需另行批准。',
          ),
          if (codex && widget.package)
            const Text(
              '普通工程的测试修复仅请求一次设备。若有改善且原通过用例全部保留，允许在已建议的行内继续尝试运算符调整，每次批准最多隔离复测 8 次。仍有失败时，下次发送前会重新预览。',
            ),
          SelectableText(v.question!, key: const ValueKey('repair-content')),
          Wrap(
            children: [
              TextButton(
                key: const ValueKey('repair-discard'),
                onPressed: () => setState(() => clear(widget.handle)),
                child: const Text('取消发送'),
              ),
              FilledButton(
                key: const ValueKey('repair-approve'),
                onPressed: approve,
                child: const Text('批准本次发送'),
              ),
            ],
          ),
        ],
      ],
    );
  }
}
