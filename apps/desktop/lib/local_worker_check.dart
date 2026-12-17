import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// A local observation only. No account handle, Worker path or pairing secret
/// crosses this channel. A new check always requires a fresh file selection.
class LocalWorkerCheck extends StatefulWidget {
  const LocalWorkerCheck({super.key});

  @override
  State<LocalWorkerCheck> createState() => _LocalWorkerCheckState();
}

class _LocalWorkerCheckState extends State<LocalWorkerCheck>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('orange_agent/platform');
  static const _errors = <String, String>{
    'invalidPin': '桌面缺少有效的 Worker 版本记录，请核对桌面安装包。',
    'wrongFile': '请选择个人服务包中的 bin/orange-worker。',
    'unsafe': '文件类型、链接、所有者或写入权限不符合要求。请从已核对的服务包重新解压。',
    'notExecutable': '文件没有标记为可执行。请检查原始服务包的解压方式。',
    'unavailable': '无法安全读取所选文件，请直接选择原文件。',
    'changed': '读取期间文件发生变化或读取中断。请重新核验。',
    'mismatch': '文件与本版桌面指定的 Worker 不一致。请核对服务包版本和摘要。',
    'unsupported': '本机平台暂不支持 Worker 文件核验。',
  };
  static const _unknown = '本次核验未完成，请重新选择文件。';
  final _pid = TextEditingController();
  int _generation = 0;
  bool _busy = false;
  bool _includeProcess = false;
  String? _message;
  Timer? _expire;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    _generation++;
    _expire?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _pid.dispose();
    super.dispose();
  }

  void _clear() {
    _generation++;
    _expire?.cancel();
    _pid.clear();
    _busy = false;
    _message = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) setState(_clear);
  }

  String _describe(Object? response, bool requested) {
    if (response == null) return '已取消选择，未核验本机程序。';
    if (response is! Map) return _unknown;
    final state = response['state'];
    if (state != 'verified') {
      return response.length == 1 ? (_errors[state] ?? _unknown) : _unknown;
    }
    final revision = response['revision'];
    final process = response['process'];
    if (response.length != 3 ||
        revision is! String ||
        !RegExp(r'^[0-9a-f]{12}$').hasMatch(revision)) {
      return _unknown;
    }
    final info = switch ((requested, process)) {
      (false, 'notRequested') => '未检查进程。',
      (true, 'matched') => '核验时，指定进程的签名与所选文件均匹配。',
      (true, 'unknown') => '未能确认匹配的进程。进程可能已退出、使用其他文件或受系统权限限制。',
      _ => null,
    };
    if (info == null) return _unknown;
    return '所选文件与 Worker 开发版 $revision 一致。$info\n仅反映核验时的情况，设备登记与接单状态请另行查询。';
  }

  String _archiveResult(Object? response) {
    if (response == null) return '已取消选择，未核验服务包。';
    if (response is! Map) return _unknown;
    if (response.length == 1) {
      return switch (response['state']) {
        'wrongFile' => '请选择文件窗口中指定的个人服务包，保留原文件名。',
        'mismatch' => '服务包摘要不匹配，请勿解压或运行。',
        'unsafe' => '请直接选择本人持有、权限安全的服务包原文件。',
        'invalidPin' ||
        'unavailable' ||
        'changed' ||
        'unsupported' => _errors[response['state']]!,
        _ => _unknown,
      };
    }
    final revision = response['revision'], digest = response['digest'];
    if (response.length != 3 ||
        response['state'] != 'archiveVerified' ||
        revision is! String ||
        !RegExp(r'^[a-f0-9]{12}$').hasMatch(revision) ||
        digest is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      return _unknown;
    }
    return '服务包与桌面版本匹配（$revision）。\nSHA-256  $digest\n未解压或启动程序。解压后请另行核验 Worker。';
  }

  Future<void> _inspect({bool archive = false}) async {
    if (_busy) return;
    final process = _includeProcess && !archive;
    final input = process ? _pid.text : '';
    if (process &&
        (!RegExp(r'^[1-9][0-9]{0,9}$').hasMatch(input) ||
            int.parse(input) < 2 ||
            int.parse(input) > 2147483647)) {
      setState(() => _message = '请输入有效的进程号，或取消进程核验。');
      return;
    }
    final ticket = ++_generation;
    _expire?.cancel();
    setState(() {
      _message = null;
      _pid.clear();
      _busy = true;
    });
    String result;
    try {
      final reply = await _channel.invokeMethod<Object?>(
        archive ? 'inspectPersonalArchive' : 'inspectLocalWorker',
        input,
      );
      result = archive
          ? _archiveResult(reply)
          : _describe(reply, input.isNotEmpty);
    } on MissingPluginException {
      result = _errors['unsupported']!;
    } on PlatformException catch (error) {
      result = error.code == 'PICKER_BUSY' ? '请先关闭其他选择窗口。' : _unknown;
    } catch (_) {
      result = _unknown;
    }
    if (!mounted || ticket != _generation) return;
    setState(() {
      _message = result;
      _busy = false;
    });
    _expire = Timer(const Duration(minutes: 1), () {
      if (mounted && ticket == _generation) setState(_clear);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.macOS) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('本机 Worker', style: Theme.of(context).textTheme.titleMedium),
        const Text(
          '下载后可先离线核验个人服务包。解压后选择 bin/orange-worker 核对程序。不会读取配置、启动程序或接单。',
        ),
        Wrap(
          spacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('inspect-personal-archive'),
              onPressed: _busy ? null : () => _inspect(archive: true),
              icon: const Icon(Icons.inventory_2_outlined),
              label: const Text('核验服务包'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('inspect-local-worker'),
              onPressed: _busy ? null : _inspect,
              icon: const Icon(Icons.fact_check_outlined),
              label: Text(_busy ? '等待文件核验…' : '选择并核验程序'),
            ),
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _clear();
                      _includeProcess = !_includeProcess;
                    }),
              child: Text(_includeProcess ? '取消进程核验' : '同时核验进程'),
            ),
          ],
        ),
        if (_includeProcess)
          TextField(
            key: const ValueKey('local-worker-pid'),
            controller: _pid,
            enabled: !_busy,
            keyboardType: TextInputType.number,
            enableSuggestions: false,
            autocorrect: false,
            enableIMEPersonalizedLearning: false,
            decoration: const InputDecoration(
              labelText: '本机 Worker 进程号 (PID)',
              helperText: '只核对指定进程，不扫描其他应用。',
              helperMaxLines: 3,
            ),
            onChanged: (_) {
              _expire?.cancel();
              if (_message != null) setState(() => _message = null);
            },
          ),
        if (_message case final message?)
          Semantics(liveRegion: true, child: Text(message)),
        const Divider(height: 24),
      ],
    );
  }
}
