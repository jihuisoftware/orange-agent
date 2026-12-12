import 'dart:async';

import 'package:flutter/material.dart';

import 'src/rust/api/account.dart'
    show PersonalApiEndpoint, personalApiEndpoint;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/personal_jobs.dart' as jobs;

/// Recovery reads metadata only. A local bookmark never substitutes for a
/// fresh authorization decision, even for a terminal job.
class PersonalJobPanel extends StatefulWidget {
  const PersonalJobPanel({super.key, required this.handle});
  final String handle;
  @override
  State<PersonalJobPanel> createState() => _PersonalJobPanelState();
}

class _PersonalJobPanelState extends State<PersonalJobPanel>
    with WidgetsBindingObserver {
  final _credential = TextEditingController();
  final _certificate = TextEditingController();
  final _job = TextEditingController();
  PersonalApiEndpoint? _endpoint;
  jobs.PersonalJobStatus? _result;
  Timer? _timer;
  int _generation = 0;
  bool _expanded = false;
  bool _busy = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void _invalidate({String? handle, bool reset = false}) {
    _timer?.cancel();
    _generation++;
    if (_busy) {
      unawaited(_cancelPending(handle ?? widget.handle));
    }
    _busy = false;
    _result = null;
    _notice = null;
    if (reset) {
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
    _invalidate();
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
      setState(() => _invalidate(reset: true));
    } else if (_expanded && _endpoint == null) {
      _discover();
    }
  }

  bool current(int ticket) => mounted && _expanded && _generation == ticket;

  Future<void> _discover() async {
    final ticket = ++_generation;
    try {
      final target = await personalApiEndpoint(handle: widget.handle);
      if (current(ticket)) {
        setState(() {
          _endpoint = target;
          _notice = null;
        });
      }
    } catch (_) {
      if (current(ticket)) setState(() => _notice = '未能核对作业服务地址。');
    }
  }

  Future<void> _query({bool refresh = false, bool forget = false}) async {
    if (!_expanded || _busy || _endpoint == null || _credential.text.isEmpty) {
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
          credential: _credential.text,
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
        credential: _credential.text,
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
      title: const Text('恢复个人远程作业'),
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
          if (endpoint.allowLocalDevelopmentCertificate)
            TextField(
              key: const ValueKey('job-ca'),
              controller: _certificate,
              minLines: 2,
              maxLines: 4,
              keyboardType: TextInputType.multiline,
              decoration: const InputDecoration(labelText: '作业服务开发证书'),
              onChanged: (_) => setState(() => _invalidate()),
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
                onPressed: _busy || _credential.text.isEmpty
                    ? null
                    : () => _query(),
                child: const Text('查询原作业'),
              ),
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
        ] else if (_expanded && _notice != null)
          TextButton(onPressed: _discover, child: const Text('重试核对作业服务')),
        if (_busy && _result == null) const LinearProgressIndicator(),
        if (_notice case final notice?) Text(notice),
        if (_result case final job?) ...[
          SelectableText('作业编号 ${job.jobId}'),
          Text(
            '执行 ${_state(job.executionState)} · 结算 ${_state(job.settlementState)}',
          ),
          Text('预留 ${job.reserved} 微积分 · 实际费用 ${job.charge ?? "待确认"}'),
        ],
      ],
    ),
  );
}
