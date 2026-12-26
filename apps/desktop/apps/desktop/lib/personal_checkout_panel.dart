import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'personal_identity.dart';
import 'checkout_amount.dart';
import 'ledger_amount.dart';
import 'src/rust/api/account.dart'
    show PersonalApiEndpoint, personalApiEndpoint;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/personal_checkout.dart';
import 'src/rust/api/personal_jobs.dart' show JobLogin;

enum _Action { read, open, cancel, reconcile }

class PersonalCheckoutPanel extends StatefulWidget {
  const PersonalCheckoutPanel({
    super.key,
    required this.handle,
    this.otherIdentity,
    this.onOrders,
  });
  final String handle;
  final VoidCallback? onOrders;
  final VisibleIdentity? otherIdentity;
  @override
  State<PersonalCheckoutPanel> createState() => PersonalCheckoutPanelState();
}

class PersonalCheckoutPanelState extends State<PersonalCheckoutPanel>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('orange_agent/platform');
  final _expand = ExpansibleController();
  final _focus = FocusNode(skipTraversal: true);
  final _pem = TextEditingController();
  final _proof = TextEditingController();
  final _card = TextEditingController();
  PersonalApiEndpoint? _endpoint;
  JobLogin? _login;
  CheckoutPage? _page;
  ({PersonalIdentity who, String order, String unit})? _refundTarget;
  RefundSnapshot? _snapshotRefund;
  final _amount = TextEditingController();
  bool _cancelPreview = false;
  CheckoutOffer? _selected;
  CheckoutOffer? _pendingCreation;
  String? _currency;
  CheckoutRecord? _order;
  String? _notice, _browserOrder;
  Timer? _expiry, _refresh;
  bool _expanded = false,
      _busy = false,
      _linked = false,
      _manual = false,
      _hidden = false,
      _uncertain = false;
  int _generation = 0;
  String get _ref => _login!.pairingHandle;
  PersonalIdentity? get visibleIdentity => _page == null
      ? (_snapshotRefund == null ? null : _refundTarget?.who)
      : (userId: _page!.userId, ownerId: _page!.ownerId);
  bool _active(int g) => mounted && _expanded && g == _generation;
  bool _compatible() =>
      _page != null &&
      canDisplayPersonalRead(
        widget.otherIdentity,
        _page!.userId,
        _page!.ownerId,
      );

  void showCheckout() {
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
  void didUpdateWidget(covariant PersonalCheckoutPanel oldWidget) {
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
    _expanded = false;
    _clear();
    _pem.dispose();
    _proof.dispose();
    _card.dispose();
    _amount.dispose();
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
      if (_hidden) return;
      if (_linked &&
          _browserOrder != null &&
          _browserOrder == _order?.orderId) {
        ++_generation;
        _refresh?.cancel();
        setState(() {
          _hidden = true;
          _busy = false;
        });
      } else {
        setState(() {
          _clear();
          _endpoint = null;
        });
      }
    } else if (_hidden) {
      // Ignore browser parameters completely. Only the original ID in this
      // session can be queried on return, and only by a read.
      final original = _browserOrder;
      _browserOrder = null;
      if (original != null && _order?.orderId == original && _compatible()) {
        unawaited(_act(_Action.read));
      } else {
        setState(() => _clear());
      }
    } else if (_endpoint == null) {
      _discover();
    }
  }

  Future<void> _retire(
    String handle,
    JobLogin login,
    int generation,
    bool refund,
  ) async {
    try {
      await (refund ? disconnectRefundLogin : disconnectCheckoutLogin)(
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
    final refund = _refundTarget != null;
    _refundTarget = null;
    _snapshotRefund = null;
    _cancelPreview = false;
    _amount.clear();
    _card.clear();
    _pem.clear();
    _proof.clear();
    _linked = false;
    _manual = false;
    _busy = false;
    _hidden = false;
    _uncertain = false;
    _order = null;
    _selected = null;
    _pendingCreation = null;
    _currency = null;
    _page = null;
    _browserOrder = null;
    _login = null;
    _notice = message;
    if (login != null) {
      unawaited(_retire(handle ?? widget.handle, login, _generation, refund));
    }
  }

  void _expire(int seconds) {
    _expiry?.cancel();
    _expiry = Timer(Duration(seconds: seconds), () {
      if (mounted) setState(() => _clear(message: '测试充值授权已到期，请重新登录后查原单。'));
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
    final refund = _refundTarget != null;
    final pem = _pem.text.trim();
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final login = await (refund ? beginRefundLogin : beginCheckoutLogin)(
        handle: handle,
        localCertificatePem: pem.isEmpty ? null : pem,
      );
      final prefix =
          '$origin/api/v1/auth/desktop-test-${refund ? 'refund' : 'checkout'}?grant=${login.pairingId}&verifier=';
      if (!_active(g) ||
          !RegExp(
            r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
          ).hasMatch(login.pairingId) ||
          !login.loginUrl.startsWith(prefix) ||
          !RegExp(r'^[a-f0-9]{64}$')
              .hasMatch(login.loginUrl.substring(prefix.length))) {
        await _retire(handle, login, g, refund);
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
        setState(() => _clear(message: '无法开始测试充值配对，请核对地址和证书。'));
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
      final seconds =
          await (_refundTarget != null
              ? confirmRefundLogin
              : confirmCheckoutLogin)(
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
      if (_refundTarget != null) {
        _busy = false;
        await _readRefund();
      } else {
        await _load();
      }
    } catch (_) {
      if (_active(g)) setState(() => _clear(message: '测试充值授权失败。'));
    }
  }

  void _failure(Object error) {
    final code = error is BridgeError ? error.code : '';
    if (code == 'ACCOUNT_KEY_INACTIVE' ||
        code == 'CHECKOUT_SESSION_CHANGED' ||
        code == 'CHECKOUT_INVALID_RESPONSE') {
      _clear(message: '无法核实当前账户或订单，已断开测试充值授权。');
      return;
    }
    if (_page == null || _hidden || code == 'CHECKOUT_NOT_AVAILABLE') {
      _clear(
        message: code == 'CHECKOUT_NOT_AVAILABLE'
            ? '服务未提供此测试充值功能或订单不可见。'
            : '暂时无法核实订单。请重新登录并查询原订单。',
      );
      return;
    }
    _selected = null;
    _busy = false;
    _uncertain = true;
    _browserOrder = null;
    _notice = code == 'CHECKOUT_REJECTED'
        ? '操作未被接受。请刷新原订单，核对状态。'
        : '结果待核对。请查询原订单，避免重复充值。';
  }

  void _schedule() {
    _refresh?.cancel();
    if (!_linked || _hidden || _pendingCreation != null) return;
    _refresh = Timer(const Duration(seconds: 12), () async {
      if (!mounted || !_linked || _hidden || _pendingCreation != null) return;
      if (_busy) {
        _schedule();
        return;
      }
      if (_order != null) {
        await _act(_Action.read, automatic: true);
      } else {
        await _load(after: _after, automatic: true);
      }
    });
  }

  String? _after;
  Future<void> _load({String? after, bool automatic = false}) async {
    if (!_linked || _pendingCreation != null) return;
    final g = ++_generation;
    if (!automatic) {
      setState(() {
        _busy = true;
        _notice = null;
        _selected = null;
      });
    }
    try {
      final page = await readCheckoutStatusCatalog(
        handle: widget.handle,
        pairingHandle: _ref,
        after: after,
      );
      if (!_active(g)) return;
      if (usdSandbox &&
          (!page.offers.every(_matchesDollarLedger) ||
              !page.orders.every((o) => _matchesDollarLedger(o.offer)))) {
        setState(() => _clear(message: '报价与美元账本不一致，已断开测试充值授权。'));
        return;
      }
      if (!canDisplayPersonalRead(
            widget.otherIdentity,
            page.userId,
            page.ownerId,
          ) ||
          (_page != null &&
              (_page!.userId != page.userId ||
                  _page!.ownerId != page.ownerId ||
                  _page!.merchantId != page.merchantId))) {
        setState(() => _clear(message: accountConflict));
        return;
      }
      setState(() {
        _page = page;
        _order = null;
        _after = after;
        _browserOrder = null;
        if (page.spendingPaused || !page.offers.contains(_selected)) {
          _selected = null;
        }
        if (!page.offers.any((o) => o.currency == _currency)) _currency = null;
        _busy = false;
        _uncertain = false;
      });
    } catch (e) {
      if (_active(g)) setState(() => _failure(e));
    }
    if (_active(g)) _schedule();
  }

  Future<void> _redeem() async {
    final page = _page;
    if (_busy ||
        !_linked ||
        page == null ||
        page.spendingPaused ||
        !_compatible()) {
      return;
    }
    final code = _card.text.trim().toUpperCase();
    if (!RegExp(r'^OC-[A-F0-9]{32}$').hasMatch(code)) {
      setState(() => _notice = '请输入 OC- 开头的完整算力卡兑换码。');
      return;
    }
    final generation = ++_generation;
    _refresh?.cancel();
    setState(() {
      _busy = true;
      _notice = null;
      _card.clear();
    });
    try {
      final micros = await redeemComputeCard(
        handle: widget.handle,
        pairingHandle: _ref,
        confirmation: page.confirmation,
        code: code,
      );
      if (!_active(generation)) return;
      if (!_compatible()) {
        setState(() => _clear(message: accountConflict));
        return;
      }
      setState(() {
        _busy = false;
        _notice = '已核对算力卡入账 ${usdAmount(micros)}。重复兑换同一卡只计一次。';
      });
    } catch (error) {
      if (!_active(generation)) return;
      if (error is BridgeError && error.code == 'CHECKOUT_REJECTED') {
        setState(() {
          _busy = false;
          _notice = '无法兑换，请核对卡号、激活状态和账户。';
        });
      } else {
        setState(() => _clear(message: '兑换尚未确认，请核对钱包流水或登录原账户复查同一卡。'));
        return;
      }
    }
    _schedule();
  }

  Future<void> _create() async {
    final page = _page;
    final offer = _selected;
    if (_busy ||
        page == null ||
        offer == null ||
        _uncertain ||
        _pendingCreation != null) {
      return;
    }
    if (!page.offers.contains(offer) ||
        !checkoutMinorDigits.containsKey(offer.currency) ||
        (_currency != null && _currency != offer.currency)) {
      setState(() {
        _selected = null;
        _notice = '套餐或结算币种已变化，请重新选择。';
      });
      return;
    }
    if (!_compatible()) {
      setState(() => _clear(message: accountConflict));
      return;
    }
    final g = ++_generation;
    setState(() {
      _busy = true;
      _notice = null;
      _selected = null;
    });
    try {
      final order = await createTestCheckout(
        handle: widget.handle,
        pairingHandle: _ref,
        confirmation: page.confirmation,
        offer: offer,
      );
      if (!_active(g)) return;
      if (!_compatible() || order.offer != offer || order.state != 'created') {
        setState(() => _clear(message: '订单与确认方案不一致，请重新查询。'));
        return;
      }
      setState(() {
        _order = order;
        _busy = false;
      });
    } catch (e) {
      if (!_active(g)) return;
      setState(() {
        if (!_compatible()) {
          _clear(message: accountConflict);
        } else if (e is BridgeError && e.code == 'CHECKOUT_CREATION_PENDING') {
          _pendingCreation = offer;
          _busy = false;
          _uncertain = true;
          _notice = '未收到创建回执，已暂停新订单。请核对原单。';
        } else {
          _failure(e);
        }
      });
    }
    if (_active(g)) _schedule();
  }

  Future<void> _recoverCreation() async {
    final offer = _pendingCreation;
    if (offer == null || _busy || !_linked || _hidden) return;
    if (!_compatible()) {
      setState(() => _clear(message: accountConflict));
      return;
    }
    final g = ++_generation;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final original = await readUnconfirmedTestCheckout(
        handle: widget.handle,
        pairingHandle: _ref,
      );
      if (!_active(g)) return;
      if (!_compatible() ||
          original.offer != offer ||
          original.orderId.isEmpty) {
        setState(() => _clear(message: '无法核实原订单与账户，已断开授权。'));
        return;
      }
      setState(() {
        _order = original;
        _pendingCreation = null;
        _uncertain = false;
        _busy = false;
        _notice = '已找回原订单。未重新下单或打开支付页。';
      });
    } catch (e) {
      if (!_active(g)) return;
      setState(() {
        if (!_compatible()) {
          _clear(message: accountConflict);
        } else if (e is BridgeError && e.code == 'CHECKOUT_CREATION_PENDING') {
          _notice = '原单暂时无法确认。稍后可再次查询，请勿重新下单。';
          _busy = false;
        } else {
          _failure(e);
        }
      });
    }
    if (_active(g)) _schedule();
  }

  Future<void> _act(_Action action, {bool automatic = false}) async {
    final original = _order;
    if (original == null || _busy || (_uncertain && action != _Action.read)) {
      return;
    }
    if (!_compatible()) {
      setState(() => _clear(message: accountConflict));
      return;
    }
    final g = ++_generation;
    final ref = _ref;
    final id = original.orderId;
    if (!automatic) {
      setState(() {
        _busy = true;
        _notice = null;
      });
    }
    try {
      CheckoutRecord result;
      String? destination;
      switch (action) {
        case _Action.read:
          result = await readTestCheckout(
            handle: widget.handle,
            pairingHandle: ref,
            orderId: id,
          );
        case _Action.cancel:
          result = await cancelTestCheckout(
            handle: widget.handle,
            pairingHandle: ref,
            orderId: id,
          );
        case _Action.reconcile:
          result = await reconcileTestCheckout(
            handle: widget.handle,
            pairingHandle: ref,
            orderId: id,
          );
        case _Action.open:
          final reply = await openTestCheckout(
            handle: widget.handle,
            pairingHandle: ref,
            orderId: id,
          );
          result = reply.record;
          destination = reply.checkoutUrl;
      }
      if (!_active(g)) return;
      if (!_compatible() ||
          result.orderId != id ||
          result.offer != original.offer) {
        setState(() => _clear(message: '订单不匹配，请重新登录。'));
        return;
      }
      setState(() {
        _order = result;
        _busy = false;
        _uncertain = false;
        _hidden = false;
        if (!automatic || result.state != 'open') _browserOrder = null;
        if (result.state == 'credited') _notice = null;
      });
      if (destination != null) {
        if (action != _Action.open ||
            result.state != 'open' ||
            destination.length > 8192 ||
            !RegExp(
              r'^https://checkout\.stripe\.com/c/pay/cs_test_[A-Za-z0-9_]{1,172}(?:#[!-~]*)?$',
            ).hasMatch(destination) ||
            destination.contains('\\')) {
          setState(() => _clear(message: '已拒绝不受信任的支付页。'));
          return;
        }
        _browserOrder = id;
        bool opened = false;
        try {
          opened =
              await _channel.invokeMethod<bool>(
                'openPersonalTestCheckout',
                destination,
              ) ==
              true;
        } catch (_) {
          opened = false;
        }
        if (_active(g) && !opened) {
          setState(() {
            _browserOrder = null;
            _notice = '无法打开系统浏览器，请核对原订单。';
          });
        }
      }
    } catch (e) {
      if (_active(g)) setState(() => _failure(e));
    }
    if (_active(g)) _schedule();
  }

  static bool _matchesDollarLedger(CheckoutOffer offer) {
    final rate = offer.regional;
    return offer.currency == 'usd' &&
        RegExp(r'^[1-9][0-9]{0,7}$').hasMatch(offer.amountMinor) &&
        offer.microcredits == '${offer.amountMinor}0000' &&
        (rate == null || (rate.taxMinor == '0' && rate.fxFeeMinor == '0'));
  }

  static String _terms(CheckoutOffer offer) => usdSandbox
      ? '${checkoutAmount(offer.currency, offer.amountMinor)} · 测试额度'
      : '${checkoutAmount(offer.currency, offer.amountMinor)} · ${ledgerAmount(offer.microcredits, "测试微积分")}';
  static const _states = {
    'created': '待打开测试支付页',
    'dispatching': '正在发起，请勿重复操作',
    'unknown': '支付会话待核对，请勿重复操作',
    'expired': '支付会话已过期',
    'cancelled': '已取消',
    'open': '等待商户确认',
    'paid_review': '已收到付款信息，待核验',
    'review_required': '需要进一步核验',
    'credited': '服务端已确认入账',
  };

  Widget _snapshot(CheckoutOffer offer, CheckoutRate rate) {
    const regions = {
      'us': '美国',
      'eu': '欧洲',
      'cn': '中国内地',
      'hk': '中国香港',
      'jp': '日本',
      'sg': '新加坡',
    };
    final end = DateTime.fromMillisecondsSinceEpoch(
      int.parse(rate.expiresUnix) * 1000,
    ).toLocal();
    final subtotal =
        BigInt.parse(offer.amountMinor) -
        BigInt.parse(rate.taxMinor) -
        BigInt.parse(rate.fxFeeMinor);
    final unit = offer.currency;
    return Column(
      key: const ValueKey('checkout-snapshot'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${regions[rate.region]} · ${rate.entityId} · Stripe 测试'),
        Text(
          '套餐 ${rate.sku} · 换算后 ${checkoutAmount(unit, subtotal.toString())}',
        ),
        Text(
          '税费 ${checkoutAmount(unit, rate.taxMinor)} · 换汇费 ${checkoutAmount(unit, rate.fxFeeMinor)}',
        ),
        Text(
          '合计 ${checkoutAmount(unit, offer.amountMinor)} · 报价截止 ${end.toString().split(".").first}',
        ),
        Text(
          '计价依据 ${rate.fxSource} · 美分 ${rate.baseUsdMinor} × ${rate.fxNum}/${rate.fxDen}，以 ${unit.toUpperCase()} 最小单位计算。',
        ),
      ],
    );
  }

  void _switchToRefund(CheckoutRecord order) {
    if (_busy ||
        !_compatible() ||
        _order != order ||
        order.state != 'credited') {
      return;
    }
    final who = visibleIdentity!;
    setState(() {
      _clear();
      _refundTarget = (
        who: who,
        order: order.orderId,
        unit: order.offer.currency,
      );
    });
  }

  Future<void> _readRefund({String? amount, String? notice}) async {
    final target = _refundTarget;
    if (target == null || !_linked || _busy) return;
    final g = ++_generation;
    setState(() {
      _busy = true;
      _snapshotRefund = null;
      _notice = notice;
      _cancelPreview = false;
    });
    try {
      final result = await readTestRefund(
        handle: widget.handle,
        pairingHandle: _ref,
        orderId: target.order,
        amountMinor: amount,
      );
      if (!_active(g)) return;
      if (target.who != (userId: result.userId, ownerId: result.ownerId) ||
          target.unit != result.currency ||
          result.orderId != target.order ||
          !canDisplayPersonalRead(
            widget.otherIdentity,
            result.userId,
            result.ownerId,
          )) {
        setState(() => _clear(message: accountConflict));
        return;
      }
      setState(() {
        _busy = false;
        _snapshotRefund = result;
        if (amount == null) _amount.clear();
      });
    } catch (e) {
      if (!_active(g)) return;
      if (e is BridgeError && e.code == 'REFUND_CHANGED') {
        setState(() {
          _busy = false;
          _notice = '可退金额已变化。请刷新核对原单。';
        });
      } else {
        setState(() => _clear(message: '无法核对原订单，请重新授权查看。'));
      }
    }
  }

  Future<void> _decideRefund(RefundSnapshot quote, bool cancel) async {
    if (_busy ||
        !_linked ||
        !_expanded ||
        !identical(quote, _snapshotRefund) ||
        (cancel ? !_cancelPreview : quote.amountMinor == '0')) {
      return;
    }
    if (!canDisplayPersonalRead(
      widget.otherIdentity,
      quote.userId,
      quote.ownerId,
    )) {
      setState(() => _clear(message: accountConflict));
      return;
    }
    final current = ++_generation;
    setState(() {
      _busy = true;
      _notice = null;
      _snapshotRefund = null;
      _amount.clear();
      _cancelPreview = false;
    });
    String message;
    try {
      await decideTestRefund(
        handle: widget.handle,
        pairingHandle: _ref,
        snapshot: quote,
        cancel: cancel,
        confirmed: true,
      );
      message = cancel ? '已撤回申请，释放原购买批次的冻结积分。' : '申请已登记，等待独立审批。尚未向商户退款。';
    } catch (e) {
      message = e is BridgeError && e.code == 'REFUND_CHANGED'
          ? '退款条件已变化，请重新核对。'
          : '结果尚未确认。仅查询原订单，未重复提交。';
    }
    if (!_active(current)) return;
    _busy = false;
    await _readRefund(notice: message);
  }

  Widget _refundDetails(RefundSnapshot q) {
    final last = q.latest;
    const states = {
      'held': '已冻结，待审批',
      'authorized': '已批准，待处理',
      'approval_lost': '批准失效',
      'dispatching': '正在处理',
      'unknown': '商户结果待核对',
      'pending': '商户处理中',
      'succeeded': '商户已确认退款',
      'cancelled': '申请已撤回',
      'failed': '退款未成功',
      'review_required': '需要复核',
    };
    final cancel = _cancelPreview && last != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SelectableText('个人账户 ${q.ownerId}\n原测试订单 ${q.orderId}'),
        Text('可退上限 ${checkoutAmount(q.currency, q.maximumMinor)}'),
        if (q.disputed) const Text('此笔购买存在争议，暂不能申请退款。'),
        if (last != null) ...[
          Text(
            '最近申请 · ${states[last.state] ?? "待核对"} · ${checkoutAmount(q.currency, last.amountMinor)}',
          ),
          SelectableText('退款编号 ${last.refundId}'),
          if (last.state == 'succeeded')
            Text(
              '原购买批次已退回 ${ledgerAmount(last.heldMicrocredits, "测试微积分")}对应的金额。已消费部分不受影响。',
            )
          else if (const {
            'unknown',
            'dispatching',
            'pending',
          }.contains(last.state))
            Text(
              '原批次仍冻结 ${ledgerAmount(last.heldMicrocredits)}。系统会自动核对商户结果，请刷新原单，无需再次申请。',
            ),
          if (!cancel &&
              const {
                'held',
                'authorized',
                'approval_lost',
              }.contains(last.state))
            TextButton(
              onPressed: () => setState(() => _cancelPreview = true),
              child: const Text('撤回待处理申请'),
            ),
        ],
        if (cancel || q.amountMinor != '0') ...[
          Text(
            cancel
                ? '撤回后将释放原批次 ${ledgerAmount(last.heldMicrocredits)}。'
                : '本次申请 ${checkoutAmount(q.currency, q.amountMinor)}，冻结原批次 ${ledgerAmount(q.heldMicrocredits, "测试微积分")}。需独立审批，不代表退款成功。',
          ),
          Wrap(
            children: [
              TextButton(
                onPressed: () => _readRefund(),
                child: const Text('返回核对'),
              ),
              FilledButton(
                key: const ValueKey('refund-confirm'),
                onPressed: () => _decideRefund(q, cancel),
                child: Text(cancel ? '确认撤回申请' : '确认冻结并申请测试退款'),
              ),
            ],
          ),
        ] else if (q.maximumMinor != '0') ...[
          TextButton(
            key: const ValueKey('refund-preview-max'),
            onPressed: () => _readRefund(amount: q.maximumMinor),
            child: const Text('核对全部可退金额'),
          ),
          const Text('仅退原批次未用额度，按原币种最小单位计算。零头保留在钱包。'),
          TextField(
            key: const ValueKey('refund-amount'),
            controller: _amount,
            decoration: InputDecoration(
              labelText: '退款金额（${q.currency.toUpperCase()}）',
            ),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
              LengthLimitingTextInputFormatter(12),
            ],
          ),
          OutlinedButton(
            key: const ValueKey('refund-preview'),
            onPressed: () {
              final minor = checkoutMinorInput(q.currency, _amount.text);
              if (minor == null ||
                  BigInt.parse(minor) > BigInt.parse(q.maximumMinor)) {
                setState(() => _notice = '请按原币种精度填写可退范围内的金额。');
              } else {
                _readRefund(amount: minor);
              }
            },
            child: const Text('核对退款与冻结额度'),
          ),
        ],
      ],
    );
  }

  Widget _details(CheckoutRecord record) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 10,
    children: [
      Text(
        _states[record.state] ?? '状态待核对',
        style: Theme.of(context).textTheme.titleMedium,
      ),
      SelectableText('订单 ${record.orderId}'),
      Text(_terms(record.offer)),
      if (record.offer.regional case final rate?) _snapshot(record.offer, rate),
      if (record.state == 'credited') ...[
        Text(
          usdSandbox
              ? '已入账 USD 测试额度，确认算力报价后才会冻结。'
              : '本单已入账。无需本机 GPU，可用测试积分购买公共算力。确认报价后才会冻结额度。',
        ),
        TextButton(
          onPressed: _busy ? null : () => _switchToRefund(record),
          child: const Text('查看可退金额或申请测试退款'),
        ),
        if (widget.onOrders != null)
          TextButton.icon(
            onPressed: _busy ? null : widget.onOrders,
            icon: const Icon(Icons.arrow_forward),
            label: const Text('选择公共算力并询价'),
          ),
      ],
      if (record.state == 'open')
        const Text('从支付页返回仅查询原单。可点击“核对商户凭证”请求服务端重新核验。'),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (!_uncertain &&
              _page?.spendingPaused == false &&
              ['created', 'open'].contains(record.state))
            FilledButton.icon(
              key: const ValueKey('checkout-open'),
              onPressed: _busy ? null : () => _act(_Action.open),
              icon: const Icon(Icons.open_in_new),
              label: Text(record.state == 'created' ? '打开测试支付页' : '继续原支付会话'),
            ),
          if (!_uncertain && record.state == 'created')
            OutlinedButton(
              onPressed: _busy ? null : () => _act(_Action.cancel),
              child: const Text('取消未支付订单'),
            ),
          if (!_uncertain &&
              ['open', 'paid_review', 'review_required'].contains(record.state))
            OutlinedButton(
              key: const ValueKey('checkout-reconcile'),
              onPressed: _busy ? null : () => _act(_Action.reconcile),
              child: const Text('核对商户凭证'),
            ),
          TextButton(
            key: const ValueKey('checkout-read'),
            onPressed: _busy ? null : () => _act(_Action.read),
            child: const Text('只读查询原单'),
          ),
          TextButton(
            onPressed: _busy ? null : () => _load(),
            child: const Text('返回充值记录'),
          ),
        ],
      ),
    ],
  );
  Widget _packages(CheckoutPage page) {
    final currencies =
        page.offers
            .map((o) => o.currency)
            .where(checkoutMinorDigits.containsKey)
            .toSet()
            .toList()
          ..sort();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        Text('购买算力额度 · 沙盒', style: Theme.of(context).textTheme.titleMedium),
        const Text('无需自有 GPU。购买不会发送会话内容或自动启动任务。'),
        if (currencies.isEmpty) const Text('暂无支持的测试充值方案。'),
        if (currencies.length > 1)
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final code in <String?>[null, ...currencies])
                ChoiceChip(
                  key: ValueKey('checkout-currency-${code ?? "all"}'),
                  label: Text(code?.toUpperCase() ?? '全部币种'),
                  selected: code == _currency,
                  onSelected: _busy
                      ? null
                      : (_) {
                          if (code == _currency) return;
                          setState(() {
                            _selected = null;
                            _currency = code;
                          });
                        },
                ),
            ],
          ),
        for (final offer in page.offers)
          if (currencies.contains(offer.currency) &&
              (_currency == null || offer.currency == _currency))
            OutlinedButton(
              key: ValueKey('checkout-offer-${offer.offerId}'),
              onPressed: _busy ? null : () => setState(() => _selected = offer),
              child: Text(_terms(offer)),
            ),
      ],
    );
  }

  Widget _catalog(CheckoutPage page) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 8,
    children: [
      if (page.orders.isNotEmpty) ...[
        Text('我的测试订单', style: Theme.of(context).textTheme.titleMedium),
        for (final record in page.orders)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              page.restrictedOrders.contains(record.orderId)
                  ? '支付争议核对中'
                  : _states[record.state] ?? '待核对',
            ),
            subtitle: Text('${record.orderId}\n${_terms(record.offer)}'),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy
                ? null
                : () {
                    setState(() {
                      _order = record;
                      _selected = null;
                      _notice = null;
                    });
                    _act(_Action.read);
                  },
          ),
      ],
      Wrap(
        spacing: 8,
        children: [
          TextButton(
            onPressed: _busy ? null : () => _load(),
            child: Text(_after == null ? '刷新记录' : '最新记录'),
          ),
          if (page.nextCursor != null)
            TextButton(
              onPressed: _busy ? null : () => _load(after: page.nextCursor),
              child: const Text('更早的订单'),
            ),
        ],
      ),
      if (!_uncertain && _after == null && !page.spendingPaused) ...[
        if (usdSandbox) ...[
          Text(
            '兑换算力卡 · USD 测试额度',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          TextField(
            key: const ValueKey('checkout-card-code'),
            controller: _card,
            enabled: !_busy,
            autocorrect: false,
            enableSuggestions: false,
            obscureText: true,
            enableIMEPersonalizedLearning: false,
            decoration: const InputDecoration(
              labelText: 'Orange 算力卡兑换码',
              hintText: 'OC-…',
            ),
          ),
          FilledButton(
            key: const ValueKey('checkout-card-redeem'),
            onPressed: _busy ? null : _redeem,
            child: const Text('兑换到当前个人账户'),
          ),
        ],
        if (!usdSandbox || page.offers.isNotEmpty) _packages(page),
        if (_selected case final offer?) ...[
          if (offer.regional case final rate?) _snapshot(offer, rate),
          Text('确认向本人测试账户创建订单？\n${_terms(offer)}\n只创建测试订单，下一步再打开支付页。'),
          FilledButton(
            key: const ValueKey('checkout-create'),
            onPressed: _busy ? null : _create,
            child: const Text('确认创建测试订单'),
          ),
        ],
      ],
    ],
  );
  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      controller: _expand,
      title: Focus(focusNode: _focus, child: const Text('个人测试充值')),
      leading: const Icon(Icons.add_card_outlined),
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
        const Text('仅限开发环境，请勿输入真实支付资料。浏览器返回不能证明已付款。'),
        if (_endpoint case final endpoint? when !_hidden) ...[
          Text('个人服务 · ${endpoint.origin}'),
          if (_refundTarget != null)
            const Text('仅核对本人的原订单，申请退款或撤回申请。退款授权不能购买或审批。'),
          if (_login == null) ...[
            if (endpoint.allowLocalDevelopmentCertificate)
              TextField(
                key: const ValueKey('checkout-ca'),
                controller: _pem,
                enabled: !_busy,
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(labelText: '开发服务证书'),
              ),
            FilledButton(
              key: const ValueKey('checkout-login'),
              onPressed: _busy ? null : _begin,
              child: Text(_refundTarget != null ? '单独授权测试退款' : '单独授权测试充值'),
            ),
          ] else if (!_linked) ...[
            SelectableText('配对编号 ${_login!.pairingId}'),
            if (_manual) SelectableText(_login!.loginUrl),
            TextField(
              key: const ValueKey('checkout-proof'),
              controller: _proof,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: '一次性配对码'),
            ),
            FilledButton(
              onPressed: _busy ? null : _confirm,
              child: Text(_refundTarget != null ? '确认测试退款配对' : '确认测试充值配对'),
            ),
          ],
          if (_login != null || _refundTarget != null)
            TextButton(
              onPressed: () => setState(() => _clear()),
              child: Text(_refundTarget != null ? '退出测试退款' : '断开测试充值授权'),
            ),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (!_hidden && _notice != null) Text(_notice!),
        if (_linked && _refundTarget != null && !_busy) ...[
          if (_snapshotRefund case final snapshot?) _refundDetails(snapshot),
          TextButton(
            onPressed: () => _readRefund(),
            child: const Text('查询原退款状态'),
          ),
        ],
        if (_page case final page? when !_hidden) ...[
          SelectableText(
            '用户 ${page.userId} · 个人账户 ${page.ownerId}\n测试商户 ${page.merchantId}',
          ),
          const SizedBox(height: 12),
          if (page.spendingPaused) ...[
            const Text('支付争议核对中，已暂停充值和新的付费调用。仍可查询原订单。'),
            if (page.restrictedOrders.contains(_order?.orderId))
              const Text('这笔订单正在核对，请勿重复支付。'),
          ],
          if (_pendingCreation case final offer?) ...[
            Text(_terms(offer)),
            const Text('只按本次授权保留的订单编号查询。断开授权后，请从原账户的测试订单列表核对。'),
            OutlinedButton.icon(
              key: const ValueKey('checkout-recover-create'),
              icon: const Icon(Icons.receipt_long_outlined),
              onPressed: _busy ? null : _recoverCreation,
              label: const Text('只读核对刚才的订单'),
            ),
          ] else if (_order case final order?)
            _details(order)
          else
            _catalog(page),
        ],
      ],
    ),
  );
}
