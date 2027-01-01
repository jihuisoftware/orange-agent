import 'package:flutter/material.dart';

import 'external_models.dart';
import 'owned_model.dart';
import 'owned_path.dart';
import 'studio_routing.dart';
import 'src/rust/api/owned_node.dart';
import 'src/rust/api/studio.dart';

/// Only a catalog snapshot. The native host rechecks each actual submission.
typedef StudioDirectoryLoader = Future<List<StudioModelOption>> Function(
  bool includeOwned,
);

enum ModelSetup {
  local,
  settings,
  devices,
  sharedTask,
  publicTask,
  service,
  https,
  providers,
}

class TaskRouteChoice {
  const TaskRouteChoice(this.option);
  final StudioModelOption? option;
}

class ProjectModelChoice {
  const ProjectModelChoice(this.device, [this.path]);
  final OwnedDevice? device;
  final OwnedPath? path;
}

class StudioModelPicker extends StatefulWidget {
  const StudioModelPicker({
    required this.load,
    required this.selected,
    required this.localName,
    required this.localConnected,
    required this.localSettings,
    required this.localCompatible,
    this.sharedTasks = false,
    this.providers,
    this.externalId,
    this.need = const ModelNeed(),
    this.purpose = RoutePurpose.chat,
    this.projectName,
    this.preferred,
    this.taskPin,
    this.allowTaskPin = false,
    super.key,
  });
  final ProviderBook? providers;
  final String? externalId;
  final ModelNeed need;
  final RoutePurpose purpose;
  final StudioDirectoryLoader load;
  final OwnedDevice? selected;
  final String? projectName;
  final OwnedDevice? preferred;
  final String? taskPin;
  final bool allowTaskPin;
  final String localName;
  final bool localConnected, localSettings, localCompatible, sharedTasks;

  @override
  State<StudioModelPicker> createState() => _PickerState();
}

class _PickerState extends State<StudioModelPicker> {
  late bool owned = !widget.need.localOnly;
  bool details = false;
  String get category =>
      routeCategoryName(routeCategory(widget.purpose, widget.need.task));
  RoutePreference preference = RoutePreference.task;
  late Future<List<StudioModelOption>> request = widget.load(owned);

  void reload(bool includeOwned) {
    setState(() {
      owned = includeOwned;
      localRequest = null;
      request = widget.load(owned);
    });
  }

  String name(StudioModelOption option) {
    final model = ownedModelLabel(option.modelSha256);
    return option.device == null && model == '未识别的模型'
        ? widget.localName
        : model;
  }

  String place(StudioModelOption option) {
    final d = option.device;
    if (d == null) return '本机';
    return [
      d.backend == "nvidia-llama.cpp" ? "GPU" : "CPU",
      ?option.pathLabel,
      details ? d.endpoint : d.device,
    ].join(' · ');
  }

  Widget optionRow(StudioModelOption option, {bool nested = false}) {
    final d = option.device;
    final selected =
        widget.externalId == null &&
        (d == null ? widget.selected == null : d == widget.selected);
    final restriction = widget.need.restriction(option);
    final enabled = restriction == null;
    final info = [
      if (!nested) place(option),
      restriction ??
          (!details && option.availability == 'idle'
              ? '可用'
              : availabilityLabel(option)),
      if (details) ?memoryLabel(option, output: widget.need.output),
      if (details) '上下文 ${widget.need.contextFor(option)} tokens',
      if (enabled) ?widget.purpose.mismatch(option),
    ].join(' · ');
    final pinned = d != null && d == widget.preferred;
    return ListTile(
      key: ValueKey(
        d == null
            ? 'studio-local-model'
            : 'studio-device-${d.peer}-${d.modelSha256}',
      ),
      enabled: enabled,
      leading: Icon(d == null ? Icons.laptop_mac_outlined : Icons.dns_outlined),
      title: Text(nested ? place(option) : name(option)),
      subtitle: Text(info),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (selected) const Icon(Icons.check_circle_outline, size: 19),
          if (widget.allowTaskPin &&
              details &&
              enabled &&
              option.availability == 'idle' &&
              widget.purpose.mismatch(option) == null)
            IconButton(
              key: ValueKey('pin-route-${routeIdentity(option)}'),
              tooltip: '选用并固定为本项目的$category首选',
              onPressed: () => Navigator.pop(context, TaskRouteChoice(option)),
              icon: Icon(
                widget.taskPin == routeIdentity(option)
                    ? Icons.bookmark
                    : Icons.bookmark_add_outlined,
              ),
            ),
          if (d != null && widget.projectName != null)
            IconButton(
              key: ValueKey('studio-pin-${d.peer}-${d.modelSha256}'),
              tooltip: pinned ? '取消项目首选' : '选用并设为本项目新会话首选',
              icon: Icon(pinned ? Icons.star : Icons.star_border),
              onPressed: !enabled && !pinned
                  ? null
                  : () => Navigator.pop(
                      context,
                      ProjectModelChoice(
                        pinned ? null : d,
                        pinned ? null : OwnedPath.fromOption(option),
                      ),
                    ),
            ),
        ],
      ),
      onTap: enabled ? () => Navigator.pop(context, option) : null,
    );
  }

  Widget catalog(List<StudioModelOption> list, {bool localOnly = false}) {
    final visible = list
        .where(
          (e) =>
              e.device == null ? widget.localCompatible : owned && !localOnly,
        )
        .toList();
    final best = widget.need.suggest(
      visible,
      preference,
      widget.preferred,
      purpose: widget.purpose,
      pinnedIdentity: widget.taskPin,
    );
    final exact = widget.taskPin != null && preference == RoutePreference.task;
    final matching = visible.where((v) => widget.purpose.mismatch(v) == null);
    final waiting = matching
        .where(
          (v) =>
              v.availability == 'owner_wait' &&
              widget.need.restriction(v) == null,
        )
        .length;
    final idle = matching
        .where(
          (v) => v.availability == 'idle' && widget.need.restriction(v) == null,
        )
        .length;
    final preferred = widget.preferred;
    final skipped =
        !exact &&
        owned &&
        !localOnly &&
        preferred != null &&
        preference == RoutePreference.task &&
        best?.device != preferred;
    final saved = skipped
        ? visible.where((v) => v.device == preferred).firstOrNull
        : null;
    final pinned = best?.device != null && best?.device == widget.preferred;
    final reason = switch (preference) {
      RoutePreference.task => switch (widget.purpose) {
        RoutePurpose.reading => '选段分析',
        RoutePurpose.collaboration => '协作规划',
        RoutePurpose.project => '工程开发',
        RoutePurpose.tools => '本机摘要',
        _ => switch (widget.need.task) {
          TextTask.coding => '代码任务',
          TextTask.reasoning => '分析任务',
          TextTask.simple => '日常问答',
        },
      },
      _ => preference.title,
    };
    final groups = <(String, int), List<StudioModelOption>>{};
    for (final entry in visible) {
      (groups[(entry.modelSha256, entry.contextTokens)] ??= []).add(entry);
    }
    final hasLocal = visible.any((e) => e.device == null);
    final selected = widget.selected;
    final current = selected == null
        ? null
        : visible.where((e) => e.device == selected).firstOrNull;
    final blocked = current == null
        ? '未找到原设备或模型'
        : widget.need.restriction(current);
    final status = [
      if (details) '$reason · $idle 个空闲' else reason,
      if (waiting > 0) '$waiting 个可手动等待',
    ].join(' · ');
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.purpose.guidance case final hint?
            when !widget.need.localOnly)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(hint, key: const ValueKey('studio-task-guidance')),
          ),
        if (selected != null && owned && !localOnly && blocked != null)
          Text(
            '当前设备 · ${ownedModelLabel(selected.modelSha256)} · $blocked。仍保留原选择，可刷新或手动改选。',
            key: const ValueKey('studio-current-unavailable'),
            style: TextStyle(color: colors.error),
          ),
        Material(
          color: colors.primaryContainer.withValues(alpha: .42),
          borderRadius: BorderRadius.circular(12),
          child: ListTile(
            key: const ValueKey('studio-recommend'),
            leading: const Icon(Icons.auto_awesome_outlined),
            title: Text(
              best == null
                  ? exact
                        ? '此类任务的首选模型暂不可用'
                        : '暂无可推荐的模型'
                  : '${exact
                        ? "$category首选"
                        : pinned
                        ? "项目首选"
                        : "推荐"} · ${name(best)}',
            ),
            subtitle: Text(
              best == null
                  ? waiting > 0
                        ? '$status。点选设备最多等待 30 秒。'
                        : owned
                        ? '请启动本机模型或检查设备状态'
                        : '可启动本机模型，或查看已配对设备'
                  : best.device == null
                  ? '$status · 本机处理 · 不计费'
                  : '$status · ${place(best)} · 自有设备，不计费',
            ),
            enabled: best != null,
            onTap: best == null ? null : () => Navigator.pop(context, best),
          ),
        ),
        if (widget.allowTaskPin && widget.taskPin != null)
          TextButton(
            key: const ValueKey('clear-task-pin'),
            onPressed: () =>
                Navigator.pop(context, const TaskRouteChoice(null)),
            child: Text('取消$category首选，当前会话保持不变'),
          ),
        if (widget.allowTaskPin && details)
          Text('点书签可固定本项目的$category首选。切换模型仍由你决定。'),
        if (skipped)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              saved == null
                  ? '项目首选设备不在当前清单中，未自动切换。'
                  : '项目首选暂不可推荐 · ${widget.need.restriction(saved) ?? widget.purpose.mismatch(saved) ?? availabilityLabel(saved)}。未自动切换。',
              key: const ValueKey('studio-preferred-skipped'),
            ),
          ),
        const SizedBox(height: 12),
        for (final options in groups.values)
          if (options.length == 1)
            optionRow(options.first)
          else
            ExpansionTile(
              key: ValueKey(
                'model-group-${options.first.modelSha256}-${options.first.contextTokens}',
              ),
              leading: const Icon(Icons.layers_outlined),
              title: Text(name(options.first)),
              subtitle: Text('${options.length} 个位置 · 选择具体设备'),
              children: [for (final e in options) optionRow(e, nested: true)],
            ),
        if (!hasLocal)
          ListTile(
            key: const ValueKey('studio-local-model'),
            leading: const Icon(Icons.laptop_mac_outlined),
            title: Text('本机 · ${widget.localName}'),
            subtitle: Text(
              !widget.localCompatible
                  ? '当前会话绑定了其他本机模型，请另开会话'
                  : widget.localConnected
                  ? '请刷新确认状态'
                  : widget.localSettings
                  ? '选择后可配置或启动模型'
                  : '服务未连接',
            ),
            onTap: () => Navigator.pop(context, ModelSetup.local),
          ),
        if (owned && !localOnly && !visible.any((e) => e.device != null))
          const ListTile(title: Text('当前未查到可列出的配对设备')),
      ],
    );
  }

  // The paired-device snapshot can take seconds on an unreachable network.
  // Never reuse an earlier peer list while the new request is unresolved.
  Future<List<StudioModelOption>>? localRequest;

  Widget localWhileWaiting(bool failed) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (failed)
        const Text('暂时无法核对其他设备，请刷新重试。保留原选择，不自动切换。')
      else ...[
        const LinearProgressIndicator(),
        const Text('正在查询已配对设备…'),
      ],
      FutureBuilder<List<StudioModelOption>>(
        future: localRequest ??= widget.load(false),
        builder: (_, local) {
          if (local.hasError) return const Text('本机模型状态已变化，请刷新。');
          if (!local.hasData) return const SizedBox.shrink();
          return catalog(local.requireData, localOnly: true);
        },
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Row(
        children: [
          const Expanded(child: Text('选择模型')),
          if (!widget.need.localOnly)
            PopupMenuButton<RoutePreference>(
              tooltip: '推荐偏好',
              icon: const Icon(Icons.tune),
              initialValue: preference,
              onSelected: (v) => setState(() => preference = v),
              itemBuilder: (_) => [
                for (final item in RoutePreference.values)
                  PopupMenuItem(value: item, child: Text(item.title)),
              ],
            ),
          IconButton(
            key: const ValueKey('model-details'),
            tooltip: details ? '隐藏模型详情' : '显示模型详情',
            icon: Icon(details ? Icons.info : Icons.info_outline),
            onPressed: () => setState(() => details = !details),
          ),
          IconButton(
            tooltip: '刷新可用性',
            onPressed: () => reload(owned),
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: '关闭',
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.need.localOnly)
                const Text('本轮包含仅本机标记或疑似凭据，只显示本机模型。')
              else
                SwitchListTile(
                  key: const ValueKey('studio-owned-scope'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('查看我的其他设备'),
                  subtitle: !details
                      ? null
                      : Text(
                          owned ? '查询不发送对话。使用时仅发送本轮内容与所选历史，不计费。' : '当前仅查看本机',
                        ),
                  value: owned,
                  onChanged: reload,
                ),
              if (widget.preferred case final device? when owned)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('新会话首选 · ${ownedModelLabel(device.modelSha256)}'),
                  subtitle: Text(
                    device.state == 'ready'
                        ? '${widget.projectName} · ${details ? device.endpoint : device.device}'
                        : '原设备已不可用，请重新选择',
                  ),
                  trailing: TextButton(
                    onPressed: () =>
                        Navigator.pop(context, const ProjectModelChoice(null)),
                    child: const Text('取消首选'),
                  ),
                )
              else if (widget.projectName != null && owned && details)
                const Text('点星标可将设备设为本项目新会话首选。'),
              // A key change drops any snapshot from the previous scope immediately.
              FutureBuilder<List<StudioModelOption>>(
                key: ObjectKey(request),
                future: request,
                builder: (ctx, snapshot) {
                  if (owned && !snapshot.hasData) {
                    return localWhileWaiting(snapshot.hasError);
                  }
                  if (snapshot.hasError) {
                    return const ListTile(title: Text('设备或模型状态变化，请刷新后重新选择。'));
                  }
                  if (!snapshot.hasData) return const LinearProgressIndicator();
                  return catalog(snapshot.requireData);
                },
              ),
              if (ProviderBook.supported) ...[
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.https_outlined),
                  title: const Text('管理常用外部模型'),
                  subtitle: details ? const Text('添加提供商、刷新列表、设置默认模型') : null,
                  onTap: () => Navigator.pop(context, ModelSetup.providers),
                ),
                if (!widget.need.localOnly)
                  for (final m
                      in widget.providers?.models ?? const <SavedModel>[])
                    ListTile(
                      title: Text(m.label),
                      subtitle: Text(
                        details
                            ? '${m.provider.origin} · 默认上限 ${m.maxOutput} tokens'
                            : '外部模型 · 由服务商计费',
                      ),
                      leading: Icon(
                        m.id == widget.providers?.preferred
                            ? Icons.star
                            : Icons.cloud_outlined,
                      ),
                      trailing: m.id == widget.externalId
                          ? const Icon(Icons.check)
                          : null,
                      onTap: () => Navigator.pop(context, m),
                    ),
              ],
              if (!widget.need.localOnly) ...[
                const Divider(),
                ExpansionTile(
                  key: const ValueKey('model-center'),
                  tilePadding: EdgeInsets.zero,
                  title: const Text('其他模型接口'),
                  subtitle: const Text('单次文本 · 独立预览 · 不带入项目内容'),
                  children: [
                    ListTile(
                      leading: const Icon(Icons.dns_outlined),
                      title: const Text('本机 API'),
                      subtitle: const Text('Ollama、Chat Completions、Responses'),
                      onTap: () => Navigator.pop(context, ModelSetup.service),
                    ),
                    ListTile(
                      leading: const Icon(Icons.https_outlined),
                      title: const Text('外部 HTTPS 模型'),
                      subtitle: const Text('Chat Completions、Responses · 按次授权'),
                      onTap: () => Navigator.pop(context, ModelSetup.https),
                    ),
                  ],
                ),
                if (widget.sharedTasks) ...[
                  const Divider(),
                  Text(
                    '使用他人的模型',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 4),
                  const Text('只发送单次确认的文本，不带入会话历史。提供者可读取文本。'),
                  const Text('好友需先授权，可免费或付费。公共算力需有可用报价。付费前单独确认美元上限，仅用沙盒余额。'),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('studio-shared-models'),
                        icon: const Icon(Icons.person_outline),
                        onPressed: () =>
                            Navigator.pop(context, ModelSetup.sharedTask),
                        label: const Text('好友授权'),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('studio-public-models'),
                        icon: const Icon(Icons.public),
                        onPressed: () =>
                            Navigator.pop(context, ModelSetup.publicTask),
                        label: const Text('公共算力'),
                      ),
                    ],
                  ),
                ],
              ],
              const Divider(),
              Text(
                '内置本机模型在本机处理，不计费。断线不自动换机或下单。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
      actions: [
        if (widget.localSettings)
          TextButton(
            onPressed: () => Navigator.pop(context, ModelSetup.settings),
            child: const Text('本机模型设置'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context, ModelSetup.devices),
          child: const Text('添加或管理设备'),
        ),
      ],
    );
  }
}
