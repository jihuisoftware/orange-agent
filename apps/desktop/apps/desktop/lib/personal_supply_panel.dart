import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'contribution_settings.dart';
import 'local_worker_check.dart';
import 'personal_identity.dart';
import 'owner_sharing.dart';
import 'worker_drain.dart';
import 'supply_statement_view.dart';
import 'delivery_dialogue.dart';
import 'review_confirmation.dart';
import 'ledger_amount.dart';
import 'src/rust/api/account.dart'
    show PersonalApiEndpoint, personalApiEndpoint;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/personal_jobs.dart' show JobLogin;
import 'src/rust/api/personal_supply.dart';

class PersonalSupplyPanel extends StatefulWidget {
  const PersonalSupplyPanel({
    super.key,
    required this.handle,
    this.otherIdentity,
  });
  final String handle;
  final VisibleIdentity? otherIdentity;
  @override
  State<PersonalSupplyPanel> createState() => PersonalSupplyPanelState();
}

class PersonalSupplyPanelState extends State<PersonalSupplyPanel>
    with WidgetsBindingObserver {
  final _expansion = ExpansibleController();
  final _focus = FocusNode(skipTraversal: true);
  final _certificate = TextEditingController();
  final _proof = TextEditingController();
  PersonalApiEndpoint? _endpoint;
  JobLogin? _login;
  bool _linked = false;
  SupplyAuthorization _authority = SupplyAuthorization.read;
  bool get _sharing => _authority == SupplyAuthorization.sharing;
  OwnerSharing? _inventory;
  bool get _review => _authority == SupplyAuthorization.review;
  DeliveryReviewPage? _reviews;
  final _positionDialog = ReviewConfirmation();
  DeliveryEvidence? _confirming;
  Future<void>? _reviewRead;
  void _dismissPosition() {
    _positionDialog.dismiss();
    _confirming = null;
  }

  bool get _statement => _authority == SupplyAuthorization.statement;
  bool get _settings => _authority == SupplyAuthorization.settings;
  bool get _manage => _authority == SupplyAuthorization.manage;
  bool get _interrupt => _authority == SupplyAuthorization.interrupt;
  bool _busy = false;
  bool _expanded = false;
  bool _manual = false;
  bool _writing = false;
  int _generation = 0;
  Timer? _expiry;
  Timer? _refresh;
  SupplyPage? _page;
  Stopwatch? _observation;

  WorkerDrain get drain {
    final elapsed = _observation?.elapsed;
    if (!_expanded || !_linked || _writing || _statement || elapsed == null) {
      return WorkerDrain.unverified;
    }
    return observeDrain(_page, elapsed, after: _after);
  }

  SupplyStatement? _history;
  String _category = 'all';
  final _back = <String?>[];
  String? _after;
  String? _notice;
  ({SupplyDevice device, String action})? _intent;
  PersonalIdentity? _bound;
  PersonalIdentity? get visibleIdentity =>
      _page == null &&
          _history == null &&
          _reviews == null &&
          !(_sharing && _linked)
      ? null
      : _bound;

  void showSupply() {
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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  bool _current(int ticket) => mounted && _expanded && ticket == _generation;

  Future<bool> _retire(
    String handle,
    JobLogin login,
    SupplyAuthorization authorization,
  ) async {
    try {
      await disconnectSupplyLogin(
        handle: handle,
        authorization: authorization,
        pairingHandle: login.pairingHandle,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  void _clear({String? handle, bool waiting = false, String? notice}) {
    _generation++;
    _dismissPosition();
    _refresh?.cancel();
    _proof.clear();
    _certificate.clear();
    _page = null;
    _inventory = null;
    _reviews = null;
    _history = null;
    _back.clear();
    _category = 'all';
    _intent = null;
    _after = null;
    _bound = null;
    _busy = false;
    _notice = _writing
        ? (_review ? '交付复核提交结果待核对，请重新授权查看。' : '变更结果待核对。请重新登录查看设备状态。')
        : notice;
    _writing = false;
    if (waiting) return;
    _expiry?.cancel();
    final login = _login;
    _login = null;
    _linked = false;
    if (login != null) {
      final ticket = _generation;
      unawaited(
        _retire(handle ?? widget.handle, login, _authority).then((ok) {
          if (!ok && mounted && ticket == _generation) {
            setState(() => _notice = '${_notice ?? ""}本机授权已清空，服务端撤销未确认。');
          }
        }),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clear();
    _certificate.dispose();
    _proof.dispose();
    _focus.dispose();
    _expansion.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant PersonalSupplyPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.handle != widget.handle) {
      _clear(handle: oldWidget.handle);
      _endpoint = null;
      if (_expanded) _discover();
    } else if (_sharing &&
        _bound != null &&
        !canDisplayPersonalRead(
          widget.otherIdentity,
          _bound!.userId,
          _bound!.ownerId,
        )) {
      _clear(notice: accountConflict);
    } else if (_review &&
        _reviews != null &&
        !canDisplayPersonalRead(
          widget.otherIdentity,
          _reviews!.userId,
          _reviews!.ownerId,
        )) {
      _clear(notice: accountConflict);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        _endpoint = null;
        _clear(waiting: _login != null && !_linked && !_busy, notice: _notice);
      });
    } else if (_expanded && _endpoint == null) {
      _discover();
    }
  }

  Future<void> _discover() async {
    final ticket = _generation;
    try {
      final endpoint = await personalApiEndpoint(handle: widget.handle);
      if (_current(ticket)) setState(() => _endpoint = endpoint);
    } catch (_) {
      if (_current(ticket)) setState(() => _clear(notice: '无法核对供给服务地址。'));
    }
  }

  void _expire(int seconds) {
    _expiry?.cancel();
    _expiry = Timer(Duration(seconds: seconds), () {
      if (mounted) {
        setState(
          () => _clear(
            notice: _review
                ? '交付复核授权已过期，请重新登录。'
                : _statement
                ? '账单授权已超时，请重新登录。'
                : '设备授权已超时，请重新登录。',
          ),
        );
      }
    });
  }

  Future<void> _begin(SupplyAuthorization authorization) async {
    final target = _endpoint;
    if (target == null || _busy || _login != null || !_expanded) return;
    final ticket = ++_generation;
    final handle = widget.handle;
    final pem = _certificate.text.trim();
    setState(() {
      _busy = true;
      _authority = authorization;
      _notice = null;
    });
    try {
      final login = await beginSupplyLogin(
        handle: handle,
        authorization: authorization,
        localCertificatePem: pem.isEmpty ? null : pem,
      );
      final route = switch (authorization) {
        SupplyAuthorization.read => 'desktop-supply',
        SupplyAuthorization.manage => 'desktop-supply-control',
        SupplyAuthorization.interrupt => 'desktop-supply-interrupt',
        SupplyAuthorization.settings => 'desktop-supply-settings',
        SupplyAuthorization.statement => 'desktop-supply-statement',
        SupplyAuthorization.review => 'desktop-delivery-review',
        SupplyAuthorization.sharing => 'desktop-supply-sharing',
      };
      final prefix =
          '${target.origin}/api/v1/auth/$route?grant=${login.pairingId}&verifier=';
      if (!_current(ticket) ||
          Uri.tryParse(target.origin)?.scheme != 'https' ||
          !RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ).hasMatch(login.pairingId) ||
          !login.loginUrl.startsWith(prefix) ||
          !RegExp(r'^[0-9a-f]{64}$')
              .hasMatch(login.loginUrl.substring(prefix.length))) {
        await _retire(handle, login, authorization);
        throw StateError('untrusted login destination');
      }
      setState(() {
        _busy = false;
        _login = login;
        _manual = true;
        _certificate.clear();
      });
      _expire(480);
      final opened = await const MethodChannel('orange_agent/platform')
          .invokeMethod<bool>('openPersonalJobLogin', login.loginUrl);
      if (mounted && _login == login && opened == true) {
        setState(() => _manual = false);
      }
    } catch (_) {
      // A failed platform launch leaves the validated URL available.
      if (_current(ticket) && _login == null) {
        setState(() => _clear(notice: '无法开始设备配对，请检查服务地址和证书。'));
      }
    }
  }

  Future<void> _confirm() async {
    final login = _login;
    if (login == null || _linked || _busy || !_expanded) return;
    final ticket = ++_generation;
    final proof = _proof.text.trim();
    setState(() {
      _busy = true;
      _proof.clear();
      _notice = null;
    });
    try {
      final seconds = await confirmSupplyLogin(
        handle: widget.handle,
        authorization: _authority,
        pairingHandle: login.pairingHandle,
        proof: proof,
      );
      if (!_current(ticket)) return;
      _expire(seconds);
      _linked = true;
      _busy = false;
      if (_sharing) {
        await _readSharing();
      } else if (_review) {
        await _reviewPage();
      } else if (_statement) {
        await _statementPage();
      } else {
        await _read(null);
      }
    } catch (_) {
      if (_current(ticket)) {
        setState(
          () =>
              _clear(notice: _statement ? '未确认账单授权，请重新配对。' : '未确认设备授权，请重新配对。'),
        );
      }
    }
  }

  static bool _denied(Object error) =>
      error is BridgeError &&
      const {
        'ACCOUNT_SCOPE_DENIED',
        'ACCOUNT_KEY_INACTIVE',
        'JOB_LOGIN_EXPIRED',
      }.contains(error.code);

  Future<void> _readSharing({
    bool next = false,
    bool prev = false,
    String? message,
  }) async {
    if (!_sharing ||
        !_expanded ||
        !_linked ||
        _busy ||
        (next && _inventory?.next == null) ||
        (prev && _back.isEmpty)) {
      return;
    }
    final cursor = next
        ? _inventory!.next
        : prev
        ? _back.last
        : null;
    final old = _after;
    final n = ++_generation;
    setState(() {
      _busy = true;
      _inventory = null;
      _notice = message;
    });
    try {
      final page = await readOwnerSharing(
        handle: widget.handle,
        pairingHandle: _login!.pairingHandle,
        after: cursor,
      ).timeout(const Duration(seconds: 8));
      if (!_current(n)) return;
      final identity = (userId: page.userId, ownerId: page.ownerId);
      if ((_bound != null && identity != _bound) ||
          !canDisplayPersonalRead(
            widget.otherIdentity,
            page.userId,
            page.ownerId,
          )) {
        setState(() => _clear(notice: accountConflict));
        return;
      }
      setState(() {
        if (prev) {
          _back.removeLast();
        } else if (next) {
          _back.add(old);
        } else {
          _back.clear();
        }
        _bound = identity;
        _inventory = page;
        _busy = false;
        _after = cursor;
      });
    } catch (e) {
      if (!_current(n)) return;
      setState(() {
        if (_denied(e)) {
          _clear(notice: '共享授权已失效，请重新配对。');
        } else {
          _busy = false;
          _notice = '${message ?? ""}无法读取共享状态，请刷新核对。';
        }
      });
    }
  }

  Future<void> _applySharing(OwnerSharing page, SharingIntent intent) async {
    if (!_expanded ||
        !_sharing ||
        !_linked ||
        _busy ||
        !identical(page, _inventory) ||
        !intent.confirmed) {
      return;
    }
    if (!canDisplayPersonalRead(
          widget.otherIdentity,
          page.userId,
          page.ownerId,
        ) ||
        page.ownerId != intent.ownerId ||
        page.userId != intent.userId) {
      setState(() => _clear(notice: accountConflict));
      return;
    }
    final n = ++_generation;
    setState(() {
      _inventory = null;
      _busy = true;
      _writing = true;
      _notice = null;
    });
    var message = '共享设置已提交。';
    try {
      await changePricedSharing(
        handle: widget.handle,
        pairingHandle: _login!.pairingHandle,
        intent: intent,
      ).timeout(const Duration(seconds: 12));
    } catch (e) {
      if (!_current(n)) return;
      if (_denied(e)) {
        setState(() => _clear(notice: '共享授权已失效，请重新登录核对。'));
        return;
      }
      message = e is BridgeError && e.code == 'SUPPLY_CHANGE_REFUSED'
          ? '未更改共享设置，请核对账户、费率和已有授权。'
          : '结果待核对，已停止重试。';
    }
    if (!_current(n)) return;
    _busy = false;
    _writing = false;
    await _readSharing(message: message);
  }

  Future<void> _reviewPage({
    bool prev = false,
    bool next = false,
    bool poll = false,
    String? message,
  }) async {
    if (!_review || !_linked || !_expanded || _busy) {
      return;
    }
    if ((prev && _back.isEmpty) || (next && _reviews?.next == null)) {
      return;
    }
    final old = _after;
    final cursor = prev
        ? _back.last
        : next
        ? _reviews!.next
        : _after;
    final n = ++_generation;
    _refresh?.cancel();
    setState(() {
      _busy = true;
      if (!poll) {
        _dismissPosition();
        _reviews = null;
        _notice = message;
      }
    });
    try {
      final page = await readDeliveryReviews(
        handle: widget.handle,
        pairingHandle: _login!.pairingHandle,
        after: cursor,
      ).timeout(const Duration(seconds: 6));
      if (!_current(n)) {
        return;
      }
      final identity = (userId: page.userId, ownerId: page.ownerId);
      if ((_bound != null && identity != _bound) ||
          !canDisplayPersonalRead(
            widget.otherIdentity,
            page.userId,
            page.ownerId,
          )) {
        setState(() => _clear(notice: accountConflict));
        return;
      }
      setState(() {
        if (prev) {
          _back.removeLast();
        }
        if (next) {
          _back.add(old);
        }
        _after = cursor;
        _bound = identity;
        if (_confirming != null && !page.items.contains(_confirming)) {
          _dismissPosition();
          _notice = '复核依据已变化，请重新核对。';
        }
        _reviews = page;
        _busy = false;
      });
      _armRefresh(n);
    } catch (e) {
      if (!_current(n)) {
        return;
      }
      setState(() {
        if (_denied(e)) {
          _clear(notice: '交付复核授权失效，请重新登录。');
          return;
        }
        _dismissPosition();
        _reviews = null;
        _back.clear();
        _after = null;
        _busy = false;
        _notice = '交付复核读取失败。旧数据已清除，请刷新核对最新状态。';
      });
    }
  }

  void _armRefresh(int n) {
    _refresh?.cancel();
    _refresh = Timer(const Duration(seconds: 8), () {
      if (_current(n)) {
        // A modal does not suspend authorization or evidence checks.
        _reviewRead = _reviewPage(poll: true);
      }
    });
  }

  Future<void> _choosePosition(DeliveryEvidence item, String position) async {
    if (_busy ||
        !_linked ||
        !_review ||
        _reviews?.items.contains(item) != true) {
      return;
    }
    if (_confirming != null) return;
    final login = _login;
    _confirming = item;
    bool valid() =>
        mounted &&
        _linked &&
        _expanded &&
        _review &&
        login == _login &&
        identical(_confirming, item) &&
        _reviews?.items.contains(item) == true &&
        canDisplayPersonalRead(
          widget.otherIdentity,
          _reviews!.userId,
          _reviews!.ownerId,
        );
    final allowed = await _positionDialog.ask(
      context,
      title: '确认${deliveryPositions[position]}？',
      summary:
          '复核编号 ${item.ticket}\n原费用 ${ledgerAmount(item.charge, "测试微积分")}\n'
          '此决定只能提交一次，无法修改。双方同意后结案，保留异议时继续待处理。不会自动退款或改动结算。',
      action: '确认提交决定',
      buttonKey: 'review-confirm',
      valid: valid,
    );
    if (allowed && _busy) await _reviewRead;
    final current = valid();
    if (identical(_confirming, item)) _confirming = null;
    if (!allowed || !current || _busy) return;
    final n = ++_generation;
    _refresh?.cancel();
    final page = _reviews!;
    if (!canDisplayPersonalRead(
      widget.otherIdentity,
      page.userId,
      page.ownerId,
    )) {
      setState(() => _clear(notice: accountConflict));
      return;
    }
    setState(() {
      _writing = true;
      _busy = true;
      _reviews = null;
      _notice = null;
    });
    String notice;
    try {
      final ack = await submitDeliveryPosition(
        handle: widget.handle,
        pairingHandle: _login!.pairingHandle,
        decision: DeliveryPosition(
          ticket: item.ticket,
          basis: item.basis,
          position: position,
          confirmed: true,
        ),
      );
      if (ack.party != item.party || ack.charge != item.charge) {
        throw StateError('receipt mismatch');
      }
      notice = '决定已记录，原$testBalanceLabel结算保持不变。';
    } catch (e) {
      if (!_current(n)) {
        return;
      }
      if (_denied(e)) {
        setState(() => _clear(notice: '授权已失效，请重新登录核对。'));
        return;
      }
      notice = e is BridgeError && e.code == 'SUPPLY_CHANGE_REFUSED'
          ? '状态发生变化，提交被拒绝。请核对最新证据。'
          : '提交结果未确认。不会自动重发，请核对最新记录。';
    }
    if (!_current(n)) {
      return;
    }
    _writing = false;
    _busy = false;
    await _reviewPage(message: notice);
  }

  Future<void> _statementPage({
    String? category,
    bool previous = false,
    bool next = false,
    bool periodic = false,
  }) async {
    if (!_statement || !_linked || !_expanded || _busy) return;
    if ((previous && _back.isEmpty) || (next && _history?.nextCursor == null)) {
      return;
    }
    final old = _after;
    final filter = category ?? _category;
    final String? after = category != null
        ? null
        : next
        ? _history!.nextCursor
        : previous
        ? _back.last
        : _after;
    final ticket = ++_generation;
    _refresh?.cancel();
    setState(() {
      _busy = true;
      _notice = null;
      if (!periodic) _history = null;
    });
    try {
      final page = await readSupplyStatement(
        handle: widget.handle,
        pairingHandle: _login!.pairingHandle,
        category: filter,
        after: after,
      ).timeout(const Duration(seconds: 5));
      if (!_current(ticket)) return;
      final identity = (userId: page.userId, ownerId: page.ownerId);
      if ((_bound != null && _bound != identity) ||
          !canDisplayPersonalRead(
            widget.otherIdentity,
            page.userId,
            page.ownerId,
          )) {
        setState(() => _clear(notice: accountConflict));
        return;
      }
      if (page.category != filter ||
          page.scope != 'supply:statement' ||
          page.withdrawable) {
        setState(() => _clear(notice: '账单授权范围或状态异常，请重新登录。'));
        return;
      }
      setState(() {
        if (category != null) _back.clear();
        if (previous) _back.removeLast();
        if (next) _back.add(old);
        _after = after;
        _category = filter;
        _bound = identity;
        _history = page;
        _busy = false;
      });
      _refresh = Timer(const Duration(seconds: 5), () {
        if (_current(ticket)) _statementPage(periodic: true);
      });
    } catch (error) {
      if (!_current(ticket)) return;
      setState(() {
        if (_denied(error)) {
          _clear(notice: '账单授权已失效，请重新登录。');
        } else {
          _history = null;
          _after = null;
          _back.clear();
          _busy = false;
          _notice = '无法核对账单，旧数据已清除。请刷新后重试。';
        }
      });
    }
  }

  Future<void> _read(String? after, {bool periodic = false}) async {
    if (_statement || _review || _sharing) return;
    if (_busy || !_linked || !_expanded) return;
    final ticket = ++_generation;
    _refresh?.cancel();
    setState(() {
      _busy = true;
      if (!periodic) {
        _intent = null;
        _page = null;
      }
      _after = after;
    });
    try {
      final page = await readPersonalSupply(
        handle: widget.handle,
        pairingHandle: _login!.pairingHandle,
        after: after,
      ).timeout(const Duration(seconds: 5));
      if (!_current(ticket)) return;
      final person = (userId: page.userId, ownerId: page.ownerId);
      if ((_bound != null && _bound != person) ||
          !canDisplayPersonalRead(
            widget.otherIdentity,
            page.userId,
            page.ownerId,
          )) {
        setState(() => _clear(notice: accountConflict));
        return;
      }
      final requiredScope = switch (_authority) {
        SupplyAuthorization.read => 'supply:read',
        SupplyAuthorization.manage => 'supply:manage',
        SupplyAuthorization.interrupt => 'supply:interrupt',
        SupplyAuthorization.settings => 'supply:settings',
        SupplyAuthorization.statement => 'supply:statement',
        SupplyAuthorization.review => 'delivery:review',
        SupplyAuthorization.sharing => 'supply:sharing',
      };
      if (page.scope != requiredScope) {
        setState(() => _clear(notice: '授权范围变化，请重新登录。'));
        return;
      }
      setState(() {
        if (_intent != null && !page.data.contains(_intent!.device)) {
          _intent = null;
          _notice = '设备状态已变化，请重新选择操作。';
        }
        _page = page;
        _observation = Stopwatch()..start();
        _bound = person;
        _busy = false;
      });
      _refresh = Timer(const Duration(seconds: 5), () {
        if (_current(ticket)) _read(after, periodic: true);
      });
    } catch (error) {
      if (!_current(ticket)) return;
      setState(() {
        if (_denied(error)) {
          _clear(notice: '设备授权已失效，请重新登录。');
        } else {
          _page = null;
          _intent = null;
          _busy = false;
          _notice = '设备状态未知，请刷新后核对接单策略。';
        }
      });
    }
  }

  Future<void> _apply(SupplyDevice device, String action) async {
    if (!_linked ||
        (action == "interrupt"
            ? !_interrupt || device.interruptToken == null
            : !_manage) ||
        _busy ||
        !_expanded ||
        _intent != (device: device, action: action) ||
        _page?.data.contains(device) != true) {
      return;
    }
    await _submit(
      device,
      action,
      () => changePersonalSupply(
        handle: widget.handle,
        pairingHandle: _login!.pairingHandle,
        change: SupplyChange(
          nodeId: device.nodeId,
          nodeVersion: device.nodeVersion,
          expectedRevision: device.revision,
          action: action,
          interruptToken: action == "interrupt" ? device.interruptToken : null,
        ),
      ),
    );
  }

  Future<void> _submit(
    SupplyDevice device,
    String action,
    Future<String> Function() write,
  ) async {
    if (!_linked ||
        !_expanded ||
        _busy ||
        _page?.data.contains(device) != true ||
        ((action == 'window' || action == 'rate') != _settings)) {
      return;
    }
    final ticket = ++_generation;
    _refresh?.cancel();
    setState(() {
      _busy = true;
      _writing = true;
      _intent = null;
      _page = null;
      _notice = null;
    });
    try {
      await write();
      if (!_current(ticket)) return;
      _notice = action == "interrupt" ? '已请求取消并暂停接单。请核对最新任务占用状态。' : '服务端已记录变更。';
    } catch (error) {
      if (!_current(ticket)) return;
      if (_denied(error)) {
        setState(() {
          _writing = false;
          _clear(notice: '设备授权已失效，请重新登录。');
        });
        return;
      }
      _notice = error is BridgeError && error.code == 'SUPPLY_CHANGE_REFUSED'
          ? '变更被拒绝，请核对最新状态。'
          : '变更结果未确认，未自动重试。请核对最新状态。';
    }
    _writing = false;
    _busy = false;
    await _read(_after);
  }

  static const _verbs = {
    'interrupt': '立即暂停',
    'pause': '暂停接单',
    'drain': '排空任务',
    'resume': '恢复接单',
  };
  Widget _choose(SupplyDevice device, String action) => OutlinedButton(
    key: ValueKey('supply-$action-${device.nodeId}'),
    onPressed: _busy
        ? null
        : () => setState(() {
            _intent = (device: device, action: action);
            _notice = null;
          }),
    child: Text(_verbs[action]!),
  );

  Widget _device(SupplyDevice device) {
    final state = const {
      'online': '已上线',
      'offline': '离线',
      'revoked': '已撤销',
      'quarantined': '已隔离',
      'draining': '节点排空中',
      'pending': '待审核',
    }[device.nodeState];
    final connection = const {
      'live': '连接有效',
      'unseen': '无连接记录',
      'expired': '连接过期',
      'untrusted': '连接未验证',
    }[device.connection];
    final occupancy = const {
      'idle': '无待处理派单',
      'offered': '待确认派单',
      'running': '任务执行中',
      'stopping': '取消中，等待回收确认',
      'unknown': '占用未知',
    }[device.occupancy];
    final policy = const {
      'enabled': '允许接单',
      'paused': '已暂停接单',
      'draining': '已要求排空',
    }[device.mode];
    final action = _intent?.device == device ? _intent?.action : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(),
        Text(
          '${device.nodeId} · ${device.region}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        Text('$state · $connection · $occupancy'),
        Text(
          '$policy · ${device.ready ? "接单通道就绪" : "接单通道未就绪"}',
          key: ValueKey('policy-${device.nodeId}'),
        ),
        if (_settings && device.settings != null)
          ContributionSettings(
            key: ValueKey((
              device.nodeId,
              device.nodeVersion,
              device.nodeState,
              device.settings!.revision,
            )),
            device: device,
            person: _bound!,
            handle: widget.handle,
            pairing: _login!.pairingHandle,
            busy: _busy,
            onInvalid: (reason) => setState(() => _clear(notice: reason)),
            onWindow: (change) => _submit(
              device,
              'window',
              () => updateSupplyWindow(
                handle: widget.handle,
                pairingHandle: _login!.pairingHandle,
                change: change,
              ),
            ),
            onFloor: (change) => _submit(
              device,
              'rate',
              () => updateSupplyFloor(
                handle: widget.handle,
                pairingHandle: _login!.pairingHandle,
                change: change,
              ),
            ),
          ),
        if ((_manage || (_interrupt && device.interruptToken != null)) &&
            device.nodeState != 'revoked')
          if (action == null)
            Wrap(
              spacing: 8,
              children: [
                if (_interrupt)
                  _choose(device, 'interrupt')
                else ...[
                  if (device.mode != 'paused') _choose(device, 'pause'),
                  if (device.mode != 'draining') _choose(device, 'drain'),
                  if (device.canResume) _choose(device, 'resume'),
                ],
              ],
            )
          else ...[
            Text(
              action == 'interrupt'
                  ? '立即暂停 ${device.nodeId} 并取消当前任务？未交付的任务可能没有收益。设备将停止接单，须另行授权恢复。'
                  : '对 ${device.nodeId} 执行「${_verbs[action]}」？${action == "resume" ? "新任务可能使用处理器、内存和网络。" : "停止新派单，已获准的任务仍可继续。"}',
            ),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: _busy ? null : () => _apply(device, action),
                  child: Text('确认${_verbs[action]}'),
                ),
                TextButton(
                  onPressed: () => setState(() => _intent = null),
                  child: const Text('取消变更'),
                ),
              ],
            ),
          ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      controller: _expansion,
      title: Focus(focusNode: _focus, child: const Text('个人供给设备')),
      leading: const Icon(Icons.dns_outlined),
      onExpansionChanged: (expanded) {
        setState(() {
          _expanded = expanded;
          _endpoint = null;
          _clear();
        });
        if (expanded) _discover();
      },
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_expanded && _login == null)
          LocalWorkerCheck(key: ValueKey(widget.handle)),
        if (_endpoint case final endpoint?) ...[
          Text('供给服务 · ${endpoint.origin}'),
          if ((!_statement && !_review) || _login == null)
            const Text('查看本人已登记的设备。接单通道就绪仅表示调度条件满足，模型、硬件和实际容量仍需单独核验。'),
          if (_login == null) ...[
            const ExpansionTile(
              key: ValueKey('supply-sharing-guide'),
              title: Text('如何开启或停止共享'),
              tilePadding: EdgeInsets.zero,
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('这里管理个人测试市场。配对自有设备后仍需单独登记供给节点。进入“管理算力共享”可单独授权好友或公开挂牌。'),
                Text('先用“只读查看设备”核对节点，再单独授权设置时段与最低净价。手动接单还需在供给机上授权本次任务。'),
                Text('在“管理接单策略”中暂停新派单或排空任务。如需取消正在执行的任务，请另选“授权中断当前任务”，并核对回收状态。'),
                Text('断开桌面授权只结束本次管理会话。停止接单后，还请撤回试点邀请或挂牌。'),
              ],
            ),
            if (endpoint.allowLocalDevelopmentCertificate)
              TextField(
                key: const ValueKey('supply-ca'),
                controller: _certificate,
                enabled: !_busy,
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(labelText: '供给服务开发证书'),
              ),
            Wrap(
              spacing: 12,
              children: [
                FilledButton(
                  key: const ValueKey('supply-read'),
                  onPressed: _busy
                      ? null
                      : () => _begin(SupplyAuthorization.read),
                  child: const Text('只读查看设备'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('sharing-login'),
                  onPressed: _busy
                      ? null
                      : () => _begin(SupplyAuthorization.sharing),
                  icon: const Icon(Icons.share_outlined),
                  label: const Text('管理算力共享'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('delivery-login'),
                  onPressed: _busy
                      ? null
                      : () => _begin(SupplyAuthorization.review),
                  icon: const Icon(Icons.handshake_outlined),
                  label: const Text('交付复核'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('statement-login'),
                  onPressed: _busy
                      ? null
                      : () => _begin(SupplyAuthorization.statement),
                  icon: const Icon(Icons.receipt_long_outlined),
                  label: const Text('查看收益与失败任务'),
                ),
                OutlinedButton(
                  key: const ValueKey('supply-manage'),
                  onPressed: _busy
                      ? null
                      : () => _begin(SupplyAuthorization.manage),
                  child: const Text('管理接单策略'),
                ),
                OutlinedButton(
                  key: const ValueKey('supply-settings-login'),
                  onPressed: _busy
                      ? null
                      : () => _begin(SupplyAuthorization.settings),
                  child: const Text('设置时段与最低净价'),
                ),
                OutlinedButton(
                  key: const ValueKey('supply-interrupt-login'),
                  onPressed: _busy
                      ? null
                      : () => _begin(SupplyAuthorization.interrupt),
                  child: const Text('授权中断当前任务'),
                ),
              ],
            ),
          ] else if (!_linked) ...[
            SelectableText('配对编号 ${_login!.pairingId}'),
            Text(
              _sharing
                  ? '请在浏览器核对本人的共享授权。授权好友和公开挂牌需分别确认，不会开启设备管理或支付权限。'
                  : _review
                  ? '请核对浏览器配对编号。仅授权查看本人参与的测试订单复核、答复或确认结案。不能查看问答正文或修改结算。'
                  : _statement
                  ? '请核对浏览器的配对编号。仅授权查看本人收益余额和任务明细，不能修改接单状态、下单或提现。'
                  : _settings
                  ? '请核对浏览器中的编号和用途。此授权可修改接单时段与最低净价。放宽条件后可能接到新任务，仍需逐项确认。'
                  : _interrupt
                  ? '请在浏览器核对用途和编号。此授权允许查看设备、请求取消正在运行的任务并暂停接单，不能恢复接单。每次中断均须确认。'
                  : _manage
                  ? '请在浏览器登录并核对编号。管理授权允许查看、暂停、排空和恢复本人设备的接单。每项变更须另行确认。'
                  : '请在浏览器登录并核对编号。只读授权仅允许查看本人设备状态。',
            ),
            if (_manual) SelectableText(_login!.loginUrl),
            TextField(
              key: const ValueKey('supply-proof'),
              controller: _proof,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: _review
                    ? '交付复核一次性配对码'
                    : _statement
                    ? '账单一次性配对码'
                    : '设备一次性配对码',
              ),
            ),
            Wrap(
              spacing: 12,
              children: [
                FilledButton(
                  onPressed: _busy || _proof.text.trim().isEmpty
                      ? null
                      : _confirm,
                  child: Text(
                    _sharing
                        ? '确认共享授权'
                        : _review
                        ? '确认交付复核授权'
                        : _statement
                        ? '确认账单只读授权'
                        : _settings
                        ? '确认供给设置授权'
                        : _interrupt
                        ? '确认中断授权'
                        : _manage
                        ? '确认设备管理授权'
                        : '确认设备只读授权',
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() => _clear()),
                  child: Text(
                    _review
                        ? '取消复核配对'
                        : _statement
                        ? '取消账单配对'
                        : '取消设备配对',
                  ),
                ),
              ],
            ),
          ] else if (_sharing) ...[
            Text('机主设置 · 仅限$testBalanceLabel。停止公开挂牌不影响好友，移除好友也不会关闭公开挂牌。'),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: _busy ? null : () => _readSharing(),
                  child: const Text('刷新共享'),
                ),
                if (_back.isNotEmpty)
                  TextButton(
                    onPressed: _busy ? null : () => _readSharing(prev: true),
                    child: const Text('上一页'),
                  ),
                if (_inventory?.next != null)
                  TextButton(
                    onPressed: _busy ? null : () => _readSharing(next: true),
                    child: const Text('下一页'),
                  ),
                TextButton(
                  onPressed: () => setState(() => _clear(notice: '共享管理授权已断开。')),
                  child: const Text('断开共享授权'),
                ),
              ],
            ),
            if (_inventory case final page?)
              OwnerSharingEditor(
                key: ObjectKey(page),
                page: page,
                onConfirm: (i) => _applySharing(page, i),
              ),
          ] else if (_review) ...[
            Text('个人交付复核 · 仅限$testBalanceLabel'),
            const Text('查看自己参与的复核。对方看不到你的账户、问答和设备凭据。'),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: _busy ? null : () => _reviewPage(),
                  child: const Text('刷新复核'),
                ),
                TextButton(
                  onPressed: () => setState(() => _clear(notice: '本机复核授权已清空。')),
                  child: const Text('断开复核授权'),
                ),
              ],
            ),
            if (_reviews case final reviews?) ...[
              if (reviews.items.isEmpty) const Text('当前没有需要双方处理的复核记录。'),
              for (final row in reviews.items)
                DeliveryDialogue(
                  evidence: row,
                  submit: _busy
                      ? null
                      : (position) => _choosePosition(row, position),
                ),
              Wrap(
                children: [
                  if (_back.isNotEmpty)
                    TextButton(
                      onPressed: _busy ? null : () => _reviewPage(prev: true),
                      child: const Text('上一页复核'),
                    ),
                  if (reviews.next != null)
                    TextButton(
                      onPressed: _busy ? null : () => _reviewPage(next: true),
                      child: const Text('下一页复核'),
                    ),
                ],
              ),
            ],
          ] else if (_statement) ...[
            const Text('个人供给账单 · 只读授权'),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final filter in const {
                  'all': '全部明细',
                  'delivered': '已交付',
                  'unsuccessful': '失败与取消',
                }.entries)
                  ChoiceChip(
                    label: Text(filter.value),
                    selected: _category == filter.key,
                    onSelected: _busy
                        ? null
                        : (_) => _statementPage(category: filter.key),
                  ),
              ],
            ),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: _busy ? null : () => _statementPage(),
                  child: const Text('刷新账单'),
                ),
                TextButton(
                  onPressed: () => setState(() => _clear(notice: '本机账单授权已清空。')),
                  child: const Text('断开账单授权'),
                ),
              ],
            ),
            if (_history case final page?) ...[
              SupplyStatementView(page: page),
              Wrap(
                spacing: 8,
                children: [
                  if (_back.isNotEmpty)
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => _statementPage(previous: true),
                      child: const Text('上一页明细'),
                    ),
                  if (page.nextCursor != null)
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => _statementPage(next: true),
                      child: const Text('下一页明细'),
                    ),
                ],
              ),
            ],
          ] else ...[
            Text(
              _settings
                  ? '供给设置授权 · 不可中断或恢复任务'
                  : _interrupt
                  ? '设备中断授权'
                  : _manage
                  ? '设备管理授权 · 不会启停本机 Worker'
                  : '设备只读授权',
            ),
            if (_settings)
              const Text('时段和净价同时生效，不能绕过本机空闲、供电或手动授权条件。当前不支持功耗上限设置。'),
            if (_interrupt)
              const Text(
                '只有已核对且运行中的 CPU 任务可立即暂停。无法确认占用时请勿重复操作。只需停止新派单或恢复接单，请断开后选择管理接单策略。',
              ),
            if (_manage)
              const Text('暂停和排空都停止新派单，运行中的任务可以完成。恢复接单需要新的有效心跳且没有未决任务。'),
            Wrap(
              spacing: 12,
              children: [
                TextButton(
                  onPressed: _busy
                      ? null
                      : () {
                          _notice = null;
                          _read(_after);
                        },
                  child: const Text('刷新设备'),
                ),
                if (_after != null)
                  TextButton(
                    onPressed: _busy ? null : () => _read(null),
                    child: const Text('回到设备首页'),
                  ),
                if (_page?.nextCursor case final next?)
                  TextButton(
                    onPressed: _busy ? null : () => _read(next),
                    child: const Text('下一页设备'),
                  ),
                TextButton(
                  onPressed: () => setState(() => _clear(notice: '本机设备授权已清空。')),
                  child: const Text('断开设备授权'),
                ),
              ],
            ),
          ],
        ] else if (_expanded && _notice != null)
          TextButton(onPressed: _discover, child: const Text('重试核对供给服务')),
        if (_busy && _page == null && _history == null)
          const LinearProgressIndicator(),
        if (_notice case final notice?) Text(notice),
        if (_page case final page?) ...[
          Text('设备归属账户 ${page.ownerId}'),
          if (page.data.isEmpty)
            Text(_after == null ? '尚无已登记的个人设备。' : '没有更多设备。'),
          for (final device in page.data) _device(device),
        ],
      ],
    ),
  );
}
