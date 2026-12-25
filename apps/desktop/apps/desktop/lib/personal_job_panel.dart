import 'dart:async';

import 'package:flutter/material.dart';

import 'personal_identity.dart';

import 'package:flutter/services.dart';

import 'ledger_amount.dart';
import 'src/rust/api/account.dart'
    show PersonalApiEndpoint, personalApiEndpoint;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/personal_jobs.dart' as jobs;

/// Recovery reads metadata only. A local bookmark never substitutes for a
/// fresh authorization decision, even for a terminal job.
class PersonalJobPanel extends StatefulWidget {
  const PersonalJobPanel({super.key, required this.handle, this.otherIdentity});
  final VisibleIdentity? otherIdentity;
  final String handle;
  @override
  State<PersonalJobPanel> createState() => PersonalJobPanelState();
}

class PersonalJobPanelState extends State<PersonalJobPanel>
    with WidgetsBindingObserver {
  final _expansion = ExpansibleController();
  final _focus = FocusNode(skipTraversal: true);
  PersonalIdentity? get visibleIdentity {
    final job = _result;
    return job == null ? null : (userId: job.userId, ownerId: job.ownerId);
  }

  void showRecovery() {
    if (!_expansion.isExpanded) _expansion.expand();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_expanded) return;
      _focus.requestFocus();
      Scrollable.ensureVisible(
        context,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 180),
      );
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  final _proof = TextEditingController();
  jobs.JobLogin? _login;
  bool _linked = false;
  bool _manualLink = false;
  String get _access =>
      _linked ? 'paired:${_login!.pairingHandle}' : _credential.text;
  final _credential = TextEditingController();
  final _certificate = TextEditingController();
  final _job = TextEditingController();
  PersonalApiEndpoint? _endpoint;
  jobs.PersonalJobStatus? _result;
  Timer? _timer;
  Timer? _loginTimer;
  int _generation = 0;
  bool _expanded = false;
  bool _busy = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void _invalidate({
    String? handle,
    bool reset = false,
    bool awaitingBrowser = false,
  }) {
    _timer?.cancel();
    _generation++;
    if (_busy) {
      unawaited(_cancelPending(handle ?? widget.handle));
    }
    _busy = false;
    _result = null;
    _notice = null;
    if (reset) {
      _proof.clear();
      if (!awaitingBrowser) {
        _loginTimer?.cancel();
        final login = _login;
        _linked = false;
        _login = null;
        _manualLink = false;
        if (login != null) unawaited(_retire(handle ?? widget.handle, login));
      }
      _credential.clear();
      _certificate.clear();
      _job.clear();
      _endpoint = null;
    }
  }

  Future<void> _cancelPending(String handle) async {
    try {
      await jobs.clearPersonalJobRead(handle: handle);
    } catch (_) {
      // The host may already be closed. Generation checks still discard its reply.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _invalidate(reset: true);
    _focus.dispose();
    _expansion.dispose();
    _proof.dispose();
    _credential.dispose();
    _certificate.dispose();
    _job.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant PersonalJobPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.handle != widget.handle) {
      _invalidate(handle: oldWidget.handle, reset: true);
      if (_expanded) _discover();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      final waiting = _login != null && !_linked && !_busy;
      setState(() => _invalidate(reset: true, awaitingBrowser: waiting));
    } else if (_expanded && _endpoint == null) {
      _discover();
    }
  }

  bool current(int ticket) => mounted && _expanded && _generation == ticket;

  Future<void> _discover({bool keepNotice = false}) async {
    final ticket = ++_generation;
    try {
      final target = await personalApiEndpoint(handle: widget.handle);
      if (current(ticket)) {
        setState(() {
          _endpoint = target;
          if (!keepNotice) _notice = null;
        });
      }
    } catch (_) {
      if (current(ticket)) setState(() => _notice = '未能核对作业服务地址。');
    }
  }

  Future<bool> _retire(String handle, jobs.JobLogin login) async {
    try {
      await jobs.disconnectJobLogin(
        handle: handle,
        pairingHandle: login.pairingHandle,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  void _expireAfter(jobs.JobLogin login, Duration lifetime) {
    _loginTimer?.cancel();
    _loginTimer = Timer(lifetime, () {
      if (!mounted || _login != login) return;
      final connected = _linked;
      setState(() {
        _invalidate(reset: true);
        _notice = connected ? '本机只读授权已到期，请重新登录。' : '配对已超时，请重新开始。';
      });
      if (_expanded) _discover(keepNotice: true);
    });
  }

  Future<void> _startLogin() async {
    final target = _endpoint;
    if (_busy || target == null || _login != null || !_expanded) return;
    final pem = _certificate.text.trim();
    final handle = widget.handle;
    _invalidate();
    final ticket = ++_generation;
    setState(() {
      _busy = true;
      _credential.clear();
      _job.clear();
    });
    try {
      final login = await jobs.beginJobLogin(
        handle: handle,
        localCertificatePem: pem.isEmpty ? null : pem,
      );
      if (!current(ticket)) {
        await _retire(handle, login);
        return;
      }
      final uri = Uri.tryParse(login.loginUrl);
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          uri.origin != target.origin ||
          uri.path != '/api/v1/auth/desktop-job' ||
          uri.hasFragment ||
          uri.queryParameters['grant'] != login.pairingId ||
          uri.queryParametersAll.length != 2 ||
          uri.queryParametersAll.values.any((values) => values.length != 1) ||
          !RegExp(r'^[a-f0-9]{64}$')
              .hasMatch(uri.queryParameters['verifier'] ?? '')) {
        await _retire(handle, login);
        throw StateError('Invalid login target');
      }
      if (!current(ticket)) return;
      setState(() {
        _login = login;
        _busy = false;
        _certificate.clear();
        _manualLink = true;
      });
      _expireAfter(login, const Duration(minutes: 8));
      try {
        final opened = await const MethodChannel('orange_agent/platform')
            .invokeMethod<bool>('openPersonalJobLogin', login.loginUrl);
        if (mounted && _login == login && opened == true) {
          setState(() => _manualLink = false);
        }
      } on PlatformException {
        // Show only the verified login URL if the system could not launch it.
      } on MissingPluginException {
        // The user may open the bound URL in their browser on other platforms.
      }
    } catch (_) {
      if (current(ticket)) {
        setState(() {
          _busy = false;
          _notice = '无法开始配对，请核对服务地址与证书。';
        });
      }
    }
  }

  Future<void> _confirmLogin() async {
    final login = _login;
    if (login == null || _linked || _busy || !_expanded) return;
    final code = _proof.text.trim();
    final ticket = ++_generation;
    setState(() {
      _proof.clear();
      _busy = true;
      _notice = null;
    });
    try {
      final lifetime = await jobs.confirmJobLogin(
        handle: widget.handle,
        pairingHandle: login.pairingHandle,
        proof: code,
      );
      if (current(ticket)) {
        setState(() {
          _expireAfter(login, Duration(seconds: lifetime));
          _linked = true;
          _busy = false;
        });
      }
    } catch (error) {
      if (!current(ticket)) return;
      setState(() {
        _busy = false;
        final code = error is BridgeError ? error.code : '';
        _notice = switch (code) {
          'JOB_LOGIN_CODE_INVALID' ||
          'JOB_LOGIN_REFUSED' => '配对码无效或已过期。请核对配对编号，必要时取消后重新登录。',
          'JOB_LOGIN_EXPIRED' => '本机配对已到期，请取消后重新开始。',
          'JOB_LOGIN_UNSUPPORTED' => '当前服务版本不支持桌面登录。',
          _ => '授权结果未确认。请取消配对后重新登录。',
        };
      });
    }
  }

  Future<void> _endLogin() async {
    final login = _login;
    if (login == null) return;
    final handle = widget.handle;
    _invalidate();
    final ticket = ++_generation;
    setState(() {
      _login = null;
      _linked = false;
      _busy = true;
      _proof.clear();
      _job.clear();
    });
    _loginTimer?.cancel();
    final closed = await _retire(handle, login);
    if (current(ticket)) {
      setState(() {
        _busy = false;
        _notice = closed ? '本机配对已断开。' : '本机已清空授权，服务端撤销尚未确认。授权最长有效十分钟。';
      });
    }
  }

  Future<void> _query({bool refresh = false, bool forget = false}) async {
    if (!_expanded || _busy || _endpoint == null || _access.isEmpty) {
      return;
    }
    final previous = _result;
    if ((refresh || forget) && previous == null) return;
    final ticket = ++_generation;
    final requested = _job.text.trim();
    final pem = _certificate.text.trim();
    _timer?.cancel();
    setState(() {
      _busy = true;
      if (!refresh) _result = null;
      _notice = null;
    });
    try {
      if (forget) {
        await jobs.forgetPersonalJob(
          handle: widget.handle,
          credential: _access,
          localCertificatePem: pem.isEmpty ? null : pem,
          expectedJobId: previous!.jobId,
        );
        if (current(ticket)) {
          setState(() {
            _job.clear();
            _notice = '已清除本机记录，远程作业未改变。';
          });
        }
        return;
      }
      final job = await jobs.readPersonalJob(
        handle: widget.handle,
        credential: _access,
        localCertificatePem: pem.isEmpty ? null : pem,
        jobId: refresh
            ? previous!.jobId
            : (requested.isEmpty ? null : requested),
      );
      if (!current(ticket)) return;
      if (refresh &&
          (previous!.jobId != job.jobId ||
              previous.userId != job.userId ||
              previous.ownerId != job.ownerId)) {
        setState(() {
          _credential.clear();
          _result = null;
          _notice = '作业或账户已变化，请重新授权。';
        });
        return;
      }
      if (!canDisplayPersonalRead(
        widget.otherIdentity,
        job.userId,
        job.ownerId,
      )) {
        setState(() {
          _credential.clear();
          _job.clear();
          _result = null;
          _notice = accountConflict;
        });
        return;
      }
      setState(() => _result = job);
      _timer = Timer(const Duration(seconds: 5), () {
        if (current(ticket)) _query(refresh: true);
      });
    } catch (error) {
      if (!current(ticket)) return;
      final code = error is BridgeError ? error.code : '';
      setState(() {
        _result = null;
        if (code == 'ACCOUNT_KEY_INACTIVE' || code == 'ACCOUNT_SCOPE_DENIED') {
          final login = _login;
          if (login != null) {
            _loginTimer?.cancel();
            _linked = false;
            _login = null;
            unawaited(_retire(widget.handle, login));
          }
          _credential.clear();
          _job.clear();
        }
        _notice = switch (code) {
          'JOB_BOOKMARK_MISSING' => '此账户没有本机记录，请输入原作业编号。',
          'JOB_NOT_FOUND' => '暂未查到原作业。请核对编号，避免重复提交。',
          'JOB_ID_INVALID' => '请核对原作业编号。',
          'ACCOUNT_KEY_INACTIVE' || 'ACCOUNT_SCOPE_DENIED' => '作业授权已失效，请重新授权。',
          'ACCOUNT_KEY_INVALID' => '请输入作业专用的 oj1 密钥。',
          'ACCOUNT_CONNECTION_FAILED' ||
          'ACCOUNT_CERTIFICATE_INVALID' => '无法验证连接，请检查服务和证书后重试。',
          'JOB_BOOKMARK_UNAVAILABLE' => '无法核对本机作业记录，请检查存储空间和目录权限。',
          _ => '无法确认作业状态，请重试。没有提交新订单。',
        };
      });
    } finally {
      if (current(ticket)) setState(() => _busy = false);
    }
  }

  String _state(String value) => switch (value) {
    'queued' => '排队中',
    'running' => '运行中',
    'cancelling' => '正在取消',
    'succeeded' => '已完成',
    'failed' => '失败',
    'cancelled' => '已取消',
    'pending' => '待结算',
    'settled' => '已结算',
    'reversed' => '已冲正',
    _ => '待确认',
  };

  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      controller: _expansion,
      title: Focus(focusNode: _focus, child: const Text('恢复个人远程作业')),
      leading: const Icon(Icons.history),
      onExpansionChanged: (expanded) {
        setState(() {
          _expanded = expanded;
          _invalidate(reset: true);
        });
        if (expanded) _discover();
      },
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_endpoint case final endpoint?) ...[
          Text('只读查询 · ${endpoint.origin}'),
          const Text('每个账户在本机记住最近一次查询的作业。编号留空可恢复该记录，不会重新下单。'),
          if (_login == null && endpoint.allowLocalDevelopmentCertificate)
            TextField(
              key: const ValueKey('job-ca'),
              controller: _certificate,
              minLines: 2,
              maxLines: 4,
              keyboardType: TextInputType.multiline,
              decoration: const InputDecoration(labelText: '作业服务开发证书'),
              onChanged: (_) => setState(() => _invalidate()),
            ),
          if (_login == null) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const ValueKey('job-login'),
              onPressed: _busy ? null : _startLogin,
              icon: const Icon(Icons.open_in_browser),
              label: const Text('登录并配对桌面端'),
            ),
            TextField(
              key: const ValueKey('job-grant'),
              controller: _credential,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              enableIMEPersonalizedLearning: false,
              decoration: const InputDecoration(labelText: '作业只读密钥（oj1）'),
              onChanged: (_) => setState(() => _invalidate()),
            ),
          ] else if (!_linked) ...[
            const SizedBox(height: 12),
            SelectableText('配对编号 ${_login!.pairingId}'),
            const Text('在系统浏览器完成登录，核对编号。确认后仅可查看本人作业状态与费用，最长十分钟，不能下单、取消或读取文件。'),
            if (_manualLink) SelectableText(_login!.loginUrl),
            TextField(
              key: const ValueKey('job-proof'),
              controller: _proof,
              enableSuggestions: false,
              autocorrect: false,
              obscureText: true,
              enableIMEPersonalizedLearning: false,
              decoration: const InputDecoration(labelText: '一次性配对码（三分钟内有效）'),
              onChanged: (_) => setState(() {}),
            ),
            Wrap(
              spacing: 12,
              children: [
                FilledButton(
                  onPressed: _busy || _proof.text.trim().isEmpty
                      ? null
                      : _confirmLogin,
                  child: const Text('确认只读授权'),
                ),
                TextButton(onPressed: _endLogin, child: const Text('取消配对')),
              ],
            ),
          ] else ...[
            const Text('已连接个人作业服务 · 只读授权'),
            TextButton(onPressed: _endLogin, child: const Text('断开授权')),
          ],
          if (_login == null || _linked) ...[
            TextField(
              key: const ValueKey('job-id'),
              controller: _job,
              decoration: const InputDecoration(labelText: '原作业编号（可留空）'),
              onChanged: (_) => setState(() => _invalidate()),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: _busy || _access.isEmpty ? null : () => _query(),
                  child: const Text('查询原作业'),
                ),
                if (_login == null)
                  TextButton(
                    onPressed: () {
                      setState(() => _invalidate(reset: true));
                      _discover();
                    },
                    child: const Text('清除作业密钥和结果'),
                  ),
                if (_result != null)
                  TextButton(
                    onPressed: _busy ? null : () => _query(forget: true),
                    child: const Text('忘记本机作业记录'),
                  ),
              ],
            ),
          ],
        ] else if (_expanded && _notice != null)
          TextButton(onPressed: _discover, child: const Text('重试核对作业服务')),
        if (_busy && _result == null) const LinearProgressIndicator(),
        if (_notice case final notice?) Text(notice),
        if (_result case final job?) ...[
          const Text('作业提交人 · 只读状态与费用'),
          SelectableText('作业归属账户 ${job.ownerId}'),
          SelectableText('作业编号 ${job.jobId}'),
          Text(
            '执行 ${_state(job.executionState)} · 结算 ${_state(job.settlementState)}',
          ),
          Text(
            '预留 ${ledgerAmount(job.reserved)} · 实际费用 ${job.charge == null ? "待确认" : ledgerValue(job.charge!)}',
          ),
        ],
      ],
    ),
  );
}
