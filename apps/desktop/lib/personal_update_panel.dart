import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/rust/api/host.dart' show HostView;
import 'worker_drain.dart';

typedef _Report = Map<String, String>;

class PersonalUpdatePanel extends StatefulWidget {
  const PersonalUpdatePanel({
    super.key,
    required this.host,
    required this.drain,
    required this.showSupply,
  });
  final HostView host;
  final WorkerDrain Function() drain;
  final VoidCallback showSupply;
  @override
  State<PersonalUpdatePanel> createState() => _PersonalUpdatePanelState();
}

class _PersonalUpdatePanelState extends State<PersonalUpdatePanel>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('orange_agent/platform');
  static const _status = 'desktopUpdateStatus',
      _inspect = 'inspectDesktopPackage',
      _check = 'checkDesktopUpdate',
      _download = 'downloadDesktopUpdate';
  static const _problems = {
    'unconfigured': '未配置可信更新源，未发起网络请求。',
    'signatureInvalid': '签名校验未通过。',
    'identityInvalid': '无法核实应用来源或发布者身份。',
    'changed': '文件摘要或已确认的更新内容发生变化。',
    'expired': '更新清单尚未生效或已过期，请重新检查。',
    'stale': '拒绝过旧或与已有记录冲突的版本。',
    'revoked': '此版本已撤销或低于最低允许版本。',
    'incompatible': '系统或协议不兼容。',
    'invalidManifest': '无法核对更新清单。',
    'fileRefused': '无法安全读取或保存文件，请核对文件及权限。',
    'downloadFailed': '未能完成下载，请检查网络后重试。',
    'unavailable': '当前平台或构建无法提供更新核验。',
    'busy': '另一个核验或文件选择尚未结束。',
  };
  bool _expanded = false;
  int _epoch = 0;
  Timer? _timer;
  String? _busy, _issue;
  _Report? _current, _selection;
  WorkerDrain _drain = WorkerDrain.unverified;
  final _version = RegExp(r'^\d{1,4}\.\d{1,4}(?:\.\d{1,4})?$');
  final _code = RegExp(r'^[0-9a-f]{40}$');
  final _digest = RegExp(r'^[0-9a-f]{64}$');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant PersonalUpdatePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.host.handle != widget.host.handle) {
      _stop();
      if (_expanded) _start();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_expanded) return;
    if (state != AppLifecycleState.resumed) {
      setState(() => _drain = WorkerDrain.unverified);
    } else {
      _tick();
    }
  }

  void _stop() {
    ++_epoch;
    _timer?.cancel();
    _busy = null;
    _issue = null;
    _selection = null;
    _current = null;
    _drain = WorkerDrain.unverified;
  }

  void _start() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    unawaited(_request(_status));
  }

  void _tick() {
    if (!mounted || !_expanded) return;
    final state = WidgetsBinding.instance.lifecycleState;
    final drain = (state == null || state == AppLifecycleState.resumed)
        ? widget.drain()
        : WorkerDrain.unverified;
    final expired = _selection?['expires'] != null && !_validUntil(_selection!);
    if (_drain == drain && !expired) return;
    setState(() {
      _drain = drain;
      if (expired) {
        _selection = null;
        _issue = 'expired';
      }
    });
  }

  bool _validUntil(_Report r) =>
      (int.tryParse(r['expires'] ?? '') ?? 0) >
      DateTime.now().millisecondsSinceEpoch ~/ 1000;
  bool _verifiedCurrent(_Report r) =>
      r['state'] == 'current' &&
      r['platform'] == 'macos-arm64' &&
      _version.hasMatch(r['version'] ?? '') &&
      _version.hasMatch(r['system'] ?? '') &&
      _version.hasMatch(r['minimumOS'] ?? '') &&
      _version.hasMatch(r['modelOS'] ?? '') &&
      _code.hasMatch(r['identity'] ?? '') &&
      _code.hasMatch(r['worker'] ?? '') &&
      _code.hasMatch(r['runtime'] ?? '') &&
      r['runtime'] == widget.host.runtimeSourceCommit &&
      RegExp(r'^[1-9]\d{0,9}$').hasMatch(r['build'] ?? '') &&
      r['protocol'] == '1' &&
      const {'local', 'publisher'}.contains(r['signature']) &&
      const {'unconfigured', 'configured', 'untrusted'}.contains(r['channel']);
  bool get _trusted =>
      _current?['signature'] == 'publisher' &&
      _current?['channel'] == 'configured';
  bool _candidate(_Report v) {
    final n = int.tryParse(v['build'] ?? '');
    final size = int.tryParse(v['size'] ?? '');
    return _trusted &&
        _validUntil(v) &&
        n != null &&
        n > int.parse(_current!['build']!) &&
        size != null &&
        size > 0 &&
        size <= 96 * 1024 * 1024 &&
        v['appCompatible'] == 'yes' &&
        v['modelCompatible'] == 'yes' &&
        _digest.hasMatch(v['archive'] ?? '') &&
        _digest.hasMatch(v['manifest'] ?? '') &&
        _code.hasMatch(v['runtime'] ?? '') &&
        _digest.hasMatch(v['worker'] ?? '') &&
        v['minProtocol'] == '1' &&
        (int.tryParse(v['maxProtocol'] ?? '') ?? 0) >= 1 &&
        const {'denied', 'allowed'}.contains(v['rollback']) &&
        const {'yes', 'no'}.contains(v['currentAllowed']);
  }

  Future<void> _request(String operation) async {
    if (_busy != null || !_expanded) return;
    final old = _selection;
    if (operation == _download &&
        (old == null || old['state'] != 'available' || !_candidate(old))) {
      setState(() {
        _selection = null;
        _issue = 'expired';
      });
      return;
    }
    if ((operation == _check || operation == _download) && !_trusted) return;
    final ticket = ++_epoch;
    setState(() {
      _busy = operation;
      _issue = null;
      _selection = null;
    });
    try {
      final data = await _channel.invokeMapMethod<String, String>(
        operation,
        operation == _download ? old!['manifest'] : null,
      );
      if (!mounted || !_expanded || ticket != _epoch) return;
      setState(() {
        if (data == null) {
          if (operation == _inspect || operation == _download) {
            _selection = old;
            return;
          }
          _issue = 'unavailable';
          return;
        }
        final state = data['state'];
        if (operation == _status) {
          if (_verifiedCurrent(data)) {
            _current = data;
          } else {
            _current = null;
            _issue = _problems.containsKey(state) ? state : 'identityInvalid';
          }
          return;
        }
        if (_problems.containsKey(state)) {
          _issue = state;
          return;
        }
        if (operation == _check &&
            state == 'upToDate' &&
            data['build'] == _current?['build'] &&
            _validUntil(data)) {
          _selection = data;
          return;
        }
        if (!_version.hasMatch(data['version'] ?? '') ||
            !_version.hasMatch(data['minimumOS'] ?? '') ||
            !_version.hasMatch(data['modelOS'] ?? '') ||
            !_digest.hasMatch(data['archive'] ?? '')) {
          _issue = 'invalidManifest';
          return;
        }
        if (operation == _inspect &&
            const {'localArchive', 'localApp'}.contains(state) &&
            const {'checkout', 'wallet'}.contains(data['label']) &&
            _code.hasMatch(data['worker'] ?? '') &&
            _code.hasMatch(data['runtime'] ?? '')) {
          _selection = data;
          return;
        }
        if (_candidate(data) &&
            ((operation == _check && state == 'available') ||
                (operation == _download &&
                    state == 'downloaded' &&
                    data['archive'] == old?['archive'] &&
                    data['manifest'] == old?['manifest'] &&
                    data['build'] == old?['build']))) {
          _selection = data;
          return;
        }
        _issue = 'invalidManifest';
      });
    } catch (e) {
      if (mounted && _expanded && ticket == _epoch) {
        setState(
          () => _issue = e is PlatformException && e.code == 'UPDATE_BUSY'
              ? 'busy'
              : 'unavailable',
        );
      }
    } finally {
      if (mounted && _expanded && ticket == _epoch) {
        setState(() => _busy = null);
        _tick();
      }
    }
  }

  String _requirements(_Report r) {
    final app = r['appCompatible'] == 'yes' ? '满足' : '未确认兼容';
    final model = r['modelCompatible'] == 'yes' ? '满足' : '未确认兼容';
    return '应用要求 macOS ${r["minimumOS"]} 或更高（$app）\n模型服务要求 macOS ${r["modelOS"]} 或更高（$model）';
  }

  Widget _result(_Report r) {
    final state = r['state'];
    if (state == 'upToDate') return const Text('已核对签名清单，当前构建与已发布版本一致。');
    final local = state == 'localArchive' || state == 'localApp';
    final label = r['label'] == 'wallet' ? '钱包版' : '测试充值版';
    return _box(local ? '已下载的开发包 · $label' : '已签名更新 · 构建 ${r["build"]}', [
      Text('版本 ${r["version"]} · macOS ARM64'),
      Text(_requirements(r)),
      SelectableText('SHA-256  ${r["archive"]}'),
      if (local) ...[
        Text(
          state == 'localApp'
              ? '应用签名与固定构建标识一致。上方摘要对应原始归档。'
              : '归档大小与摘要匹配。尚未核验解包后的应用签名。',
        ),
        const Text('仅识别历史开发包，不作为安装或回退授权。'),
      ] else ...[
        Text(
          '下载大小 ${r["size"]} 字节 · 协议 ${r["minProtocol"]} 至 ${r["maxProtocol"]}',
        ),
        if (r['currentAllowed'] == 'no') const Text('当前构建已被撤销或低于最低要求。'),
        Text(
          r['rollback'] == 'allowed' ? '清单允许回退到本版，回退前仍需再次核验。' : '清单不允许回退到当前构建。',
        ),
        if (state == 'downloaded')
          const Text('已保存并核对下载文件。尚未安装。')
        else
          FilledButton.icon(
            key: const ValueKey('update-download'),
            onPressed: _busy == null ? () => _request(_download) : null,
            icon: const Icon(Icons.download_outlined),
            label: const Text('下载并校验归档'),
          ),
      ],
    ]);
  }

  Widget _box(String title, List<Widget> children) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(16),
    margin: const EdgeInsets.only(top: 10),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        ...children,
      ],
    ),
  );
  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      key: const ValueKey('personal-updates'),
      title: const Text('版本与更新'),
      leading: const Icon(Icons.system_update_alt),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      onExpansionChanged: (open) {
        setState(() {
          _expanded = open;
          _stop();
        });
        if (open) _start();
      },
      children: [
        if (_busy != null) ...[
          const LinearProgressIndicator(),
          Text(switch (_busy) {
            _download => '正在下载并复核发布签名与文件摘要…',
            _inspect => '正在核对所选开发包…',
            _ => '正在核对版本与签名…',
          }),
        ],
        if (_current case final r?) ...[
          _box('当前安装 · ${r["version"]}（构建 ${r["build"]}）', [
            Text('macOS ${r["system"]} · ARM64 · 协议 ${r["protocol"]}'),
            SelectableText('签名标识 ${r["identity"]}'),
            Text(
              'Runtime ${r["runtime"]!.substring(0, 12)} · Worker ${r["worker"]!.substring(0, 12)}',
            ),
            Text(_requirements(r)),
            Text(
              _trusted
                  ? '应用发布者已核实，更新清单仍需单独验签。'
                  : r['channel'] == 'untrusted'
                  ? '无法确认发布者，已禁用在线更新。'
                  : '本地签名校验通过。未配置可信更新源，不会在线下载。',
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (_trusted)
                  FilledButton(
                    key: const ValueKey('update-check'),
                    onPressed: _busy == null ? () => _request(_check) : null,
                    child: const Text('检查更新'),
                  ),
                OutlinedButton.icon(
                  key: const ValueKey('update-local'),
                  onPressed: _busy == null ? () => _request(_inspect) : null,
                  icon: const Icon(Icons.fact_check_outlined),
                  label: const Text('核验已下载的开发包'),
                ),
              ],
            ),
          ]),
        ] else if (_busy == null)
          TextButton(
            onPressed: () => _request(_status),
            child: const Text('重新核验当前版本'),
          ),
        if (_issue != null)
          Semantics(
            liveRegion: true,
            child: Text('${_problems[_issue]} 已保留当前版本。'),
          ),
        if (_selection case final candidate?) _result(candidate),
        _box('个人供给设备 · 排空状态', [
          Text(_drain.label, key: const ValueKey('update-drain')),
          const Text('只反映最近获授权的设备记录。请单独确认本机 Worker 进程；退出桌面不会停止供给。'),
          TextButton.icon(
            onPressed: widget.showSupply,
            icon: const Icon(Icons.dns_outlined),
            label: const Text('核对设备与接单策略'),
          ),
        ]),
        _box('安装与回退', [
          const Text('本版只提供检查与下载，不会替换运行中的应用。安装前请先保存任务、排空供给，并保留已验证的上一版。'),
          if (_selection?['rollback'] == null) const Text('当前没有经发布者确认的回退目标。'),
        ]),
      ],
    ),
  );
}
