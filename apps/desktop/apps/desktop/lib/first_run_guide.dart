import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

/// The only saved fact is whether the welcome panel was dismissed. This
/// marker never selects a role, restores authorization, or starts a service.
abstract interface class GuidePreference {
  Future<bool> wasDismissed();
  Future<void> dismiss();
}

class LocalGuidePreference implements GuidePreference {
  const LocalGuidePreference(this.applicationDirectory);
  final Future<String> Function() applicationDirectory;

  Future<File> _marker() async {
    final root = Directory(await applicationDirectory());
    if (!root.isAbsolute ||
        await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw const FileSystemException(
        'Private application directory unavailable',
      );
    }
    return File.fromUri(root.uri.resolve('welcome-v1.dismissed'));
  }

  @override
  Future<bool> wasDismissed() async {
    final file = await _marker();
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file || await file.length() != 0) {
      throw const FileSystemException('Unexpected guide marker');
    }
    return true;
  }

  @override
  Future<void> dismiss() async {
    if (!await wasDismissed()) {
      await (await _marker()).create(exclusive: true);
    }
  }
}

enum GuideTarget {
  models,
  studio,
  workspace,
  task,
  knowledge,
  media,
  devices,
  orders,
  jobs,
  wallet,
  activity,
  checkout,
  budgets,
  earnings,
  supply,
}

enum LocalModelState {
  external,
  checking,
  missing,
  installed,
  ready,
  unavailable,
}

enum _Path {
  local(Icons.laptop_mac_outlined, '在本机工作', '先聊一个问题，或授权处理文件。无需登录'),
  owned(Icons.devices_outlined, '使用自有设备', '配对另一台自己的电脑，无需积分'),
  remote(Icons.cloud_outlined, '使用远程算力', '新建个人文本任务，恢复作业并核对费用'),
  provider(Icons.dns_outlined, '提供本机算力', '查看设备状态、接单策略与收益');

  const _Path(this.icon, this.title, this.subtitle);
  final IconData icon;
  final String title;
  final String subtitle;
}

class FirstRunGuide extends StatefulWidget {
  const FirstRunGuide({
    super.key,
    required this.preference,
    required this.model,
    required this.hasWorkspace,
    required this.onSelect,
    this.openInitially = true,
  });
  final GuidePreference? preference;
  final bool openInitially;
  final LocalModelState model;
  final bool hasWorkspace;
  final ValueChanged<GuideTarget> onSelect;

  @override
  State<FirstRunGuide> createState() => FirstRunGuideState();
}

class FirstRunGuideState extends State<FirstRunGuide> {
  final _focus = FocusNode(debugLabel: '使用指南', skipTraversal: true);
  _Path? _selected;
  bool _visible = false;
  bool _remembered = false;
  int _generation = 0;
  Future<void>? _pending;
  bool _readFailed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant FirstRunGuide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preference != widget.preference) {
      _load();
    }
  }

  void _load() {
    final ticket = ++_generation;
    _remembered = false;
    _selected = null;
    _readFailed = false;
    _pending = null;
    _visible = widget.openInitially && widget.preference == null;
    final store = widget.preference;
    if (store != null) unawaited(_restore(store, ticket));
  }

  Future<void> _restore(GuidePreference store, int ticket) async {
    try {
      final hidden = await store.wasDismissed();
      if (mounted && _generation == ticket) {
        setState(() {
          _remembered = hidden;
          _visible = widget.openInitially && !hidden;
        });
      }
    } catch (_) {
      if (mounted && _generation == ticket) {
        setState(() {
          _visible = true;
          _readFailed = true;
        });
      }
    }
  }

  void show() {
    ++_generation;
    setState(() {
      _visible = true;
      _selected = null;
    });
    _reveal();
  }

  void _reveal() {
    final ticket = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ticket != _generation || !_visible) return;
      _focus.requestFocus();
      Scrollable.ensureVisible(
        context,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 180),
      );
    });
  }

  void _close([GuideTarget? target]) {
    if (!_visible) return;
    final ticket = ++_generation;
    setState(() {
      _visible = false;
      _selected = null;
    });
    final store = widget.preference;
    if (store != null && !_remembered) {
      _pending ??= _remember(store);
    }
    if (target != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ticket == _generation) widget.onSelect(target);
      });
    }
  }

  Future<void> _remember(GuidePreference store) async {
    try {
      await store.dismiss();
      if (mounted && widget.preference == store) _remembered = true;
    } catch (_) {
      if (mounted && widget.preference == store) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(const SnackBar(content: Text('未能保存指南偏好，下次启动可能再次显示。')));
      }
    } finally {
      if (mounted && widget.preference == store) _pending = null;
    }
  }

  @override
  void dispose() {
    _generation++;
    _focus.dispose();
    super.dispose();
  }

  Widget _action(GuideTarget target, String label, {bool primary = false}) {
    final key = ValueKey('guide-${target.name}');
    if (primary) {
      return FilledButton(
        key: key,
        onPressed: () => _close(target),
        child: Text(label),
      );
    }
    return OutlinedButton(
      key: key,
      onPressed: () => _close(target),
      child: Text(label),
    );
  }

  Widget _details(BuildContext context, _Path selected) {
    final model = widget.model;
    final localReady = model == LocalModelState.ready;
    final managed = model != LocalModelState.external;
    final workspace = widget.hasWorkspace;
    final modelText = switch (model) {
      LocalModelState.external => '本次使用独立的本地模型服务。可在会话中连接已启动的服务。',
      LocalModelState.checking => '正在核对本地模型组件。你可以先写下任务。',
      LocalModelState.missing =>
        '尚未导入模型。可在“配置本地模型”中选择“导入模型文件”，无需登录或联网。也可直接在会话中选择已配置的模型。',
      LocalModelState.installed => '模型文件已校验。打开工作台，点击“启动本地模型”，就绪后手动发送。无需联网或登录。',
      LocalModelState.ready => '本地模型服务已就绪。打开工作台，输入问题后点发送。纯文字对话无需授权工作区。',
      LocalModelState.unavailable => '本地模型状态尚未确认。请在模型面板核对，任务不会自动转到远端。',
    };
    final (text, buttons) = switch (selected) {
      _Path.local => (
        '$modelText\n${workspace ? "本次已有可用的只读工作区。" : "需要读取文件时，请先选择工作区。"}工具读取仍需单独批准。本地推理不收取平台费用。${managed ? "\n可在模型页展开“本机准备检查”，分别核对通用模型、代码模型和 Orange-Project。" : ""}',
        [
          if (managed)
            _action(
              GuideTarget.models,
              localReady ? '查看模型' : '配置本地模型',
              primary: !localReady,
            ),
          _action(
            GuideTarget.studio,
            localReady ? '开始本机对话' : '打开工作台',
            primary: localReady && !workspace,
          ),
          _action(
            GuideTarget.workspace,
            workspace ? '查看工作区' : '选择工作区',
            primary: !managed && !workspace,
          ),
          _action(
            GuideTarget.task,
            '填写任务',
            primary: (!managed || localReady) && workspace,
          ),
          _action(GuideTarget.knowledge, '检索个人文档'),
          _action(GuideTarget.media, '离线检查图片或录音'),
        ],
      ),
      _Path.owned => (
        '首次使用时，在另一台电脑打开配对，在“我的设备”选择它。配对后可在会话中直接选用设备模型，不收平台费。跨网连接需另行授权，断线后只查询原任务。',
        [_action(GuideTarget.devices, '打开我的设备', primary: true)],
      ),
      _Path.remote => (
        '这里使用测试市场。先确认上传文本，再确认费用和下单。已有订单可直接查询，不会重新提交。',
        [
          _action(GuideTarget.orders, '新建远程文本任务', primary: true),
          _action(GuideTarget.jobs, '恢复远程作业'),
          _action(GuideTarget.wallet, '查看钱包'),
          _action(GuideTarget.activity, '流水与退款状态'),
          _action(GuideTarget.checkout, '个人测试充值'),
          _action(GuideTarget.budgets, '核对预算'),
        ],
      ),
      _Path.provider => (
        '供给状态未知。接单会使用本机资源，打开指南不会启用或停止供给。',
        [
          _action(GuideTarget.supply, '查看供给设备', primary: true),
          _action(GuideTarget.earnings, '查看供给收益'),
        ],
      ),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          onPressed: () {
            setState(() => _selected = null);
            _reveal();
          },
          icon: const Icon(Icons.arrow_back, size: 18),
          label: const Text('返回选择'),
        ),
        const SizedBox(height: 8),
        Text(
          text,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.6),
        ),
        const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 8, children: buttons),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final palette = theme.colorScheme;
    final selection = _selected;
    return Focus(
      focusNode: _focus,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Card.filled(
          color: palette.surfaceContainerLow,
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    selection?.title ?? '想先做什么？',
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                if (selection == null) ...[
                  const Text('在会话里选模型，直接提问。要处理表格、调研或修复工程，写下需求后点“＋ → 项目助手”。'),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: _action(GuideTarget.studio, '打开会话', primary: true),
                  ),
                  const SizedBox(height: 8),
                ],
                if (selection == null)
                  for (final path in _Path.values)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Material(
                        color: palette.surface,
                        borderRadius: BorderRadius.circular(14),
                        child: InkWell(
                          key: ValueKey('guide-path-${path.name}'),
                          borderRadius: BorderRadius.circular(14),
                          onTap: () {
                            setState(() => _selected = path);
                            _reveal();
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 12,
                            ),
                            child: Row(
                              children: [
                                Icon(path.icon, color: palette.primary),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        path.title,
                                        style: theme.textTheme.titleMedium,
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        path.subtitle,
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(
                                              color: palette.onSurfaceVariant,
                                            ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                const Icon(Icons.chevron_right, size: 20),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                if (selection != null) _details(context, selection),
                const SizedBox(height: 10),
                if (_readFailed) const Text('未能读取指南偏好，其他功能仍可使用。'),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('随时可从顶部的“使用指南”返回。', style: theme.textTheme.bodySmall),
                    TextButton(
                      key: const ValueKey('guide-skip'),
                      onPressed: () => _close(),
                      child: const Text('收起指南'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
