import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'owned_model.dart';

/// Owner-only controls. Never send a prompt, pairing code, or file here.
class LinuxNodePanel extends StatefulWidget {
  const LinuxNodePanel({super.key});
  @override
  State<LinuxNodePanel> createState() => _LinuxNodePanelState();
}

class _LinuxNodePanelState extends State<LinuxNodePanel> {
  final root = '${Platform.environment["HOME"]}/.local/share/orange-personal';
  final bundle = File(Platform.resolvedExecutable).parent;
  String? endpoint, model, failure, version;
  bool busy = false, paused = false, running = false, blocked = false;
  int peers = 0;
  Process? pairing;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    unawaited(refresh());
    timer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted && TickerMode.valuesOf(context).enabled) unawaited(refresh());
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<Map<String, dynamic>> control(String action) async {
    if (!const {'status', 'pause', 'resume'}.contains(action)) {
      throw const FormatException();
    }
    final process = await Process.start('$root/node', [
      '--control',
      '$root/state',
      action,
    ]);
    final output = process.stdout.transform(utf8.decoder).join();
    unawaited(process.stderr.drain<void>());
    final code = await process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        process.kill();
        return -1;
      },
    );
    final raw = await output;
    if (code != 0 || raw.length > 65536) throw const FormatException();
    return jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<void> refresh([String action = 'status']) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      if (action != 'status') await control(action);
      final s = await control('status');
      final info = File('${bundle.path}/release.json');
      final release = await info.exists()
          ? jsonDecode(await info.readAsString())['version'] as String
          : null;
      if (!mounted) return;
      setState(() {
        version = release;
        endpoint = s['endpoint'] as String;
        model = ownedModelLabel(
          s['model_sha256'] as String? ?? '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
        );
        if (s['studio_extra'] case final String extra) {
          model = '${ownedModelLabel(extra)} / $model';
        }
        peers = (s['peers'] as List).length;
        paused = s['paused'] as bool;
        blocked = s['quarantined'] as bool;
        running = s['active'] != null || s['workspace_active'] == true;
        failure = null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          endpoint = null;
          failure = '无法确认本机节点状态，请检查 orange-personal.service。';
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> pair() async {
    if (busy || pairing != null || paused || blocked || endpoint == null) {
      return;
    }
    setState(() => busy = true);
    try {
      final p = await Process.start('/usr/bin/python3', [
        '-I',
        '${bundle.path}/libexec/nearby-pair.py',
      ]);
      unawaited(p.stdout.drain<void>());
      unawaited(p.stderr.drain<void>());
      if (!mounted) return;
      setState(() {
        pairing = p;
        busy = false;
      });
      final code = await p.exitCode;
      if (!mounted) return;
      setState(() => pairing = null);
      if (code != 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('配对窗口未完成，请检查是否已有窗口或未使用的配对文件。')),
        );
      }
      await refresh();
    } on ProcessException {
      if (mounted) {
        setState(() {
          busy = false;
          failure = '配对助手不可用。';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = blocked
        ? '隔离中'
        : paused
        ? '已暂停'
        : running
        ? '执行中'
        : '空闲';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.computer),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '本机算力 · Ubuntu',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                if (version != null) Text(version!),
                IconButton(
                  tooltip: '刷新节点状态',
                  onPressed: busy ? null : () => refresh(),
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            if (failure != null) Text(failure!),
            if (endpoint != null) ...[
              const SizedBox(height: 12),
              Text('$model · NVIDIA GPU · $state'),
              SelectableText('$endpoint · 已配对 $peers 台设备'),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: busy || pairing != null || paused || blocked
                        ? null
                        : pair,
                    icon: const Icon(Icons.devices),
                    label: Text(pairing == null ? '允许配对 5 分钟' : '等待附近设备请求…'),
                  ),
                  OutlinedButton(
                    onPressed: busy || blocked || running || pairing != null
                        ? null
                        : () => refresh(paused ? 'resume' : 'pause'),
                    child: Text(paused ? '恢复接收' : '暂停接收'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              const Text('请在另一台设备上点“请求连接”，核对两端标识后在本机同意。关闭桌面不会停止节点。'),
            ],
          ],
        ),
      ),
    );
  }
}
