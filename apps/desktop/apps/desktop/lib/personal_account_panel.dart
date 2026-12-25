import 'dart:async';

import 'package:flutter/material.dart';

import 'personal_identity.dart';

import 'ledger_amount.dart';
import 'src/rust/api/account.dart' as api;
import 'src/rust/api/host.dart' show BridgeError;

enum PersonalReadScope { wallet, budgets, earnings }

class PersonalAccountPanel extends StatefulWidget {
  const PersonalAccountPanel({
    super.key,
    required this.handle,
    this.otherIdentity,
    this.showStatement,
  });
  final VisibleIdentity? otherIdentity;
  final VoidCallback? showStatement;
  final String handle;
  @override
  State<PersonalAccountPanel> createState() => PersonalAccountPanelState();
}

class PersonalAccountPanelState extends State<PersonalAccountPanel>
    with WidgetsBindingObserver {
  final _expansion = ExpansibleController();
  final _focus = FocusNode(skipTraversal: true);
  PersonalIdentity? get visibleIdentity {
    final user = _wallet?.userId ?? _budgets?.userId ?? _earnings?.userId;
    final owner = _wallet?.ownerId ?? _budgets?.ownerId ?? _earnings?.ownerId;
    return user == null || owner == null
        ? null
        : (userId: user, ownerId: owner);
  }

  bool _mayShow(String user, String owner) {
    if (canDisplayPersonalRead(widget.otherIdentity, user, owner)) return true;
    _forget();
    setState(() => _issue = accountConflict);
    return false;
  }

  void openScope(PersonalReadScope scope) {
    if (_scope != scope.name) {
      setState(() {
        _clear();
        _keyText.clear();
        _scope = scope.name;
      });
      if (_open && _endpoint == null) _loadEndpoint();
    }
    if (!_expansion.isExpanded) _expansion.expand();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_open) return;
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

  final _keyText = TextEditingController();
  final _certificate = TextEditingController();
  final List<String?> _history = [];
  String? _cursor;
  api.PersonalApiEndpoint? _endpoint;
  api.RemoteWalletView? _wallet;
  api.RemoteBudgetPage? _budgets;
  api.RemoteIncomePage? _earnings;
  api.RemoteBudgetClosure? _closure;
  Timer? _refresh;
  String? _issue;
  String _scope = 'wallet';
  int _generation = 0;
  bool _open = false, _busy = false;
  bool _active = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    _generation++;
    _refresh?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _focus.dispose();
    _expansion.dispose();
    _keyText.dispose();
    _certificate.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    _active = state == AppLifecycleState.resumed;
    if (!_active) {
      _endpoint = null;
      _forget();
    } else if (_open && _endpoint == null) {
      _loadEndpoint();
    }
  }

  @override
  void didUpdateWidget(covariant PersonalAccountPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.handle != oldWidget.handle) {
      _certificate.clear();
      _forget();
      _endpoint = null;
      if (_open) _loadEndpoint();
    }
  }

  String _eligibleTime(String epoch) {
    final seconds = int.tryParse(epoch);
    if (seconds == null || seconds > 8640000000000) return 'Unix $epoch';
    final time = DateTime.fromMillisecondsSinceEpoch(
      seconds * 1000,
      isUtc: true,
    );
    return time.toIso8601String();
  }

  void _clear() {
    _refresh?.cancel();
    _closure = null;
    _generation++;
    _wallet = null;
    _earnings = null;
    _budgets = null;
    _issue = null;
    _cursor = null;
    _history.clear();
    _busy = false;
  }

  void _forget() {
    setState(() {
      _clear();
      _keyText.clear();
    });
  }

  Future<void> _loadEndpoint() async {
    if (!_active) return;
    final ticket = ++_generation;
    setState(() {
      _endpoint = null;
      _issue = null;
    });
    try {
      final endpoint = await api.personalApiEndpoint(handle: widget.handle);
      if (mounted && _open && ticket == _generation) {
        setState(() => _endpoint = endpoint);
      }
    } catch (_) {
      if (mounted && ticket == _generation) {
        setState(() => _issue = '无法核对本应用的服务地址。');
      }
    }
  }

  Future<void> _read({
    String? cursor,
    bool previous = false,
    bool refresh = false,
    String? root,
  }) async {
    if (!_open || _busy || _endpoint == null || _keyText.text.isEmpty) return;
    final priorWallet = _wallet;
    final prior = _budgets;
    final priorIncome = _earnings;
    if (root != null &&
        (prior == null ||
            !prior.data.any((item) => item.rootBudgetId == root))) {
      return;
    }
    _refresh?.cancel();
    final priorCursor = _cursor;
    final ticket = ++_generation;
    final pem = _certificate.text.trim();
    setState(() {
      _busy = true;
      if (!refresh) {
        _wallet = null;
        _earnings = null;
        if (root == null) _budgets = null;
        _closure = null;
      }
      _issue = null;
    });
    try {
      if (root != null && prior != null) {
        final status = await api.readPersonalBudgetClosure(
          handle: widget.handle,
          credential: _keyText.text,
          localCertificatePem: pem.isEmpty ? null : pem,
          rootBudgetId: root,
          expectedUserId: prior.userId,
          expectedOwnerId: prior.ownerId,
        );
        if (!mounted || ticket != _generation || !_open) return;
        setState(() => _closure = status);
      } else if (_scope == 'wallet') {
        final wallet = await api.readPersonalWallet(
          handle: widget.handle,
          credential: _keyText.text,
          localCertificatePem: pem.isEmpty ? null : pem,
        );
        if (!mounted || ticket != _generation || !_open) return;
        if (priorWallet != null &&
            (wallet.ownerId != priorWallet.ownerId ||
                wallet.userId != priorWallet.userId)) {
          _forget();
          setState(() => _issue = '账户身份已变化，请重新输入密钥。');
          return;
        }
        if (!_mayShow(wallet.userId, wallet.ownerId)) return;
        setState(() => _wallet = wallet);
      } else {
        api.RemoteBudgetPage? budgets;
        api.RemoteIncomePage? income;
        if (_scope == 'earnings') {
          income = await api.readProviderEarnings(
            handle: widget.handle,
            credential: _keyText.text,
            localCertificatePem: pem.isEmpty ? null : pem,
            after: cursor,
            limit: 25,
          );
        } else {
          budgets = await api.readPersonalBudgets(
            handle: widget.handle,
            credential: _keyText.text,
            localCertificatePem: pem.isEmpty ? null : pem,
            after: cursor,
            limit: 25,
          );
        }
        if (!mounted || ticket != _generation || !_open) return;
        if (!_mayShow(
          budgets?.userId ?? income!.userId,
          budgets?.ownerId ?? income!.ownerId,
        )) {
          return;
        }
        final oldOwner = prior?.ownerId ?? priorIncome?.ownerId;
        final oldUser = prior?.userId ?? priorIncome?.userId;
        if (oldOwner != null &&
            ((budgets?.ownerId ?? income?.ownerId) != oldOwner ||
                (budgets?.userId ?? income?.userId) != oldUser)) {
          _forget();
          setState(() => _issue = '账户身份已变化，请重新输入密钥。');
          return;
        }
        setState(() {
          if (!refresh) {
            if (previous) {
              _history.removeLast();
            } else if (cursor != null) {
              _history.add(priorCursor);
            } else {
              _history.clear();
            }
          }
          _cursor = cursor;
          _budgets = budgets;
          _earnings = income;
        });
      }
      _refresh = Timer(const Duration(seconds: 5), () {
        if (mounted && ticket == _generation && _open) {
          _read(cursor: cursor, root: root, refresh: true);
        }
      });
    } catch (e) {
      if (!mounted || ticket != _generation) return;
      final code = e is BridgeError ? e.code : '';
      setState(() {
        _cursor = null;
        _wallet = null;
        _budgets = null;
        _earnings = null;
        _closure = null;
        _history.clear();
        if (code == 'ACCOUNT_KEY_INACTIVE') _keyText.clear();
        _issue = switch (code) {
          'ACCOUNT_KEY_INACTIVE' =>
            _scope == 'earnings'
                ? '收益密钥已失效，请重新登记供给收益密钥。'
                : '密钥已失效，请在用户 Web 核对有效期或重新登记。',
          'ACCOUNT_SCOPE_DENIED' => '这把密钥没有所选读取权限。',
          'ACCOUNT_KEY_INVALID' => '密钥格式无效，请重新粘贴完整密钥。',
          'ACCOUNT_CERTIFICATE_INVALID' => '请提供本机开发服务对应的单张公开证书。',
          'ACCOUNT_CONNECTION_FAILED' => '无法建立已验证的服务连接，请核对服务和证书。',
          'ACCOUNT_READ_BUSY' => '已有账户读取正在进行，请稍后再试。',
          'ACCOUNT_RATE_LIMITED' => '请求过于频繁，请稍后再试。',
          _ => '账户读取未确认，请重新核对。',
        };
      });
    } finally {
      if (mounted && ticket == _generation) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final w = _wallet;
    final page = _budgets;
    final closure = _closure;
    return Card(
      child: ExpansionTile(
        controller: _expansion,
        title: Focus(focusNode: _focus, child: const Text('个人平台账户')),
        onExpansionChanged: (open) {
          _open = open;
          if (open) {
            _loadEndpoint();
          } else {
            _forget();
          }
        },
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_endpoint case final endpoint?) ...[
            Text('服务地址 ${endpoint.origin}'),
            if (endpoint.allowLocalDevelopmentCertificate)
              ExpansionTile(
                title: const Text('本机开发证书'),
                children: [
                  TextField(
                    key: const ValueKey('personal-account-ca'),
                    controller: _certificate,
                    maxLength: 16384,
                    maxLines: 3,
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: '公开 TLS 证书（PEM）',
                    ),
                    onChanged: (_) => _forget(),
                  ),
                ],
              ),
            TextField(
              key: const ValueKey('personal-account-key'),
              controller: _keyText,
              maxLength: 105,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              decoration: const InputDecoration(labelText: '个人只读密钥'),
              onChanged: (_) => setState(_clear),
            ),
            DropdownButton<String>(
              key: const ValueKey('personal-account-scope'),
              value: _scope,
              items: const [
                DropdownMenuItem(value: 'wallet', child: Text('个人钱包')),
                DropdownMenuItem(value: 'budgets', child: Text('个人预算')),
                DropdownMenuItem(value: 'earnings', child: Text('供给收益')),
              ],
              onChanged: (v) {
                if (v != null) {
                  setState(() {
                    _clear();
                    _scope = v;
                  });
                }
              },
            ),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: _keyText.text.isEmpty || _busy
                      ? null
                      : () => _read(),
                  child: Text(_busy ? '读取中…' : '读取账户'),
                ),
                TextButton(
                  onPressed: _keyText.text.isEmpty ? null : _forget,
                  child: const Text('清除密钥和结果'),
                ),
              ],
            ),
          ] else if (!_active)
            const Text('窗口未激活，账户信息已隐藏。')
          else if (_issue == null)
            const LinearProgressIndicator()
          else
            TextButton(onPressed: _loadEndpoint, child: const Text('重新核对服务地址')),
          if (_issue case final message?) Text(message),
          if (w != null) ...[
            const Text('个人钱包 · 余额与冻结仅属于下方账户'),
            SelectableText('个人账户 ${w.ownerId}'),
            Text(
              '可用（${usdSandbox ? "USD 测试额度" : "微积分"}）　赠送 ${ledgerValue(w.gift)} · 收益 ${ledgerValue(w.earned)} · 购买 ${ledgerValue(w.purchased)}',
            ),
            Text(
              '预留（${usdSandbox ? "USD 测试额度" : "微积分"}）　赠送 ${ledgerValue(w.reservedGift)} · 收益 ${ledgerValue(w.reservedEarned)} · 购买 ${ledgerValue(w.reservedPurchased)}',
            ),
            Text('待确认收益　${ledgerAmount(w.pendingEarned)}'),
          ],
          if (_scope == 'earnings') ...[
            Text(
              '历史入账金额可能已经使用或预留。待确认和待复核收益暂不可消费，${usdSandbox ? "测试额度" : "微积分"}不可提现。',
            ),
            if (widget.showStatement != null)
              TextButton.icon(
                onPressed: widget.showStatement,
                icon: const Icon(Icons.receipt_long_outlined),
                label: const Text('前往设备面板查看完整供给账单'),
              ),
          ],
          if (_earnings case final income?) ...[
            const Text('算力提供者 · 只读收益'),
            SelectableText('供给账户 ${income.ownerId}'),
            if (income.data.isEmpty) const Text('暂无供给收益记录'),
            if (widget.showStatement != null &&
                income.data.any((item) => item.state != 'available'))
              TextButton.icon(
                onPressed: widget.showStatement,
                icon: const Icon(Icons.receipt_long_outlined),
                label: const Text('查看完整供给账单，核对暂缓入账的收益'),
              ),
            for (final item in income.data)
              ListTile(
                title: Text(
                  '${ledgerAmount(item.units)} · ${switch (item.state) {
                    'pending' => '待确认',
                    'review' => '待审核',
                    'available' => '已入账',
                    _ => '状态未知',
                  }}',
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText('作业 ${item.jobId}'),
                    Text('可审核时间 ${_eligibleTime(item.eligibleUnix)}'),
                  ],
                ),
              ),
            Wrap(
              children: [
                if (_history.isNotEmpty)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _read(cursor: _history.last, previous: true),
                    child: const Text('上一页收益'),
                  ),
                if (income.nextCursor != null)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _read(cursor: income.nextCursor),
                    child: const Text('下一页收益'),
                  ),
              ],
            ),
          ],
          if (page != null) ...[
            const Text('个人预算 · 只读额度'),
            SelectableText('个人账户 ${page.ownerId}'),
            if (page.data.isEmpty) const Text('当前页没有预算'),
            for (final item in page.data)
              ListTile(
                title: Text(item.scopeId),
                trailing: TextButton(
                  key: ValueKey('budget-closure-${item.rootBudgetId}'),
                  onPressed: _busy
                      ? null
                      : () => _read(root: item.rootBudgetId),
                  child: const Text('核对关闭状态'),
                ),
                subtitle: Text(
                  '上限 ${ledgerValue(item.limit)} · 已用 ${ledgerValue(item.spent)} · 预留 ${ledgerValue(item.reserved)}${usdSandbox ? "" : "（微积分）"}',
                ),
              ),
            if (closure != null) ...[
              SelectableText('预算 ${closure.rootBudgetId}'),
              Text(switch (closure.state) {
                'closing' => '等待原作业结束和结算',
                'closed' => '已关闭预算',
                _ => '预算可用',
              }),
              Text(
                '未结束作业 ${closure.openJobs} 笔 · 冻结 ${ledgerAmount(closure.reserved)} · 已消费 ${ledgerAmount(closure.spent)}',
              ),
              if (closure.closureId case final id?) SelectableText('关闭编号 $id'),
            ],
            Wrap(
              spacing: 8,
              children: [
                if (_history.isNotEmpty)
                  TextButton(
                    onPressed: () =>
                        _read(cursor: _history.last, previous: true),
                    child: const Text('上一页预算'),
                  ),
                if (page.nextCursor != null)
                  TextButton(
                    onPressed: () => _read(cursor: page.nextCursor),
                    child: const Text('下一页预算'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
