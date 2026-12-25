import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'personal_identity.dart';
import 'checkout_amount.dart';
import 'ledger_amount.dart';
import 'src/rust/api/account.dart'
    show PersonalApiEndpoint, personalApiEndpoint;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/personal_wallet.dart';
import 'src/rust/api/personal_jobs.dart' show JobLogin;

class PersonalWalletPanel extends StatefulWidget {
  const PersonalWalletPanel({
    super.key,
    required this.handle,
    this.otherIdentity,
  });
  final String handle;
  final VisibleIdentity? otherIdentity;
  @override
  State<PersonalWalletPanel> createState() => PersonalWalletPanelState();
}

class PersonalWalletPanelState extends State<PersonalWalletPanel>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('orange_agent/platform');
  final _expand = ExpansibleController();
  final _focus = FocusNode(skipTraversal: true);
  final _pem = TextEditingController();
  final _proof = TextEditingController();
  PersonalApiEndpoint? _endpoint;
  JobLogin? _login;
  WalletActivityPage? _page;
  String? _notice, _after;
  String _category = 'all';
  final _back = <String?>[];
  Timer? _expiry, _refresh;
  bool _expanded = false, _busy = false, _linked = false, _manual = false;
  int _generation = 0;
  String get _ref => _login!.pairingHandle;
  PersonalIdentity? get visibleIdentity =>
      _page == null ? null : (userId: _page!.userId, ownerId: _page!.ownerId);
  bool _active(int g) => mounted && _expanded && g == _generation;
  void showActivity() {
    if (!_expand.isExpanded) _expand.expand();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_expanded) return;
      _focus.requestFocus();
      Scrollable.ensureVisible(context);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(covariant PersonalWalletPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.handle != widget.handle) {
      _clear(handle: oldWidget.handle);
      _endpoint = null;
      if (_expanded) _discover();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clear();
    _pem.dispose();
    _proof.dispose();
    _expand.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_expanded) return;
    if (state != AppLifecycleState.resumed) {
      if (_login != null && !_linked && !_busy) {
        _proof.clear();
        return;
      }
      setState(() {
        _clear();
        _endpoint = null;
      });
    } else if (_endpoint == null) {
      _discover();
    }
  }

  Future<void> _retire(String handle, JobLogin login, int generation) async {
    try {
      await disconnectActivityLogin(
        handle: handle,
        pairingHandle: login.pairingHandle,
      );
    } catch (_) {
      if (_active(generation)) {
        setState(() => _notice = '本机已断开，服务端撤销尚未确认。');
      }
    }
  }

  void _clear({String? handle, String? message}) {
    ++_generation;
    _expiry?.cancel();
    _refresh?.cancel();
    final login = _login;
    _pem.clear();
    _proof.clear();
    _linked = false;
    _manual = false;
    _busy = false;
    _category = "all";
    _after = null;
    _back.clear();
    _page = null;
    _login = null;
    _notice = message;
    if (login != null) {
      unawaited(_retire(handle ?? widget.handle, login, _generation));
    }
  }

  void _expire(int seconds) {
    _expiry?.cancel();
    _expiry = Timer(Duration(seconds: seconds), () {
      if (mounted) setState(() => _clear(message: '钱包流水授权已到期，请重新登录。'));
    });
  }

  Future<void> _discover() async {
    final g = _generation;
    try {
      final endpoint = await personalApiEndpoint(handle: widget.handle);
      if (_active(g)) setState(() => _endpoint = endpoint);
    } catch (_) {
      if (_active(g)) setState(() => _notice = '无法核对个人服务地址。');
    }
  }

  Future<void> _begin() async {
    if (_busy || _endpoint == null || _login != null) return;
    final g = ++_generation;
    final handle = widget.handle;
    final origin = _endpoint!.origin;
    final pem = _pem.text.trim();
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final login = await beginActivityLogin(
        handle: handle,
        localCertificatePem: pem.isEmpty ? null : pem,
      );
      final prefix =
          '$origin/api/v1/auth/desktop-wallet-activity?grant=${login.pairingId}&verifier=';
      if (!_active(g) ||
          !RegExp(
            r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
          ).hasMatch(login.pairingId) ||
          !login.loginUrl.startsWith(prefix) ||
          !RegExp(r'^[a-f0-9]{64}$')
              .hasMatch(login.loginUrl.substring(prefix.length))) {
        await _retire(handle, login, g);
        throw StateError('Invalid checkout login');
      }
      setState(() {
        _busy = false;
        _login = login;
        _manual = true;
        _pem.clear();
      });
      _expire(480);
      final opened = await _channel.invokeMethod<bool>(
        'openPersonalJobLogin',
        login.loginUrl,
      );
      if (_active(g) && opened == true) setState(() => _manual = false);
    } catch (_) {
      if (_active(g) && _login == null) {
        setState(() => _clear(message: '无法开始钱包流水配对，请核对地址和证书。'));
      }
    }
  }

  Future<void> _confirm() async {
    if (_busy || _linked || _login == null) return;
    final g = ++_generation;
    final proof = _proof.text.trim();
    setState(() {
      _busy = true;
      _proof.clear();
    });
    try {
      final seconds = await confirmActivityLogin(
        handle: widget.handle,
        pairingHandle: _ref,
        proof: proof,
      );
      if (!_active(g)) return;
      if (seconds <= 0 || seconds > 600) {
        throw StateError('Invalid grant expiry');
      }
      _linked = true;
      _expire(seconds);
      await _load();
    } catch (_) {
      if (_active(g)) setState(() => _clear(message: '钱包流水授权失败。'));
    }
  }

  Future<void> _load({
    String? after,
    String? filter,
    bool previous = false,
    bool next = false,
    bool periodic = false,
  }) async {
    if (!_linked) return;
    final g = ++_generation;
    final category = filter ?? _category;
    final old = _after;
    _refresh?.cancel();
    if (!periodic) {
      setState(() {
        _busy = true;
        _notice = null;
      });
    }
    try {
      final page = await readWalletActivity(
        handle: widget.handle,
        pairingHandle: _ref,
        category: category,
        after: after,
      ).timeout(const Duration(seconds: 6));
      if (!_active(g)) return;
      if (!canDisplayPersonalRead(
            widget.otherIdentity,
            page.userId,
            page.ownerId,
          ) ||
          (_page != null &&
              visibleIdentity !=
                  (userId: page.userId, ownerId: page.ownerId))) {
        setState(() => _clear(message: accountConflict));
        return;
      }
      if (page.scope != 'wallet:activity' || page.category != category) {
        setState(() => _clear(message: '流水授权或筛选条件不匹配，已断开。'));
        return;
      }
      setState(() {
        if (filter != null) _back.clear();
        if (previous) _back.removeLast();
        if (next) _back.add(old);
        _after = after;
        _category = category;
        _page = page;
        _busy = false;
        _notice = null;
      });
      _refresh = Timer(const Duration(seconds: 8), () {
        if (_active(g)) {
          unawaited(_load(after: _after, periodic: true));
        }
      });
    } catch (e) {
      if (!_active(g)) return;
      final code = e is BridgeError ? e.code : '';
      setState(
        () => _clear(
          message: switch (code) {
            'ACCOUNT_KEY_INACTIVE' ||
            'WALLET_SESSION_CHANGED' => '钱包流水授权已失效，请重新登录。',
            'WALLET_ACTIVITY_INVALID' => '无法核对本页金额或关联记录，已清空流水。',
            'WALLET_CURSOR_UNAVAILABLE' => '此页已不可见，请重新登录并从首页查询。',
            _ => '暂时无法核对最新流水，已清空显示。请重新登录。',
          },
        ),
      );
    }
  }

  static const _labels = {
    'gift:available': '赠送可用',
    'gift:reserved': '赠送冻结',
    'earned:available': '供给收益可用',
    'earned:reserved': '供给收益冻结',
    'earned:pending': '收益待确认',
    'purchased:available': '购买可用',
    'purchased:reserved': '购买任务冻结',
    'purchased:refund-held': '购买退款冻结',
  };
  static const _refundStates = {
    'held': '已冻结，等待审核',
    'authorized': '已批准，待处理',
    'approval_lost': '审批已失效',
    'dispatching': '处理中',
    'unknown': '结果待核对',
    'pending': '商户处理中',
    'succeeded': '已退款',
    'failed': '退款失败',
    'cancelled': '退款已取消',
    'review_required': '需要核验',
  };
  static const _kinds = {
    'reservation': '任务冻结',
    'release': '未消费释放',
    'settlement': '任务结算',
    'income_pending': '供给收益待确认',
    'income_release': '供给收益已转可用',
    'purchase': '购买入账',
    'voucher': '算力卡兑换',
    'refund_hold': '退款冻结',
    'refund_end': '退款处理结果',
    'adjustment': '余额变动',
  };
  static String _signed(String value) => value.startsWith('-') || value == '0'
      ? ledgerValue(value)
      : '+${ledgerValue(value)}';
  static String _time(String value) {
    final t = DateTime.fromMillisecondsSinceEpoch(
      int.parse(value) * 1000,
      isUtc: true,
    ).toLocal();
    String pad(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${pad(t.month)}-${pad(t.day)} ${pad(t.hour)}:${pad(t.minute)}:${pad(t.second)}';
  }

  Widget _balances(ActivityBalance b) {
    final total =
        BigInt.parse(b.gift) +
        BigInt.parse(b.earned) +
        BigInt.parse(b.purchased);
    final held =
        BigInt.parse(b.reservedGift) +
        BigInt.parse(b.reservedEarned) +
        BigInt.parse(b.reservedPurchased);
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          Text('当前可用 · $ledgerUnit', style: theme.textTheme.labelLarge),
          SelectableText(
            ledgerValue(total),
            key: const ValueKey('activity-total'),
            style: theme.textTheme.headlineSmall,
          ),
          Wrap(
            spacing: 18,
            runSpacing: 10,
            children: [
              for (final item in [
                ('赠送', b.gift, b.reservedGift),
                ('供给收益', b.earned, b.reservedEarned),
                ('购买', b.purchased, b.reservedPurchased),
              ])
                SizedBox(
                  width: 205,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(item.$1, style: theme.textTheme.labelLarge),
                      Text('可用 ${ledgerValue(item.$2)}'),
                      Text('冻结 ${ledgerValue(item.$3)}'),
                    ],
                  ),
                ),
            ],
          ),
          const Divider(),
          Text(
            '冻结合计 ${ledgerValue(held)}，其中退款冻结 ${ledgerValue(b.refundHeld)}。',
          ),
          Text('供给收益待确认 ${ledgerValue(b.pendingEarned)}，尚不可用。'),
        ],
      ),
    );
  }

  Widget _movement(WalletMovement row) {
    final refund = row.refund;
    final net = row.netMicrocredits;
    final amount = net == '0' ? '净额 0' : _signed(net);
    return ExpansionTile(
      key: ValueKey('movement-${row.reference}'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 12),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: 12,
        children: [
          Text(_kinds[row.kind] ?? '账本变动'),
          Text(amount, style: Theme.of(context).textTheme.titleMedium),
        ],
      ),
      subtitle: Text(
        [
          _time(row.recordedUnix),
          if (refund != null) _refundStates[refund.state] ?? '待核对',
        ].join(' · '),
      ),
      children: [
        for (final c in row.changes)
          Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Text('${_labels[c.bucket]}  ${_signed(c.delta)}'),
          ),
        if (refund != null) ...[
          Text(
            '申请金额 ${checkoutAmount(refund.currency, refund.amountMinor)} · 涉及 ${ledgerAmount(refund.heldMicrocredits)}',
          ),
          SelectableText('退款编号 ${refund.refundId}'),
        ],
        if (row.orderId != null) SelectableText('购买订单 ${row.orderId}'),
        if (row.relatedReference != null)
          SelectableText('关联流水 ${row.relatedReference}'),
        SelectableText('流水编号 ${row.reference}'),
      ],
    );
  }

  Widget _activity(WalletActivityPage page) => Column(
    key: ValueKey('activity-page-${page.category}'),
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 10,
    children: [
      SelectableText('用户 ${page.userId} · 个人账户 ${page.ownerId}'),
      _balances(page.balances),
      Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          for (final item in [('all', '全部流水'), ('refunds', '退款状态')])
            ChoiceChip(
              label: Text(item.$2),
              selected: item.$1 == _category,
              onSelected: _busy ? null : (_) => _load(filter: item.$1),
            ),
          TextButton.icon(
            onPressed: _busy ? null : () => _load(filter: _category),
            icon: const Icon(Icons.refresh),
            label: const Text('刷新到最新'),
          ),
        ],
      ),
      const Text('时间为本机时间。净额包含可用、冻结和待确认的合计变化，展开可查看各项明细。'),
      if (page.data.isEmpty)
        Text(_category == 'refunds' ? '暂无退款记录。' : '暂无账本变动。'),
      for (final row in page.data) _movement(row),
      Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          if (_back.isNotEmpty)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => _load(after: _back.last, previous: true),
              child: const Text('上一页流水'),
            ),
          if (page.nextCursor != null)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => _load(after: page.nextCursor, next: true),
              child: const Text('更早的流水'),
            ),
        ],
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      controller: _expand,
      title: Focus(focusNode: _focus, child: const Text('个人钱包流水')),
      leading: const Icon(Icons.receipt_long_outlined),
      onExpansionChanged: (v) {
        setState(() {
          _expanded = v;
          _endpoint = null;
          _clear();
        });
        if (v) _discover();
      },
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        if (_endpoint case final endpoint?) ...[
          Text('服务地址 · ${endpoint.origin}'),
          if (_login == null) ...[
            const Text('单独授权后可查看余额变化和退款状态。此授权不能下单、充值或申请退款。'),
            if (endpoint.allowLocalDevelopmentCertificate)
              TextField(
                key: const ValueKey('activity-ca'),
                controller: _pem,
                enabled: !_busy,
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(labelText: '开发服务证书'),
              ),
            FilledButton(
              key: const ValueKey('activity-login'),
              onPressed: _busy ? null : _begin,
              child: const Text('只读查看钱包流水'),
            ),
          ] else if (!_linked) ...[
            SelectableText('配对编号 ${_login!.pairingId}'),
            if (_manual) SelectableText(_login!.loginUrl),
            TextField(
              key: const ValueKey('activity-proof'),
              controller: _proof,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: '一次性配对码'),
            ),
            FilledButton(
              onPressed: _busy ? null : _confirm,
              child: const Text('确认流水只读配对'),
            ),
          ],
          if (_login != null)
            TextButton(
              onPressed: () => setState(() => _clear()),
              child: const Text('断开流水授权'),
            ),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (_notice != null) Text(_notice!),
        if (_page case final page?) _activity(page),
      ],
    ),
  );
}
