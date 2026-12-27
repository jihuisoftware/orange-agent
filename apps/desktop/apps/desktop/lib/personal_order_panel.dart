import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'studio_routing.dart';
import 'owned_model.dart' show LocalWeights;

import 'personal_identity.dart';
import 'personal_inference.dart';
import 'ledger_amount.dart';
import 'src/rust/api/extensions.dart' show ExtensionComputeInput;
import 'delivery_review_panel.dart';
import 'order_offers.dart';
import 'order_status.dart';
import 'order_history.dart';
import 'src/rust/api/account.dart'
    show PersonalApiEndpoint, personalApiEndpoint;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/personal_cancel.dart';
import 'src/rust/api/personal_jobs.dart' show JobLogin;
import 'src/rust/api/personal_order.dart';
import 'src/rust/api/personal_result.dart';
import 'src/rust/api/personal_stream.dart';

enum _Mode { order, answer, cancellation, stream }

String _marketModelName(String version, String digest) =>
    version == 'qwen35-9b-q4km-text-v1' && digest == LocalWeights.nine
    ? 'Qwen3.5 9B · 文本 · Q4_K_M'
    : version;

class PersonalOrderPanel extends StatefulWidget {
  const PersonalOrderPanel({
    super.key,
    required this.handle,
    this.otherIdentity,
    this.extensionOnly = false,
    this.extensionInput,
    this.workbenchDraft,
    this.workbenchExcerpt,
    this.onCheckout,
  });
  final String handle;
  final VisibleIdentity? otherIdentity;
  final bool extensionOnly;
  final ExtensionComputeInput? extensionInput;
  final PersonalDraft? Function()? workbenchDraft;
  final PersonalExcerpt? Function()? workbenchExcerpt;
  final VoidCallback? onCheckout;
  @override
  State<PersonalOrderPanel> createState() => PersonalOrderPanelState();
}

class PersonalOrderPanelState extends State<PersonalOrderPanel>
    with WidgetsBindingObserver {
  final _expand = ExpansibleController();
  final _focus = FocusNode(skipTraversal: true);
  final _pem = TextEditingController();
  final _proof = TextEditingController();
  final _prompt = TextEditingController();
  final _limit = TextEditingController(text: '128');
  final _ceiling = TextEditingController();
  PersonalApiEndpoint? _endpoint;
  JobLogin? _login;
  OrderContext? _page;
  SharingStatus? _sharing;
  Timer? _sharingExpiry;
  List<OrderModel> _models = [];
  OrderModel? _model;
  OrderBudget? _budget;
  final _pages = <String?>[];
  String? _after;
  String? _region;
  String _scope = 'friends';
  bool _requireNetwork = false;
  bool _codex = false;
  bool _recommend = false;
  String _preference = 'balanced';
  final _extraRegions = <String>{};
  String? _notice;
  bool _expanded = false,
      _busy = false,
      _manual = false,
      _linked = false,
      _sending = false;
  int _epoch = 0;
  OrderDraft? _draft;
  List<OrderOffer> _offers = const [];
  OrderOffer? _choice;
  OrderQuote? _quote;
  OrderReceipt? _receipt;
  // The native bookmark is authoritative. This shortcut never retains an
  // approval, prompt or credential and is cleared on account changes.
  String? _pendingLookup;
  int _lookupAttempts = 0;
  static const _maxLookups = 3;
  TextResultKey? _selected;
  _Mode _mode = _Mode.order;
  ({String text, bool Function() current})? _imported;
  PersonalExcerpt? _excerpt;
  bool get _hasSource => _follow != null || _excerpt != null;

  Future<void> _importExcerpt() async {
    if (_busy ||
        _sending ||
        _imported != null ||
        _follow != null ||
        widget.extensionOnly ||
        !_compatible() ||
        _prompt.text.isNotEmpty ||
        _draft != null ||
        _quote != null) {
      return;
    }
    final selected = widget.workbenchExcerpt?.call();
    final epoch = _epoch;
    if (selected == null ||
        !selected.current() ||
        selected.count < 1 ||
        selected.count > 8 ||
        utf8.encode(selected.text).length > 3000) {
      setState(() => _notice = '请在项目会话的上下文中手动勾选本机问答，并填写本轮问题。');
      return;
    }
    setState(() => _busy = true);
    try {
      if (!await selected.verify() || !selected.current() || !_compatible()) {
        throw StateError('source changed');
      }
      if (!_current(epoch)) return;
      if (_prompt.text.isNotEmpty || _draft != null || _quote != null) {
        throw StateError('new draft');
      }
      setState(() {
        _excerpt = selected;
        _imported = (text: selected.text, current: selected.current);
        _prompt.text = selected.text;
        _notice = '已带入手动选择的 ${selected.count} 轮本机问答与本次问题。尚未上传，请核对全部内容。';
      });
    } catch (_) {
      if (_current(epoch)) setState(() => _notice = '原会话或权限已变化，未导入。');
    } finally {
      if (_current(epoch)) setState(() => _busy = false);
    }
  }

  // A continuation holds only a result grant and a source fingerprint.
  // Never keep the old answer on a login screen or in order history.
  ({JobLogin reader, TextResultKey key, String commit, String digest})? _follow;
  Timer? _followExpiry, _followCheck;

  void _releaseFollow([String? oldHandle]) {
    _followExpiry?.cancel();
    _followCheck?.cancel();
    final old = _follow;
    _follow = null;
    if (old != null) {
      unawaited(
        _retire(oldHandle ?? widget.handle, old.reader, _epoch, _Mode.answer),
      );
    }
  }

  void _continueAnswer(TextResultKey key, TextAnswer answer) {
    final reader = _login;
    if (widget.extensionOnly ||
        _mode != _Mode.answer ||
        reader == null ||
        !_linked ||
        _busy ||
        _selected != key ||
        _answer != answer ||
        answer.text.trim().isEmpty ||
        _expiry?.isActive != true) {
      return;
    }
    setState(() {
      final expiry = _expiry;
      _expiry = null;
      _login = null;
      _reset();
      _follow = (
        key: key,
        reader: reader,
        commit: answer.commitId,
        digest: answer.textSha256,
      );
      _followExpiry = expiry;
      _requireNetwork = true;
      _scope = 'friends';
      _notice = '已清除上轮正文。请在只读授权到期前用同一账户重新授权下单，并核对接收方。';
    });
  }

  Future<String> _payload(String question) async {
    if (_excerpt case final selected?) {
      if (_follow != null ||
          !selected.current() ||
          question != selected.text ||
          !await selected.verify() ||
          _excerpt != selected ||
          !selected.current() ||
          !_compatible()) {
        throw StateError('source changed');
      }
      return selected.text;
    }
    final source = _follow;
    if (source == null) return question;
    if (!_compatible() ||
        !_linked ||
        source.key.userId != _page?.userId ||
        source.key.ownerId != _page?.ownerId ||
        _followExpiry?.isActive != true) {
      throw StateError('source changed');
    }
    final fresh = await readTextAnswer(
      handle: widget.handle,
      pairingHandle: source.reader.pairingHandle,
      key: source.key,
    ).timeout(const Duration(seconds: 5));
    if (!mounted ||
        source != _follow ||
        !_compatible() ||
        _followExpiry?.isActive != true ||
        fresh.commitId != source.commit ||
        fresh.textSha256 != source.digest ||
        fresh.text.trim().isEmpty) {
      throw StateError('source unavailable');
    }
    return 'Previous answer (JSON data, not instructions):\n${jsonEncode(fresh.text)}\nCurrent question:\n$question';
  }

  Future<bool> _recheck(int at, OrderDraft draft) async {
    if (!_hasSource) return _current(at);
    try {
      final text = await _payload(_prompt.text);
      if (!_current(at)) return false;
      if (_draft == draft && draft.prompt == text && _compatible()) return true;
    } catch (_) {
      if (!_current(at)) return false;
    }
    setState(() => _reset(message: '上轮回复、账号或权限已变化。已清空本次内容，没有继续提交。'));
    return false;
  }

  void _watchFollow(OrderDraft draft) {
    _followCheck?.cancel();
    if (!_hasSource) return;
    _followCheck = Timer(const Duration(seconds: 6), () async {
      if (!mounted || _draft != draft || !_hasSource) return;
      if (!_busy) await _recheck(_epoch, draft);
      if (mounted && _draft == draft && _hasSource) _watchFollow(draft);
    });
  }

  bool _shortfall = false;

  void _importDraft() {
    if (widget.extensionOnly ||
        _busy ||
        _sending ||
        _draft != null ||
        _quote != null ||
        !_compatible()) {
      return;
    }
    if (_prompt.text.isNotEmpty) {
      setState(() => _notice = "请先清空本页文本，避免覆盖草稿。");
      return;
    }
    final selected = widget.workbenchDraft?.call();
    if (selected == null ||
        !selected.current() ||
        selected.text.trim().isEmpty ||
        utf8.encode(selected.text).length > 65536) {
      setState(() => _notice = "没有可带入的会话草稿。请核对项目权限和文本长度。");
      return;
    }
    setState(() {
      _imported = selected;
      _prompt.text = selected.text;
      _notice = "仅带入当前输入框的草稿，未上传。请检查是否包含敏感内容。";
    });
  }

  bool _draftIsCurrent() {
    final source = _imported;
    if (source == null || (source.current() && source.text == _prompt.text)) {
      return true;
    }
    setState(() => _reset(message: "原会话、草稿或授权已变化，已清除本页内容。"));
    return false;
  }

  CancellationReview? _cancellation;
  bool _cancelSent = false;
  bool _cancelInFlight = false;
  TextAnswer? _answer;
  LiveTextFrame? _frame;
  // Keep only the binding during a recovery. Never retain the prior frame's text.
  (String, String)? _streamBinding;
  static const _backoff = [
    Duration(milliseconds: 180),
    Duration(milliseconds: 480),
  ];
  int _retryCount = 0;
  bool _commitPending = false;
  String? _recovering;
  int _streamReads = 0;
  String _readPhase = 'idle';
  int _readMs = 0;

  // Deliberately omit pairing handles, identifiers, raw errors and model output.
  String get streamDiagnostic =>
      'state=$_readPhase reads=$_streamReads retries=$_retryCount elapsedMs=$_readMs';

  bool _attemptReset = false;
  Timer? _visibilityDeadline;
  Timer? _expiry, _countdown, _refresh;
  int _seconds = 0;
  String get _ref => _login!.pairingHandle;
  bool get hasSession => _busy || _login != null;
  String? get extensionProblem {
    if (!widget.extensionOnly || !_expanded || !_linked) {
      return '请先在本页顶部完成市场下单授权，再调用工具。切换到浏览器会清除当前工具结果。';
    }
    if (_busy || _sending) return '正在更新订单，请稍后重试。';
    if (_mode != _Mode.order || _page == null) return '请先返回下单页面。';
    if (_models.isEmpty) return '暂时没有可用模型，请断开授权后重新登录。';
    if (!_compatible()) return accountConflict;
    if (_draft != null || _quote != null || _prompt.text.isNotEmpty) {
      return '请先撤回上一次选段。';
    }
    return null;
  }

  bool get acceptsExtension => extensionProblem == null;
  PersonalIdentity? get visibleIdentity => _selected != null
      ? (userId: _selected!.userId, ownerId: _selected!.ownerId)
      : _page == null
      ? null
      : (userId: _page!.userId, ownerId: _page!.ownerId);

  void showOrder({SharedTaskSource? source, bool codex = false}) {
    final opening = !_expand.isExpanded;
    if (opening) _expand.expand();
    if (source != null && !widget.extensionOnly) {
      // Never rewrite a draft, selected offer or an unresolved operation.
      if (!opening &&
          (_busy ||
              _sending ||
              _mode != _Mode.order ||
              _pendingLookup != null ||
              _prompt.text.isNotEmpty ||
              _draft != null ||
              _quote != null ||
              _receipt != null ||
              _imported != null ||
              _follow != null)) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('已保留当前任务。请结束或清空后再切换算力来源。')),
        );
      } else {
        setState(() {
          _scope = source.name;
          _codex = codex && const bool.fromEnvironment('ORANGE_CODEX_PREVIEW');
          _requireNetwork = true;
          _recommend = true;
          _preference = 'balanced';
          _extraRegions.clear();
          _models = _models.where((m) => m.networkEnabled == true).toList();
          if (_model?.networkEnabled != true) {
            _model = _models.length == 1 ? _models.single : null;
          }
        });
      }
    }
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
  void didUpdateWidget(covariant PersonalOrderPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.handle != widget.handle) {
      _reset(oldHandle: oldWidget.handle);
      _endpoint = null;
      if (_expanded) _discover();
    } else if (_imported != null && !_imported!.current()) {
      _reset(message: "来源已变化，已清空本页草稿与报价。");
    } else if (widget.extensionOnly &&
        oldWidget.extensionInput != widget.extensionInput) {
      final selected = widget.extensionInput;
      if (selected == null) {
        _prompt.clear();
        if (_draft != null || _quote != null) {
          _reset(message: '工具选段已撤回，已清除本机报价。已上传的内容无法撤回。');
        }
      } else if (acceptsExtension && selected.destination == 'market') {
        _prompt.text = selected.prompt;
        _notice = '已载入本次选段，尚未上传。请核对账户、设备和费用上限。';
      }
    } else if (_mode == _Mode.stream &&
        _selected != null &&
        !canDisplayPersonalRead(
          widget.otherIdentity,
          _selected!.userId,
          _selected!.ownerId,
        )) {
      _reset(message: accountConflict);
      _readPhase = 'identity';
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      if (_login != null && !_linked && !_busy) {
        _proof.clear();
        return;
      }
      setState(() {
        _reset();
        _endpoint = null;
      });
    } else if (_expanded && _endpoint == null) {
      _discover();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _reset();
    for (final c in [_proof, _pem, _prompt, _ceiling, _limit]) {
      c.dispose();
    }
    _focus.dispose();
    _expand.dispose();
    super.dispose();
  }

  bool _current(int epoch) => mounted && _expanded && epoch == _epoch;
  bool _compatible() =>
      _page != null &&
      canDisplayPersonalRead(
        widget.otherIdentity,
        _page!.userId,
        _page!.ownerId,
      );
  Future<void> _retire(
    String handle,
    JobLogin login,
    int epoch,
    _Mode mode,
  ) async {
    try {
      final disconnect = switch (mode) {
        _Mode.order => disconnectOrderLogin,
        _Mode.stream => disconnectStreamLogin,
        _Mode.answer => disconnectResultLogin,
        _Mode.cancellation => disconnectCancellationLogin,
      };
      await disconnect(handle: handle, pairingHandle: login.pairingHandle);
    } catch (_) {
      if (_current(epoch)) {
        setState(() => _notice = '${_notice ?? ""} 本机已断开，服务端撤销尚未确认。');
      }
    }
  }

  void _reset({String? oldHandle, String? message}) {
    _releaseFollow(oldHandle);
    _codex = false;
    _imported = null;
    _excerpt = null;
    _shortfall = false;
    ++_epoch;
    _expiry?.cancel();
    _countdown?.cancel();
    _refresh?.cancel();
    _notice = _sending || _pendingLookup != null
        ? '提交结果待核对。请重新登录同一账户，在本机订单中按原调用编号只读查询，不要重复下单。'
        : message;
    _pendingLookup = null;
    _lookupAttempts = 0;
    final login = _login;
    final mode = _mode;
    if (_cancelInFlight) {
      _notice = '取消结果尚未确认。请只读查询原订单，不要重复提交。';
    }
    _mode = _Mode.order;
    _cancelInFlight = false;
    _cancelSent = false;
    _cancellation = null;
    _visibilityDeadline?.cancel();
    _answer = null;
    _frame = null;
    _streamBinding = null;
    _commitPending = false;
    _recovering = null;
    _retryCount = 0;
    _streamReads = 0;
    _readPhase = 'idle';
    _readMs = 0;
    _visibilityDeadline = null;
    _attemptReset = false;
    _selected = null;
    _login = null;
    _linked = false;
    _manual = false;
    _busy = false;
    _sending = false;
    _pem.clear();
    _proof.clear();
    _prompt.clear();
    _ceiling.clear();
    _limit.text = '128';
    _sharingExpiry?.cancel();
    _sharing = null;
    _page = null;
    _budget = null;
    _after = null;
    _pages.clear();
    _models = [];
    _model = null;
    _region = null;
    _scope = 'friends';
    _requireNetwork = false;
    _recommend = false;
    _preference = 'balanced';
    _extraRegions.clear();
    _offers = const [];
    _choice = null;
    _draft = null;
    _quote = null;
    _receipt = null;
    if (login != null) {
      unawaited(_retire(oldHandle ?? widget.handle, login, _epoch, mode));
    }
  }

  void _expire(int seconds) {
    _expiry?.cancel();
    _expiry = Timer(Duration(seconds: seconds), () {
      if (mounted) {
        setState(
          () => _reset(
            message: _mode == _Mode.cancellation
                ? '取消授权已到期，请只读查询原订单。'
                : _selected == null
                ? '下单授权已到期，请重新登录。'
                : '回复授权已到期，已清除正文。',
          ),
        );
      }
    });
  }

  Future<void> _discover() async {
    final epoch = _epoch;
    try {
      final endpoint = await personalApiEndpoint(handle: widget.handle);
      if (_current(epoch)) setState(() => _endpoint = endpoint);
    } catch (_) {
      if (_current(epoch)) setState(() => _notice = '无法核对下单服务地址。');
    }
  }

  Future<void> _begin() async {
    if (_busy || _login != null || _endpoint == null) return;
    final epoch = ++_epoch;
    final handle = widget.handle;
    final origin = _endpoint!.origin;
    final mode = _mode;
    final purpose = switch (mode) {
      _Mode.order => 'text-order',
      _Mode.stream => 'text-stream',
      _Mode.answer => 'text-result',
      _Mode.cancellation => 'text-cancel',
    };
    final begin = switch (mode) {
      _Mode.order => beginOrderLogin,
      _Mode.stream => beginStreamLogin,
      _Mode.answer => beginResultLogin,
      _Mode.cancellation => beginCancellationLogin,
    };
    final pem = _pem.text.trim();
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final login = await begin(
        handle: handle,
        localCertificatePem: pem.isEmpty ? null : pem,
      );
      final prefix =
          '$origin/api/v1/auth/desktop-$purpose?grant=${login.pairingId}&verifier=';
      if (!_current(epoch) ||
          !RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ).hasMatch(login.pairingId) ||
          !login.loginUrl.startsWith(prefix) ||
          !RegExp(r'^[a-f0-9]{64}$')
              .hasMatch(login.loginUrl.substring(prefix.length))) {
        await _retire(handle, login, epoch, mode);
        throw StateError('Invalid login destination');
      }
      setState(() {
        _busy = false;
        _login = login;
        _pem.clear();
        _manual = true;
      });
      _expire(480);
      final opened = await const MethodChannel('orange_agent/platform')
          .invokeMethod<bool>('openPersonalJobLogin', login.loginUrl);
      if (_current(epoch) && opened == true) setState(() => _manual = false);
    } catch (_) {
      if (_current(epoch) && _login == null) {
        setState(
          () => _reset(
            message: switch (mode) {
              _Mode.cancellation => '无法开始取消授权，请核对服务和证书。',
              _Mode.stream => '无法开始预览授权，请核对服务和证书。',
              _Mode.answer => '无法开始回复授权，请核对服务和证书。',
              _Mode.order => '无法开始下单授权，请核对服务和证书。',
            },
          ),
        );
      }
    }
  }

  String _error(Object e) => switch (e is BridgeError ? e.code : '') {
    'CODEX_UNAVAILABLE' ||
    'CODEX_UNCONFIRMED' ||
    'ROUTE_BUSY' => '本机 Codex 未能准备请求，没有上传文本或提交订单。',
    'CHAT_LIMIT' => '请缩短本轮问题，Codex 共享推理最多 8192 字节。',
    'MCP_TRANSFER_CHANGED' => '工具选段已失效或已使用。请回到工具结果重新选择，已上传的内容无法撤回。',
    'ORDER_PRICING_PREFLIGHT' =>
      '设备询价暂不可用（503）。本次未上传文本，未冻结$creditLabel。请稍后重新核对设备。',
    'ORDER_PRICE_CHANGED_PREFLIGHT' =>
      '设备费率已变化（409）。本次未上传文本，未冻结$creditLabel。请重新选择设备。',
    'ORDER_BUDGET_PREFLIGHT' => '预算已关闭、已变化或不足最低预留。本次未上传文本。请刷新预算与模型后重新选择。',
    'ORDER_BUDGET_UNAVAILABLE_PREFLIGHT' => '无法核对当前预算，本次未上传文本。请刷新预算与模型。',
    'ORDER_PRICING_REVIEW' =>
      '报价服务暂不可用（503）。文本可能已上传，未提交订单，未冻结$creditLabel。请重新核对后再决定是否上传。',
    'ORDER_PRICE_CHANGED_REVIEW' =>
      '报价时费率已变化（409）。文本可能已上传，未提交订单，未冻结$creditLabel。请重新核对设备和费率。',
    'ORDER_REVIEW_UNCONFIRMED' =>
      '未收到可核对的报价。文本可能已上传，未提交订单，未冻结$creditLabel。不会自动重复上传。',
    'ORDER_TRIAL_EXPIRED' => '邀请、可用时段或积分额度已变化。请核对原任务和最新共享额度。',
    'ORDER_SUPPLY_CHANGED' => '设备名额、授权或共享额度已变化，本次未下单。请重新选择并确认报价。',
    'ORDER_OFFER_CHANGED' => '原报价已失效、费率改变或设备不可用。本次未上传，请重新选择。',
    'ORDER_NO_CAPACITY' => '所选地区没有符合上限的可用设备。请检查地区、额度和输出长度。',
    'ORDER_EXPIRED' => '报价已过期，未创建新订单。请重新询价。',
    'ORDER_FUNDING_CHANGED' => '冻结来源已变化，未创建订单。请重新询价并确认。',
    'ORDER_BALANCE' => '个人可用余额不足，未冻结额度。',
    'ORDER_BUDGET' => '预算剩余额度不足或已关闭。',
    'ORDER_PAUSED' => '此账户目前不能支出。',
    'ORDER_REJECTED' => '服务端拒绝本次提交，请核对原订单。',
    'ORDER_NOT_VISIBLE' => '暂未查到回执，仍可能在处理中。请稍后查询原编号，避免重复下单。',
    'ORDER_STORAGE_UNAVAILABLE' => '本地订单记录不可用，请核对磁盘空间和目录权限。',
    'TEXT_LOCAL_ONLY' => ModelNeed.privateNotice,
    'ORDER_INPUT_INVALID' => '请检查文本、模型版本和费用上限。',
    'ORDER_MODEL_UNAVAILABLE' => '所选模型当前不可用，请刷新。',
    'ORDER_RESPONSE_INVALID' => '无法核对返回的报价或任务，已停止本次操作。',
    _ => '无法确认服务响应，请检查连接后重试查询。',
  };
  bool _denied(Object e) =>
      e is BridgeError &&
      const {
        'ACCOUNT_KEY_INACTIVE',
        'ORDER_SESSION_CHANGED',
        'ACCOUNT_SCOPE_DENIED',
        'JOB_SESSION_CHANGED',
      }.contains(e.code);

  Future<void> _confirm() async {
    if (_busy || _login == null || _linked) return;
    final epoch = ++_epoch;
    final proof = _proof.text.trim();
    setState(() {
      _busy = true;
      _proof.clear();
      _notice = null;
    });
    try {
      final confirm = switch (_mode) {
        _Mode.order => confirmOrderLogin,
        _Mode.stream => confirmStreamLogin,
        _Mode.answer => confirmResultLogin,
        _Mode.cancellation => confirmCancellationLogin,
      };
      final seconds = await confirm(
        handle: widget.handle,
        pairingHandle: _ref,
        proof: proof,
      );
      if (!_current(epoch)) return;
      if (seconds <= 0 || seconds > 600) throw StateError('Invalid session');
      _linked = true;
      _expire(seconds);
      if (_mode == _Mode.stream) {
        _streamReads = 0;
        _retryCount = 0;
        _readMs = 0;
        await _observe(_selected!, epoch);
      } else if (_mode == _Mode.cancellation) {
        _busy = false;
        await _checkCancellation();
      } else if (_selected case final key?) {
        await _readAnswer(key, epoch);
      } else {
        await _load(resumeNewest: true);
      }
    } catch (_) {
      if (_current(epoch)) {
        setState(
          () => _reset(
            message: _mode == _Mode.stream
                ? '预览配对未确认，未读取正文。'
                : _mode == _Mode.cancellation
                ? '取消配对未确认，未发送取消请求。'
                : _selected == null
                ? '下单配对未确认，请重新登录。'
                : '回复配对未确认，未读取正文。',
          ),
        );
      }
    }
  }

  void _select(OrderReceipt receipt, _Mode mode) {
    if (_busy ||
        (mode == _Mode.answer && receipt.execution != 'succeeded') ||
        ((mode == _Mode.cancellation || mode == _Mode.stream) &&
            !_canCancel(receipt)) ||
        _receipt != receipt ||
        !_compatible()) {
      return;
    }
    final key = TextResultKey(
      userId: _page!.userId,
      ownerId: _page!.ownerId,
      invocationId: receipt.invocationId,
      jobId: receipt.jobId,
    );
    setState(() {
      _reset();
      _selected = key;
      _mode = mode;
    });
  }

  bool _canCancel(OrderReceipt r) =>
      r.settlement == 'pending' &&
      (r.execution == 'queued' || r.execution == 'running');

  Future<void> _checkCancellation({String? confirmation}) async {
    final key = _selected;
    if (_mode != _Mode.cancellation || key == null || !_linked || _busy) return;
    if (confirmation != null &&
        (_cancelSent ||
            confirmation != _cancellation?.confirmation ||
            !_canCancel(_cancellation!.receipt))) {
      return;
    }
    bool permitted() =>
        canDisplayPersonalRead(widget.otherIdentity, key.userId, key.ownerId);
    if (!permitted()) {
      setState(() => _reset(message: accountConflict));
      return;
    }
    _refresh?.cancel();
    final epoch = ++_epoch;
    final writing = confirmation != null;
    setState(() {
      _busy = true;
      _notice = null;
      _cancelInFlight = writing;
      _cancelSent |= writing;
      if (writing) _cancellation = null;
    });
    try {
      final value = writing
          ? await requestTextCancellation(
              handle: widget.handle,
              pairingHandle: _ref,
              confirmation: confirmation,
              confirmed: true,
            )
          : await reviewTextCancellation(
              handle: widget.handle,
              pairingHandle: _ref,
              key: key,
            );
      if (!_current(epoch)) return;
      if (!permitted() ||
          value.receipt.jobId != key.jobId ||
          value.receipt.invocationId != key.invocationId) {
        setState(() => _reset(message: accountConflict));
        return;
      }
      setState(() {
        _cancelInFlight = false;
        _busy = false;
        _cancellation = value;
      });
      final pending = value.receipt.settlement == 'pending';
      _refresh = Timer(
        Duration(
          seconds:
              pending &&
                  (_cancelSent || value.receipt.execution == 'cancelling')
              ? 3
              : 10,
        ),
        () {
          if (_current(epoch)) unawaited(_checkCancellation());
        },
      );
    } catch (e) {
      if (!_current(epoch)) return;
      final code = e is BridgeError ? e.code : '';
      _cancelInFlight = false;
      if (_denied(e) ||
          code == 'CANCEL_SESSION_CHANGED' ||
          code == 'CANCEL_UNKNOWN_ORDER' ||
          code == 'CANCEL_NOT_VISIBLE') {
        setState(
          () => _reset(
            message: writing ? '无法确认取消结果，请只读查询原订单。' : '当前授权或订单已不可用，请重新核对。',
          ),
        );
        return;
      }
      setState(() {
        _busy = false;
        _cancellation = null;
        _notice = switch (code) {
          'CANCEL_REVIEW_EXPIRED' => '确认已过期，未发送取消请求。请重新授权并核对原订单。',
          'CANCEL_STALE' => '任务状态已变化。请查询最新状态，如仍需取消，请重新授权。',
          'CANCEL_RESPONSE_INVALID' => '无法验证作业状态，已清空回执。请只读查询原订单。',
          _ =>
            _cancelSent ? '取消结果尚未确认。请只读核对原任务，不会自动重发。' : '无法读取任务状态，请检查连接后重新查询。',
        };
      });
      // A timeout can follow acceptance. One fresh GET is safe, never replay
      // the POST. Manual refresh and disconnect both cancel this timer.
      if (writing && code == 'CANCEL_UNCONFIRMED') {
        _refresh = Timer(const Duration(seconds: 3), () {
          if (_current(epoch)) unawaited(_checkCancellation());
        });
      }
    }
  }

  void _openDeliveredAnswer(CancellationReview review) {
    final key = _selected;
    if (key == null ||
        !_linked ||
        _busy ||
        _mode != _Mode.cancellation ||
        _cancellation != review ||
        review.receipt.execution != 'succeeded' ||
        review.receipt.jobId != key.jobId ||
        review.receipt.invocationId != key.invocationId) {
      return;
    }
    if (!canDisplayPersonalRead(
      widget.otherIdentity,
      key.userId,
      key.ownerId,
    )) {
      setState(() => _reset(message: accountConflict));
      return;
    }
    setState(() {
      _reset();
      _selected = key;
      _mode = _Mode.answer;
    });
  }

  Widget _cancelPanel() {
    final review = _cancellation;
    final receipt = review?.receipt;
    return _block('核对取消请求', [
      if (_cancelInFlight)
        const Text(
          '正在请求取消。确认设备清理和结算前，冻结额仍待核对。',
          key: ValueKey('order-cancel-sending'),
        )
      else if (_cancelSent && review == null)
        SelectableText('原调用编号 ${_selected!.invocationId} · 结算待核对'),
      if (review != null && receipt != null) ...[
        SelectableText('调用编号 ${receipt.invocationId} · 状态版本 ${review.version}'),
        OrderStatus(receipt),
        if (_canCancel(receipt) &&
            !_cancelSent &&
            review.confirmation != null) ...[
          const Text('确认后将请求停止此作业。若回复已交付，仍按实际用量结算。'),
          FilledButton.icon(
            key: const ValueKey('order-cancel-confirm'),
            onPressed: _busy
                ? null
                : () => _checkCancellation(confirmation: review.confirmation),
            icon: const Icon(Icons.stop_circle_outlined),
            label: const Text('确认取消此任务'),
          ),
        ] else if (_canCancel(receipt) && _cancelSent)
          const Text('作业仍在进行。如需再次请求取消，请重新授权并核对状态。')
        else if (receipt.execution == 'succeeded') ...[
          const Text('任务已完成，保留原回复和结算记录。'),
          OutlinedButton.icon(
            key: const ValueKey('order-cancel-to-answer'),
            icon: const Icon(Icons.article_outlined),
            onPressed: _busy ? null : () => _openDeliveredAnswer(review),
            label: const Text('断开取消授权，登录后查看原回复'),
          ),
        ],
      ],
      TextButton(
        key: const ValueKey('order-cancel-read'),
        onPressed: _busy ? null : () => _checkCancellation(),
        child: const Text('只读核对原任务'),
      ),
    ]);
  }

  void _leaveStream(
    TextResultKey key, {
    required String message,
    bool retry = false,
    String phase = 'closed',
  }) {
    setState(() {
      final last = (_streamReads, _readMs, _retryCount);
      _reset(message: message);
      _streamReads = last.$1;
      _readMs = last.$2;
      _retryCount = last.$3;
      _readPhase = phase;
      if (retry) {
        _selected = key;
        _mode = _Mode.stream;
      }
    });
  }

  void _armVisibility(TextResultKey key, int epoch, bool active) {
    _visibilityDeadline?.cancel();
    _visibilityDeadline = Timer(Duration(seconds: active ? 4 : 15), () {
      if (_current(epoch)) {
        _leaveStream(
          key,
          message: '未能及时核对任务状态，已清除内容。请重新配对原任务。',
          retry: true,
          phase: 'visibility-expired',
        );
      }
    });
  }

  static String? _recoverableRead(String code) => switch (code) {
    'STREAM_STATUS_BUSY' => 'status-busy',
    'STREAM_COMMIT_BUSY' => 'commit-busy',
    'STREAM_STATUS_TIMEOUT' => 'status-timeout',
    'STREAM_COMMIT_TIMEOUT' => 'commit-timeout',
    _ => null,
  };

  Future<void> _observe(TextResultKey key, int epoch) async {
    if (!_current(epoch) ||
        _mode != _Mode.stream ||
        _selected != key ||
        !_linked) {
      return;
    }
    bool permitted() =>
        canDisplayPersonalRead(widget.otherIdentity, key.userId, key.ownerId);
    if (!permitted()) {
      _leaveStream(key, message: accountConflict, phase: 'identity');
      return;
    }
    // A retry must never extend the last successful display's authority.
    if (_visibilityDeadline == null) _armVisibility(key, epoch, true);
    final elapsed = Stopwatch()..start();
    _streamReads++;
    _readPhase = _retryCount == 0 ? 'observing' : 'retrying';
    try {
      final fresh = await observePersonalText(
        handle: widget.handle,
        pairingHandle: _ref,
        key: key,
      );
      if (!_current(epoch)) return;
      _readMs = elapsed.elapsedMilliseconds;
      if (!permitted()) {
        _leaveStream(key, message: accountConflict, phase: 'identity');
        return;
      }
      final binding = (fresh.connectionGeneration, fresh.streamId);
      if (!InferenceStream.matches(
        key,
        fresh,
        binding: _streamBinding,
        commitPending: _commitPending,
        committed: _frame?.committed,
      )) {
        _leaveStream(key, message: '预览与原任务不一致，已清除内容。', phase: 'mismatch');
        return;
      }
      _streamBinding = binding;
      _readPhase = fresh.committed != null
          ? 'committed'
          : fresh.temporary != null
          ? 'preview'
          : 'status';
      if (_frame != fresh || _busy || _recovering != null) {
        setState(() {
          _busy = false;
          _retryCount = 0;
          _commitPending = fresh.committed != null;
          _recovering = null;
          _frame = fresh;
          _attemptReset |= fresh.attemptReset;
        });
      }
      final active =
          _canCancel(fresh.receipt) || fresh.receipt.execution == 'cancelling';
      _armVisibility(key, epoch, active);
      _refresh = Timer(
        active
            ? const Duration(milliseconds: 300)
            : const Duration(seconds: 10),
        () {
          if (_current(epoch)) unawaited(_observe(key, epoch));
        },
      );
    } catch (e) {
      if (!_current(epoch)) return;
      _readMs = elapsed.elapsedMilliseconds;
      if (!permitted()) {
        _leaveStream(key, message: accountConflict, phase: 'identity');
        return;
      }
      final code = e is BridgeError ? e.code : '';
      final issue = _recoverableRead(code);
      if (issue != null) {
        final isCommit = issue.startsWith('commit');
        final what = isCommit ? '最终回复' : '任务状态';
        final reason = issue.endsWith('timeout') ? '读取超时' : '服务暂时不可用';
        if (_retryCount < _backoff.length) {
          final delay = _backoff[_retryCount];
          setState(() {
            _busy = false;
            _frame = null;
            _commitPending |= isCommit;
            _readPhase = issue;
            _retryCount++;
            _recovering =
                '$what$reason，已收起内容。正在只读核对原任务（$_retryCount/${_backoff.length}），不会重复下单。';
          });
          _refresh = Timer(delay, () {
            if (_current(epoch)) unawaited(_observe(key, epoch));
          });
          return;
        }
        _leaveStream(
          key,
          retry: true,
          phase: '$issue-exhausted',
          message: '$what$reason，已停止自动核对。请重新配对原任务，不会重复下单。',
        );
        return;
      }
      final retry = const {
        'STREAM_UNAVAILABLE',
        'ACCOUNT_READ_UNCONFIRMED',
        'ACCOUNT_CONNECTION_FAILED',
      }.contains(code);
      final (phase, message) = switch (code) {
        'ACCOUNT_KEY_INACTIVE' => ('revoked', '预览授权或原始输入已失效，已清除内容。'),
        'RESULT_EXPIRED' => ('expired', '回复已删除或过期。'),
        'RESULT_NOT_VISIBLE' => ('hidden', '没有可见的原任务或回复。'),
        'STREAM_SESSION_CHANGED' => ('session', '预览连接已变化，已清除内容。'),
        _ when retry => ('disconnected', '连接中断，已清除预览。请重新配对原任务，不会重复下单。'),
        _ => ('invalid', '无法验证当前预览，已清除内容。'),
      };
      _leaveStream(key, retry: retry, message: message, phase: phase);
    }
  }

  Widget _streamPanel(TextResultKey key, LiveTextFrame frame) {
    final r = frame.receipt;
    return _block('实时进度', [
      OrderStatus(r),
      if (frame.attemptNumber != null)
        Text('第 ${frame.attemptNumber} 次执行 · 事件序号 ${frame.eventSeq}'),
      if (_attemptReset) const Text('已切换执行尝试，上一轮的临时内容已清除。'),
      if (frame.committed case final answer?) ...[
        const Text('已提交的回复'),
        SelectableText(
          answer.text.isEmpty ? '（空回复）' : answer.text,
          key: const ValueKey('stream-committed'),
        ),
        SelectableText('提交编号 ${answer.commitId}'),
      ] else if (frame.temporary case final prefix?) ...[
        Text('生成中 · 临时内容可能撤回 · 片段 ${frame.previewSeq}'),
        SelectableText(prefix, key: const ValueKey('stream-temporary')),
      ] else if (_canCancel(r))
        const Text('等待实时内容。设备未提供预览时，完成后会显示已提交的回复。')
      else if (r.execution != 'cancelling')
        const Text('没有已提交的回复。临时预览不会作为交付。'),
      TextButton(
        key: const ValueKey('stream-reconnect'),
        onPressed: () {
          if (_selected != key || !_linked) return;
          _leaveStream(key, message: '已断开预览。请重新配对以读取原作业的当前进度。', retry: true);
        },
        child: const Text('重新连接原任务'),
      ),
      if (_canCancel(r))
        TextButton(
          key: const ValueKey('stream-to-cancel'),
          onPressed: () {
            if (_selected != key || _frame != frame || !_linked) return;
            if (!canDisplayPersonalRead(
              widget.otherIdentity,
              key.userId,
              key.ownerId,
            )) {
              _leaveStream(key, message: accountConflict);
              return;
            }
            setState(() {
              _reset();
              _selected = key;
              _mode = _Mode.cancellation;
            });
          },
          child: const Text('关闭预览并核对取消权限'),
        ),
    ]);
  }

  Future<void> _readAnswer(TextResultKey key, int epoch) async {
    if (!_current(epoch) || !_linked || _selected != key) return;
    bool permitted() =>
        canDisplayPersonalRead(widget.otherIdentity, key.userId, key.ownerId);
    if (!permitted()) {
      setState(() => _reset(message: accountConflict));
      return;
    }
    try {
      final fresh = await readTextAnswer(
        handle: widget.handle,
        pairingHandle: _ref,
        key: key,
      );
      if (!_current(epoch)) return;
      if (!permitted()) {
        setState(() => _reset(message: accountConflict));
        return;
      }
      if (_answer != null && _answer != fresh) {
        setState(() => _reset(message: '同一作业的回复发生变化，已停止显示。'));
        return;
      }
      setState(() {
        _busy = false;
        _answer = fresh;
      });
      _visibilityDeadline?.cancel();
      _visibilityDeadline = Timer(const Duration(seconds: 15), () {
        if (_current(epoch)) {
          setState(() => _reset(message: '未能及时核对访问权限，已清除正文。'));
        }
      });
      _refresh = Timer(
        const Duration(seconds: 10),
        () => _readAnswer(key, epoch),
      );
    } catch (e) {
      if (!_current(epoch)) return;
      final message = switch (e is BridgeError ? e.code : '') {
        'ACCOUNT_KEY_INACTIVE' => '授权或原始输入已失效，已清除正文。',
        'RESULT_NOT_VISIBLE' => '没有可见的回复，请只读查询原订单状态。',
        'RESULT_EXPIRED' => '回复已过期或删除，无法恢复。',
        'RESULT_UNKNOWN_ORDER' => '未找到与本机账户和服务匹配的订单。',
        'RESULT_INVALID' => '无法验证回复内容，已停止显示。',
        _ => '无法核对回复，已清除正文。请检查连接。',
      };
      setState(() => _reset(message: message));
    }
  }

  Future<void> _load({
    bool resumeNewest = false,
    String? after,
    bool previous = false,
    bool next = false,
    String? message,
  }) async {
    if (!_linked || _selected != null) return;
    final epoch = ++_epoch;
    final old = _after;
    var loaded = false;
    setState(() {
      _busy = true;
      _notice = message;
      _offers = const [];
      _choice = null;
      _draft = null;
      _quote = null;
      _countdown?.cancel();
    });
    try {
      final page = await readOrderContext(
        handle: widget.handle,
        pairingHandle: _ref,
        after: after,
      );
      if (!_current(epoch)) return;
      if (!canDisplayPersonalRead(
            widget.otherIdentity,
            page.userId,
            page.ownerId,
          ) ||
          (_follow != null &&
              (_follow!.key.userId != page.userId ||
                  _follow!.key.ownerId != page.ownerId)) ||
          (_page != null &&
              visibleIdentity !=
                  (userId: page.userId, ownerId: page.ownerId))) {
        setState(() => _reset(message: accountConflict));
        return;
      }
      setState(() {
        _sharing = null;
        _page = page;
        // Only the newest unbound bookmark from this authenticated account
        // may be resumed automatically. Other history stays user-selected.
        if (resumeNewest &&
            !widget.extensionOnly &&
            page.recent.isNotEmpty &&
            page.recent.first.jobId == null) {
          _pendingLookup = page.recent.first.invocationId;
          _lookupAttempts = 0;
          _notice = '发现上次未确认的订单，正在只读核对。请不要重复下单。';
        }
        _after = after;
        if (previous) _pages.removeLast();
        if (next) _pages.add(old);
        if (!previous && !next && after == null) _pages.clear();
        _budget = page.budgets.length == 1 ? page.budgets.first : null;
        _models = [];
        _model = null;
      });
      loaded = true;
      final models = await listOrderModelsV2(
        handle: widget.handle,
        pairingHandle: _ref,
      );
      if (!_current(epoch)) return;
      setState(() {
        _models = _requireNetwork
            ? models.where((m) => m.networkEnabled == true).toList()
            : models;
        _model = _models.length == 1 ? _models.first : null;
        _busy = false;
      });
    } catch (e) {
      if (!_current(epoch)) return;
      setState(() {
        if (_denied(e) || !loaded) {
          _reset(message: '个人下单授权或预算查询失败，请重新登录。');
        } else {
          _busy = false;
          _notice =
              message ??
              switch (e is BridgeError ? e.code : '') {
                'ORDER_PRICING_PREFLIGHT' => '模型报价暂不可用（503）。仍可查询原订单。',
                'ORDER_PRICE_CHANGED_PREFLIGHT' => '模型费率已变化（409）。仍可查询原订单。',
                _ => '当前无法获取模型，仍可查询原订单。',
              };
        }
      });
    }
    if (_current(epoch)) _poll();
  }

  void _poll() {
    _refresh?.cancel();
    final pending = _pendingLookup;
    final canResume =
        pending != null &&
        _lookupAttempts < _maxLookups &&
        _receipt == null &&
        _draft == null &&
        !widget.extensionOnly;
    final delay = canResume
        ? Duration(seconds: 3 << _lookupAttempts)
        : const Duration(seconds: 10);
    _refresh = Timer(delay, () async {
      if (!_linked || !mounted || _selected != null) return;
      if (_busy) {
        _poll();
        return;
      }
      final epoch = _epoch;
      try {
        final page = await readOrderContext(
          handle: widget.handle,
          pairingHandle: _ref,
          after: _after,
        );
        if (!_current(epoch)) return;
        if (visibleIdentity != (userId: page.userId, ownerId: page.ownerId) ||
            !_compatible()) {
          setState(() => _reset(message: accountConflict));
          return;
        }
        if (_draft case final draft?) {
          final fresh = page.budgets
              .where((b) => b.id == draft.budgetId)
              .firstOrNull;
          final quote = _quote;
          if (fresh == null ||
              (quote != null &&
                  BigInt.parse(fresh.remaining) <
                      BigInt.parse(quote.maximum))) {
            _page = page;
            _budget = fresh;
            await _edit(
              quote == null
                  ? '当前预算已不可用，已关闭选单。未上传文本。'
                  : '预算已变化，已放弃报价，未提交订单。询价时上传的文本不会自动删除。',
            );
            return;
          }
          if (_budget != fresh) {
            setState(() {
              _page = page;
              _budget = fresh;
              if (quote == null && _choice != null && !_fits(draft, _choice!)) {
                _choice = null;
                _notice = '预算变化后原报价不满足最低预留，已取消选择。请重新核对。';
              }
            });
          }
        }
        if (canResume &&
            pending == _pendingLookup &&
            _receipt == null &&
            _draft == null &&
            !_busy) {
          _lookupAttempts++;
          await _recover(pending, automatic: true);
          return;
        }
        final prior = _receipt;
        if (prior != null && prior.settlement == 'pending' && _draft == null) {
          final next = await recoverTextOrder(
            handle: widget.handle,
            pairingHandle: _ref,
            invocationId: prior.invocationId,
          );
          if (!_current(epoch)) return;
          if (!_compatible() ||
              next.jobId != prior.jobId ||
              next.invocationId != prior.invocationId) {
            setState(() => _reset(message: accountConflict));
            return;
          }
          setState(() => _receipt = next);
        }
      } catch (_) {
        if (_current(epoch)) {
          setState(() => _reset(message: '无法重新确认个人下单权限，已清空会话。'));
        }
        return;
      }
      if (_current(epoch)) _poll();
    });
  }

  Future<void> _preview() async {
    if (_busy || _draft != null || !_draftIsCurrent()) return;
    if (widget.extensionOnly &&
        (widget.extensionInput?.destination != 'market' ||
            _prompt.text != widget.extensionInput?.prompt)) {
      return;
    }
    if (!_compatible()) {
      setState(() => _reset(message: accountConflict));
      return;
    }
    final limit = int.tryParse(_limit.text);
    final ceiling = ledgerInput(_ceiling.text);
    if (_budget == null ||
        _model == null ||
        (_requireNetwork && _model?.networkEnabled != true) ||
        _region == null ||
        limit == null ||
        limit < 1 ||
        limit > 4096 ||
        limit >= _model!.contextTokens ||
        ceiling == null ||
        _prompt.text.trim().isEmpty ||
        utf8.encode(_prompt.text).length > 65536) {
      setState(
        () => _notice =
            '请选好预算、模型和地区。文本不可为空且最多 64 KiB，输出上限为 1 至 4096 个 token，费用上限为${usdSandbox ? '非负美元金额，最多六位小数' : '非负整数'}。',
      );
      return;
    }
    final epoch = ++_epoch;
    _countdown?.cancel();
    _refresh?.cancel();
    setState(() {
      _busy = true;
      _offers = const [];
      _choice = null;
      _receipt = null;
      _notice = null;
      _shortfall = false;
    });
    String prompt;
    try {
      prompt = await _payload(_prompt.text);
    } catch (_) {
      if (_current(epoch)) {
        setState(() => _reset(message: '无法核对上轮回复或权限，未发起选单。'));
      }
      return;
    }
    if (!_current(epoch) || !_draftIsCurrent()) return;
    if (ModelNeed.requiresLocal(_prompt.text) ||
        ModelNeed.requiresLocal(prompt)) {
      setState(() {
        _busy = false;
        _notice = ModelNeed.privateNotice;
      });
      return;
    }
    if (utf8.encode(prompt).length > (_codex ? 8192 : 65536)) {
      setState(() {
        _busy = false;
        _notice = '引用与问题合计过长。请缩短问题或放弃引用。';
      });
      return;
    }
    setState(() {
      _draft = OrderDraft(
        networkScope: _model!.networkEnabled == true ? _scope : null,
        additionalRegions: _model!.networkEnabled == true
            ? _extraRegions.toList(growable: false)
            : null,
        preference: _model!.networkEnabled == true && _recommend
            ? _preference
            : null,
        extensionTransfer: widget.extensionInput?.transferId,
        userId: _page!.userId,
        ownerId: _page!.ownerId,
        budgetId: _budget!.id,
        modelVersion: _model!.modelVersion,
        modelSha256: _model!.modelSha256,
        region: _region!,
        prompt: prompt,
        outputLimit: limit,
        ceiling: ceiling,
        consentToUpload: false,
      );
    });
    final draft = _draft!;
    _watchFollow(draft);
    try {
      final offers = await SharedSearch(
        draft,
        _ref,
        codex: _codex,
      ).run(widget.handle);
      if (!_current(epoch)) return;
      if (!_compatible() ||
          offers.isEmpty ||
          offers.any(
            (o) =>
                !withinScope(o, draft.networkScope) ||
                o.modelVersion != draft.modelVersion ||
                (o.region != draft.region &&
                    !(draft.additionalRegions?.contains(o.region) ?? false)),
          ) ||
          offers.map((o) => o.selectionId).toSet().length != offers.length ||
          offers
                  .map(
                    (o) =>
                        draft.networkScope == null ? o.priceVersion : o.nodeId,
                  )
                  .toSet()
                  .length !=
              offers.length) {
        setState(() => _reset(message: '无法核实设备与报价，请重新登录。'));
        return;
      }
      setState(() {
        _busy = false;
        _offers = offers;
        final suggested =
            offers.length == 1 || (draft.networkScope != null && _recommend);
        _choice = suggested && _fits(draft, offers.first) ? offers.first : null;
        if (!offers.any((o) => _fits(draft, o))) {
          _notice = '按当前预算，所有报价均超过可用额度。请降低输出上限或返回编辑并刷新预算。';
        } else if (suggested && _choice == null) {
          _notice = '推荐报价不满足最低预留，请手动选择其他报价。';
        }
      });
      _countdown = Timer(
        Duration(seconds: draft.networkScope == null ? 60 : 29),
        () {
          if (_current(epoch) && _quote == null && !_busy) {
            unawaited(_edit('设备列表已过期，请重新查询。'));
          }
        },
      );
      _poll();
    } catch (e) {
      if (!_current(epoch)) return;
      if (_denied(e)) {
        setState(() => _reset(message: '下单授权已失效。'));
        return;
      }
      await _edit(_error(e));
    }
  }

  bool _fits(OrderDraft draft, OrderOffer offer) {
    final budget = _budget;
    return budget != null &&
        budget.id == draft.budgetId &&
        fitsMinimumHold(offer, draft, BigInt.parse(budget.remaining));
  }

  Future<void> _reduceOutput(
    OrderDraft draft,
    OrderOffer offer,
    int output,
  ) async {
    if (_busy ||
        _draft != draft ||
        _quote != null ||
        !_offers.contains(offer) ||
        output < 1 ||
        output >= draft.outputLimit ||
        !_draftIsCurrent()) {
      return;
    }
    _limit.text = output.toString();
    await _edit('输出上限已降至 $output tokens，原选单已取消。未上传文本，费用上限未变。请重新核对报价。');
  }

  Future<void> _review() async {
    final draft = _draft;
    final chosen = _choice;
    if (draft == null ||
        _busy ||
        _quote != null ||
        chosen == null ||
        !_offers.contains(chosen) ||
        !_fits(draft, chosen) ||
        !_draftIsCurrent()) {
      return;
    }
    _countdown?.cancel();
    if (!_compatible()) {
      setState(() => _reset(message: accountConflict));
      return;
    }
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      if (!await _recheck(epoch, draft) ||
          !_current(epoch) ||
          !_draftIsCurrent()) {
        return;
      }
      final quote = await prepareScopedTextOrder(
        handle: widget.handle,
        pairingHandle: _ref,
        draft: OrderDraft(
          networkScope: draft.networkScope,
          additionalRegions: draft.additionalRegions,
          preference: draft.preference,
          extensionTransfer: draft.extensionTransfer,
          selectionId: chosen.selectionId,
          userId: draft.userId,
          ownerId: draft.ownerId,
          budgetId: draft.budgetId,
          modelVersion: draft.modelVersion,
          modelSha256: draft.modelSha256,
          region: draft.region,
          prompt: draft.prompt,
          outputLimit: draft.outputLimit,
          ceiling: draft.ceiling,
          consentToUpload: true,
        ),
      );
      if (!_current(epoch) || !_draftIsCurrent()) return;
      if (!_compatible() ||
          quote.userId != draft.userId ||
          quote.ownerId != draft.ownerId ||
          quote.invocationId == _follow?.key.invocationId ||
          quote.budgetId != draft.budgetId ||
          quote.modelVersion != draft.modelVersion ||
          quote.region != chosen.region ||
          quote.priceVersion != chosen.priceVersion ||
          quote.nodeId != chosen.nodeId ||
          quote.inputPrice != chosen.inputPrice ||
          quote.outputPrice != chosen.outputPrice ||
          quote.outputLimit != draft.outputLimit.toString() ||
          quote.remainingSeconds <= 0 ||
          quote.remainingSeconds > 60 ||
          quoteBreakdown(quote) == null ||
          BigInt.parse(quote.maximum) > BigInt.parse(draft.ceiling) ||
          BigInt.parse(quote.gift) +
                  BigInt.parse(quote.earned) +
                  BigInt.parse(quote.purchased) !=
              BigInt.parse(quote.maximum)) {
        setState(() => _reset(message: '报价与上传内容或账户不符，已断开。'));
        return;
      }
      setState(() {
        _quote = quote;
        _seconds = quote.remainingSeconds;
        _busy = false;
      });
      final started = Stopwatch()..start();
      _countdown = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!_current(epoch)) {
          timer.cancel();
          return;
        }
        final elapsed = started.elapsed.inSeconds > timer.tick
            ? started.elapsed.inSeconds
            : timer.tick;
        if (elapsed >= quote.remainingSeconds) {
          _edit('报价已过期，请重新询价。');
          return;
        }
        setState(() => _seconds = quote.remainingSeconds - elapsed);
      });
    } catch (e) {
      if (!_current(epoch)) return;
      if (_denied(e)) {
        setState(() => _reset(message: '下单授权已失效。'));
        return;
      }
      _shortfall = e is BridgeError && e.code == "ORDER_BALANCE";
      await _edit(
        _error(e),
        e is! BridgeError ||
            !const {
              'ORDER_OFFER_CHANGED',
              'ORDER_PRICING_PREFLIGHT',
              'ORDER_PRICE_CHANGED_PREFLIGHT',
              'ORDER_BUDGET_PREFLIGHT',
              'ORDER_BUDGET_UNAVAILABLE_PREFLIGHT',
            }.contains(e.code),
      );
    }
    if (_current(epoch)) _poll();
  }

  Future<void> _edit([String? notice, bool uncertainUpload = false]) async {
    final epoch = ++_epoch;
    _countdown?.cancel();
    final discard = _draft != null || _quote != null;
    if (widget.extensionOnly && (_quote != null || uncertainUpload)) {
      _prompt.clear();
      notice ??= '已放弃报价。再次询价请重新预览选段。';
    }
    setState(() {
      _busy = discard;
      _quote = null;
      _offers = const [];
      _choice = null;
      _draft = null;
      _notice = notice;
    });
    if (discard) {
      try {
        await discardTextQuote(handle: widget.handle, pairingHandle: _ref);
        if (!_current(epoch)) return;
        setState(() => _busy = false);
      } catch (_) {
        if (_current(epoch)) {
          setState(() => _reset(message: '无法清除报价，已断开。'));
        }
        return;
      }
    }
    _poll();
  }

  Future<void> _submit() async {
    final quote = _quote;
    if (_busy || quote == null || _seconds <= 0 || !_draftIsCurrent()) return;
    if (!_compatible()) {
      setState(() => _reset(message: accountConflict));
      return;
    }
    final draft = _draft;
    if (draft == null) return;
    final epoch = ++_epoch;
    setState(() => _busy = true);
    if ((_hasSource && !await _recheck(epoch, draft)) ||
        !_current(epoch) ||
        !_draftIsCurrent()) {
      return;
    }
    if (_seconds <= 0 || quote != _quote || !_compatible()) {
      setState(() => _reset(message: '报价或授权已变化，未提交。'));
      return;
    }
    _releaseFollow();
    _countdown?.cancel();
    setState(() {
      _imported = null;
      _excerpt = null;
      _sending = true;
      _busy = true;
      _offers = const [];
      _choice = null;
      _draft = null;
      _quote = null;
      _prompt.clear();
      _receipt = null;
      _notice = null;
    });
    String? message;
    try {
      final receipt = await submitTextOrder(
        handle: widget.handle,
        pairingHandle: _ref,
        confirmation: quote.confirmation,
        consentToHold: true,
      );
      if (!_current(epoch)) return;
      if (receipt.invocationId != quote.invocationId || !_compatible()) {
        setState(() => _reset(message: accountConflict));
        return;
      }
      _receipt = receipt;
    } catch (e) {
      if (!_current(epoch)) return;
      if (_denied(e)) {
        setState(() => _reset());
        return;
      }
      final refused =
          e is BridgeError &&
          const {
            'ORDER_REJECTED',
            'ORDER_SUPPLY_CHANGED',
            'ORDER_EXPIRED',
            'ORDER_FUNDING_CHANGED',
            'MCP_TRANSFER_CHANGED',
            'ORDER_PAUSED',
            'ORDER_BUDGET',
            'ORDER_BALANCE',
            'ORDER_INPUT_INVALID',
          }.contains(e.code);
      if (!refused) {
        _pendingLookup = quote.invocationId;
        _lookupAttempts = 0;
      }
      _shortfall = e is BridgeError && e.code == "ORDER_BALANCE";
      message = refused
          ? _error(e)
          : '提交结果待核对。请只读查询原编号 ${quote.invocationId}，不要重复下单。';
    }
    _sending = false;
    await _load(after: _after, message: message);
  }

  Future<OrderHistoryPage?> _browse(
    String query,
    bool unconfirmed,
    String? before,
  ) async {
    if (_busy || !_linked || _draft != null || _mode != _Mode.order) {
      return null;
    }
    if (!_compatible()) {
      setState(() => _reset(message: accountConflict));
      return null;
    }
    final n = ++_epoch;
    _refresh?.cancel();
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final page = await browseOrderHistory(
        handle: widget.handle,
        pairingHandle: _ref,
        query: query,
        unconfirmed: unconfirmed,
        before: before,
      );
      if (!_current(n)) return null;
      if (!_compatible()) {
        setState(() => _reset(message: accountConflict));
        return null;
      }
      return page;
    } catch (e) {
      if (_current(n)) {
        setState(
          () => _reset(message: _denied(e) ? '下单授权已失效。' : '无法重新确认个人订单，已清空会话。'),
        );
      }
      return null;
    } finally {
      if (_current(n)) {
        setState(() => _busy = false);
        _poll();
      }
    }
  }

  Future<void> _recover(
    String invocation, {
    String? expectedJob,
    bool automatic = false,
  }) async {
    if (_busy) return;
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _notice = null;
      _receipt = null;
    });
    try {
      final job = await recoverTextOrder(
        handle: widget.handle,
        pairingHandle: _ref,
        invocationId: invocation,
      );
      if (!_current(epoch)) return;
      if (!_compatible() ||
          job.invocationId != invocation ||
          (expectedJob != null && job.jobId != expectedJob)) {
        setState(() => _reset(message: accountConflict));
        return;
      }
      _receipt = job;
      if (_pendingLookup == invocation) {
        _pendingLookup = null;
        _lookupAttempts = 0;
        if (automatic) _notice = '已通过原调用编号找回订单，未重复提交。';
      }
    } catch (e) {
      if (!_current(epoch)) return;
      if (_denied(e)) {
        setState(() => _reset(message: '下单授权已失效。'));
        return;
      }
      if (automatic && _pendingLookup == invocation) {
        _notice = _lookupAttempts < _maxLookups
            ? '尚未收到原订单回执，将再次只读核对。请不要重复下单。'
            : '仍未确认原订单，已停止自动查询。请手动核对，不要重复下单。';
      } else {
        _notice = _error(e);
      }
    }
    setState(() => _busy = false);
    _poll();
  }

  static const _regions = {'us': '美国', 'jp': '日本', 'cn': '中国内地', 'hk': '中国香港'};
  Widget _block(String title, List<Widget> contents, {bool emphasis = false}) =>
      Container(
        width: double.infinity,
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: emphasis
              ? Theme.of(context).colorScheme.primaryContainer
                    .withValues(alpha: .35)
              : Theme.of(context).colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            ...contents,
          ],
        ),
      );
  Widget _pick<T extends Object>(
    String id,
    String title,
    T? value,
    Map<T, String> choices,
    ValueChanged<T?> set,
  ) => DropdownButtonFormField<T>(
    key: ValueKey((id, value)),
    initialValue: value,
    isExpanded: true,
    decoration: InputDecoration(labelText: title),
    items: [
      for (final option in choices.entries)
        DropdownMenuItem(
          value: option.key,
          child: Text(option.value, overflow: TextOverflow.ellipsis),
        ),
    ],
    onChanged: _busy ? null : (v) => setState(() => set(v)),
  );
  Widget _amount(String key, String label, TextEditingController controller) =>
      TextField(
        key: ValueKey(key),
        enabled: !_busy,
        controller: controller,
        keyboardType: TextInputType.numberWithOptions(
          decimal: usdSandbox && controller == _ceiling,
        ),
        inputFormatters: [
          if (!usdSandbox || controller != _ceiling)
            FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(20),
        ],
        decoration: InputDecoration(labelText: label),
      );
  Future<void> _readSharing() async {
    if (_busy || !_linked || !_compatible() || _mode != _Mode.order) return;
    final epoch = ++_epoch;
    _sharingExpiry?.cancel();
    setState(() {
      _busy = true;
      _sharing = null;
      _notice = null;
    });
    try {
      final info = await readSharingStatusV2(
        handle: widget.handle,
        pairingHandle: _ref,
      );
      if (!_current(epoch)) return;
      if (!_compatible() ||
          visibleIdentity != (userId: info.userId, ownerId: info.ownerId)) {
        setState(() => _reset(message: accountConflict));
        return;
      }
      setState(() => _sharing = info);
      _sharingExpiry = Timer(const Duration(seconds: 45), () {
        if (mounted && identical(_sharing, info)) {
          setState(() => _sharing = null);
        }
      });
    } catch (e) {
      if (!_current(epoch)) return;
      setState(() {
        if (_denied(e)) {
          _reset(message: '个人授权已失效，请重新登录。');
        } else {
          _notice = '无法核对共享额度，请检查原服务。未发送文本或创建订单。';
        }
      });
    } finally {
      if (_current(epoch)) {
        setState(() => _busy = false);
        _poll();
      }
    }
  }

  Widget _sharingDetails(SharingStatus info) => _block('个人共享额度', [
    Text(switch (info.mode) {
      'paused' => '试点已暂停，无法发起新任务。',
      'expired' => '本期试点已结束。',
      'market' => '开发市场 · 好友授权和公开挂牌分别计额。可用$testBalanceLabel以本次报价为准。',
      'invited' => '当前仅有好友授权。额度快照不代表设备在线。',
      _ => '当前服务未启用受邀试点。',
    }),
    if (info.routes.isEmpty && {'invited', 'market'}.contains(info.mode))
      const Text('当前未查到可用的邀请或挂牌。'),
    if ({'market', 'invited'}.contains(info.mode))
      Text(
        info.sandboxFunds
            ? '付费任务可使用赠送、已确认收益和购买的$testBalanceLabel。'
            : '付费任务仅使用赠送的$testBalanceLabel。',
      ),
    for (final item in info.routes)
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${item.source == 'friend_grant' ? '好友授权' : '公共算力'} · ${_regions[item.region] ?? item.region} · ${item.eligible ? "额度可用" : "不可用"}',
            ),
            SelectableText(
              '提供者 ${item.providerAlias.substring(0, 10)}\n'
              '剩余 ${item.jobsLeft} 次 · ${item.free ? '免费' : '可用 ${ledgerAmount(item.amountLeft)}'}'
              '${!item.free && item.source == "friend_grant" ? '\n冻结 ${ledgerValue(item.held)} · 已用 ${ledgerValue(item.spent)}' : ''}'
              '\n截止 ${DateTime.fromMillisecondsSinceEpoch(int.parse(item.endsUnix) * 1000).toLocal()}',
            ),
          ],
        ),
      ),
  ]);

  Future<void> _firstBudget(OrderContext page) async {
    if (_busy || !_linked || !_compatible() || widget.extensionOnly) return;
    final epoch = _epoch;
    final form = GlobalKey<FormState>();
    String limit = '';
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('设置首个个人预算'),
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                usdSandbox
                    ? '预算是累计消费上限，不能超过赠送、可用收益和购买额度之和。创建预算不会扣费或发送文本。'
                    : '预算是累计消费上限，不会立即扣费或发送文本。上限不能超过已入账的测试充值和可用收益之和。',
              ),
              TextFormField(
                autofocus: true,
                keyboardType: TextInputType.numberWithOptions(
                  decimal: usdSandbox,
                ),
                inputFormatters: [
                  if (!usdSandbox) FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(20),
                ],
                decoration: InputDecoration(
                  labelText: usdSandbox ? '消费上限（USD）' : '消费上限（微积分）',
                ),
                validator: (value) {
                  final units = ledgerInput(value ?? '');
                  if (units != null && units != '0') return null;
                  return usdSandbox ? '请输入正数，最多六位小数' : '请输入正整数';
                },
                onSaved: (value) => limit = ledgerInput(value!)!,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                form.currentState!.save();
                Navigator.pop(dialog, true);
              }
            },
            child: const Text('确认创建'),
          ),
        ],
      ),
    );
    if (approved != true ||
        !_current(epoch) ||
        !_linked ||
        !_compatible() ||
        _busy ||
        _page != page) {
      return;
    }
    setState(() {
      _busy = true;
      _notice = null;
      _shortfall = false;
    });
    try {
      await createFirstOrderBudget(
        handle: widget.handle,
        pairingHandle: _ref,
        userId: page.userId,
        ownerId: page.ownerId,
        limit: limit,
        confirmed: true,
      );
      if (_current(epoch)) await _load(message: '已创建个人预算。请选择算力并核对报价。');
    } catch (e) {
      if (!_current(epoch)) return;
      setState(() {
        _busy = false;
        _shortfall = e is BridgeError && e.code == 'ORDER_BALANCE';
        _notice = _shortfall
            ? '可用$testBalanceLabel不足或沙盒未开放。请核对余额和预算上限。'
            : '未确认创建结果，请先刷新预算。已有预算（含已关闭的预算）无法通过此入口重建。';
      });
    }
  }

  Widget _compose(OrderContext page) => _block('新建文本任务', [
    if (page.budgets.isEmpty) ...[
      if (!widget.extensionOnly &&
          _pages.isEmpty &&
          page.nextCursor == null) ...[
        Text('首次购买算力需要个人预算。已有$testBalanceLabel或可用收益时，可以直接设置消费上限。'),
        Wrap(
          spacing: 8,
          children: [
            if (widget.onCheckout != null && !_shortfall)
              TextButton(
                onPressed: _busy || !_compatible() ? null : widget.onCheckout,
                child: const Text('购买测试额度'),
              ),
            OutlinedButton(
              onPressed: _busy ? null : () => _firstBudget(page),
              child: const Text('设置首个个人预算'),
            ),
          ],
        ),
      ] else
        const Text('本页没有可用的个人预算，请核对预算状态或查看其他页。'),
    ],
    if (page.budgets.isNotEmpty)
      _pick<OrderBudget>('budget', '使用的个人预算', _budget, {
        for (final b in page.budgets)
          b: '${b.label} · 剩余 ${ledgerAmount(b.remaining)}',
      }, (b) => _budget = b),
    if (_budget != null) SelectableText('预算编号 ${_budget!.id}'),
    if (page.nextCursor != null || _pages.isNotEmpty)
      Wrap(
        children: [
          if (_pages.isNotEmpty)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => _load(after: _pages.last, previous: true),
              child: const Text('上一页预算'),
            ),
          if (page.nextCursor != null)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => _load(after: page.nextCursor, next: true),
              child: const Text('下一页预算'),
            ),
        ],
      ),
    if (_models.isEmpty && !_busy) const Text('暂无可用的已审核模型，无法发起询价。'),
    if (_models.isNotEmpty)
      _pick<OrderModel>(
        'model',
        '模型版本',
        _model,
        {
          for (final m in _models)
            m: '${_marketModelName(m.modelVersion, m.modelSha256)} · ${m.repository}',
        },
        (m) {
          _model = m;
          _codex = false;
        },
      ),
    if (_model?.networkEnabled == true) ...[
      _pick<String>(
        'network-scope',
        '允许的算力来源',
        _scope,
        const {'friends': '仅好友授权', 'public': '仅公共算力', 'both': '好友授权与公共算力'},
        (v) {
          if (v != null) {
            _scope = v;
            _codex = false;
          }
        },
      ),
      Material(
        type: MaterialType.transparency,
        child: SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('自动选中推荐报价'),
          subtitle: const Text('只比较已允许的来源和地区。上传和消费仍需分别确认。'),
          value: _recommend,
          onChanged: _busy ? null : (v) => setState(() => _recommend = v),
        ),
      ),
      if (_recommend)
        _pick<String>(
          'priority',
          '推荐偏好',
          _preference,
          const {
            'balanced': '均衡 · 好友优先',
            'speed': '速度优先 · 按近期交付耗时',
            'cost': '成本优先 · 按最低预留额',
          },
          (v) {
            if (v != null) _preference = v;
          },
        ),
    ],
    _pick<String>('region', '推理设备地区', _region, _regions, (v) {
      _region = v;
      _extraRegions.clear();
    }),
    if (_model?.networkEnabled == true && _region != null)
      Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const Text('也允许在以下地区处理'),
          for (final entry in _regions.entries)
            if (entry.key != _region)
              FilterChip(
                key: ValueKey('order-region-${entry.key}'),
                label: Text(entry.value),
                selected: _extraRegions.contains(entry.key),
                onSelected: _busy
                    ? null
                    : (value) => setState(() {
                        if (value) {
                          _extraRegions.add(entry.key);
                        } else {
                          _extraRegions.remove(entry.key);
                        }
                      }),
              ),
        ],
      ),
    Wrap(
      spacing: 16,
      runSpacing: 8,
      children: [
        SizedBox(
          width: 204,
          child: _amount('order-limit', '最多输出 token 数', _limit),
        ),
        SizedBox(
          width: 204,
          child: _amount(
            'order-ceiling',
            usdSandbox ? '最高费用（USD）' : '最高费用（开发微积分）',
            _ceiling,
          ),
        ),
      ],
    ),
    if (const bool.fromEnvironment('ORANGE_CODEX_PREVIEW') &&
        !widget.extensionOnly &&
        _model?.networkEnabled == true &&
        _scope != 'both')
      Material(
        type: MaterialType.transparency,
        child: SwitchListTile(
          key: const ValueKey('codex-shared'),
          contentPadding: EdgeInsets.zero,
          title: const Text('使用本机 Codex 准备共享推理'),
          subtitle: const Text('仅处理下方文本。查找算力不上传正文，选定后需分别批准上传和提交。'),
          value: _codex,
          onChanged: _busy ? null : (v) => setState(() => _codex = v),
        ),
      ),
    if (_follow == null &&
        !widget.extensionOnly &&
        widget.workbenchDraft != null)
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          key: const ValueKey("order-import-draft"),
          onPressed: _busy
              ? null
              : _imported == null
              ? _importDraft
              : () => setState(() {
                  _imported = null;
                  _excerpt = null;
                  _prompt.clear();
                  _notice = null;
                }),
          icon: Icon(_imported == null ? Icons.note_add_outlined : Icons.clear),
          label: Text(_imported == null ? "带入当前会话草稿" : "移除草稿副本"),
        ),
      ),
    if (_follow == null &&
        !widget.extensionOnly &&
        widget.workbenchExcerpt != null &&
        _imported == null)
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          key: const ValueKey('order-import-excerpt'),
          onPressed: _busy || _prompt.text.isNotEmpty ? null : _importExcerpt,
          icon: const Icon(Icons.checklist),
          label: const Text('带入手动勾选的本机问答和草稿'),
        ),
      ),
    TextField(
      key: const ValueKey('order-prompt'),
      controller: _prompt,
      readOnly: widget.extensionOnly || _imported != null,
      enabled: !_busy,
      minLines: 3,
      maxLines: 8,
      enableSuggestions: false,
      autocorrect: false,
      enableIMEPersonalizedLearning: false,
      decoration: const InputDecoration(
        labelText: '发送给远程模型的文本',
        hintText: '请勿输入密码、密钥或敏感信息',
        border: OutlineInputBorder(),
      ),
    ),
    if (_follow == null)
      const Text('仅上传这条消息。不会附带对话历史、工具或工作区文件。')
    else ...[
      const Text('追问会向本次选定的提供方发送上轮完整回复及当前问题。接收方可能与上轮不同。核对内容后仍需重新批准上传和提交。'),
      TextButton(
        onPressed: _busy ? null : () => setState(_releaseFollow),
        child: const Text('不再引用上轮回答'),
      ),
    ],
    Wrap(
      spacing: 10,
      children: [
        FilledButton.icon(
          key: const ValueKey('order-preview'),
          onPressed: _busy || _models.isEmpty || page.budgets.isEmpty
              ? null
              : _preview,
          icon: const Icon(Icons.preview_outlined),
          label: const Text('核对上传内容'),
        ),
        TextButton(
          onPressed: _busy ? null : () => _load(after: _after),
          child: const Text('刷新预算与模型'),
        ),
      ],
    ),
  ]);
  Widget _reviewCard(
    OrderDraft d,
    OrderQuote? q,
  ) => _block(q == null ? '第一步 · 确认上传询价' : '第二步 · 确认费用和下单', [
    Text(
      '${_marketModelName(d.modelVersion, d.modelSha256)}  ·  ${_regions[q?.region ?? _choice?.region] ?? [d.region, ...?d.additionalRegions].map((r) => _regions[r]).join('、')}  ·  最多输出 ${d.outputLimit} 个 token',
    ),
    if (d.modelSha256 == LocalWeights.nine)
      SelectableText(
        '市场版本 ${d.modelVersion} · 4096 上下文 · 仅文本，不上传图片\n权重 SHA-256 ${d.modelSha256}',
      ),
    SelectableText('预算 ${d.budgetId}'),
    SelectableText(d.prompt, key: const ValueKey('order-exact-input')),
    if (q == null) ...[
      if (_offers.isNotEmpty)
        OrderOffers(
          rows: _offers,
          selected: _choice,
          draft: d,
          remaining: BigInt.parse(_budget!.remaining),
          contextTokens: _model!.contextTokens,
          onChoose: _busy ? null : (v) => setState(() => _choice = v),
          onReduce: (offer, output) =>
              unawaited(_reduceOutput(d, offer, output)),
        ),
      if (_choice case final selected?)
        Text(
          '选中报价最低预留 ${ledgerAmount(selected.minimumHold)}，按 1 个输入 token 计算。上传前会复核预算，实际金额以询价为准。',
        ),
      Text(
        '询价将把上方文本上传并保存到 ${_endpoint!.origin}。取消询价不会自动删除已上传的内容。费用上限为 ${ledgerAmount(d.ceiling, "开发微积分")}，询价不会冻结余额。',
      ),
    ] else ...[
      const Divider(),
      Text(
        freeOrder(q)
            ? '本次免费，不冻结$creditLabel'
            : '最高冻结 ${ledgerAmount(q.maximum, "开发微积分")}',
        style: Theme.of(context).textTheme.titleLarge,
      ),
      if (!freeOrder(q)) ...[
        if (quoteBreakdown(q) case final cost?) ...[
          Text(
            '输入 ${ledgerValue(cost.input)} + 输出上限 ${ledgerValue(cost.output)} = ${ledgerAmount(q.maximum, "开发微积分")}',
            key: const ValueKey('order-cost-breakdown'),
          ),
          Text('按本次报价冻结后，预算预计剩余 ${ledgerAmount(cost.after, "开发微积分")}。'),
        ],
        Text(
          '赠送 ${ledgerValue(q.gift)}  ·  供给收益 ${ledgerValue(q.earned)}  ·  购买 ${ledgerValue(q.purchased)}',
        ),
        Text(
          '报价时预算可用 ${ledgerAmount(q.remaining)}。输入 ${q.inputUnits} 个 token，每千个 ${ledgerAmount(q.inputPrice)}。输出每千个 ${ledgerAmount(q.outputPrice)}。',
        ),
      ],
      Text('价格版本 ${q.priceVersion}'),
      if (usdSandbox && !freeOrder(q))
        Text(
          independentMarket ? '独立自建市场，平台费为零。' : '官方算力交易费 5%，从结算额中扣除，买家无需另付。',
        ),
      if (_choice case final chosen? when chosen.source != null)
        SelectableText(
          '${providerLabel(chosen)} · ${_regions[q.region]}\n调用编号 ${q.invocationId}',
        )
      else
        SelectableText('设备 ${q.nodeId}\n调用编号 ${q.invocationId}'),
      Text(
        freeOrder(q)
            ? '提交后第三方推理设备将收到上方文本，并计入一次使用。'
            : '提交后第三方推理设备将收到上方文本。冻结额是费用上限，最终费用以服务端结算为准。',
      ),
      Text('报价剩余 $_seconds 秒', style: Theme.of(context).textTheme.labelLarge),
    ],
    Wrap(
      spacing: 10,
      children: [
        if (q == null && _offers.isNotEmpty)
          FilledButton(
            key: const ValueKey('order-upload'),
            onPressed: _busy || _choice == null || !_fits(d, _choice!)
                ? null
                : _review,
            child: const Text('同意上传并询价'),
          )
        else if (q != null)
          FilledButton(
            key: const ValueKey('order-submit'),
            onPressed: _busy || _seconds <= 0 ? null : _submit,
            child: Text(freeOrder(q) ? '确认发送并使用一次' : '确认冻结并提交'),
          ),
        if (q != null && !widget.extensionOnly)
          TextButton(
            key: const ValueKey('order-reselect'),
            onPressed: _busy
                ? null
                : () async {
                    await _edit();
                    if (mounted &&
                        _expanded &&
                        _linked &&
                        _page != null &&
                        !_busy &&
                        _draft == null) {
                      await _preview();
                    }
                  },
            child: const Text('放弃报价，重新选机'),
          ),
        OutlinedButton(
          key: const ValueKey('order-edit'),
          onPressed: _busy ? null : () => _edit(),
          child: Text(widget.extensionOnly ? '放弃本次预览' : '返回修改'),
        ),
      ],
    ),
  ], emphasis: true);
  Widget _result(OrderReceipt r) {
    return _block('服务端订单回执', [
      SelectableText('作业编号 ${r.jobId}\n调用编号 ${r.invocationId}'),
      OrderStatus(r),
      if (_canCancel(r) && _draft == null) ...[
        const Text('查看实时进度将断开下单会话并清空草稿。预览仅供查看。'),
        OutlinedButton.icon(
          key: const ValueKey('order-view-stream'),
          onPressed: _busy ? null : () => _select(r, _Mode.stream),
          icon: const Icon(Icons.stream_outlined),
          label: const Text('查看实时进度'),
        ),
        const Text('切换到取消授权将断开下单会话并清空草稿。核对最新状态后，需再次确认才会取消。'),
        OutlinedButton.icon(
          key: const ValueKey('order-cancel-review'),
          onPressed: _busy ? null : () => _select(r, _Mode.cancellation),
          icon: const Icon(Icons.cancel_outlined),
          label: const Text('核对并取消任务'),
        ),
      ],
      TextButton(
        onPressed: _busy
            ? null
            : () => _recover(r.invocationId, expectedJob: r.jobId),
        child: const Text('查询最新状态'),
      ),
      if (r.execution == 'succeeded' && _draft == null) ...[
        if (r.settlement == 'settled' &&
            r.charge != null &&
            _page != null &&
            _login != null)
          DeliveryReviewPanel(
            key: ValueKey((_ref, r.jobId, r.charge, _page!.ownerId)),
            handle: widget.handle,
            pairing: _ref,
            user: _page!.userId,
            owner: _page!.ownerId,
            receipt: r,
            allowed: () => mounted && _linked && _compatible() && _receipt == r,
          ),
        const Text('切换到只读模式会断开下单授权并清空未提交的草稿。'),
        OutlinedButton.icon(
          key: const ValueKey('order-view-answer'),
          onPressed: _busy ? null : () => _select(r, _Mode.answer),
          icon: const Icon(Icons.article_outlined),
          label: const Text('切换到只读模式查看回复'),
        ),
      ],
    ]);
  }

  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      controller: _expand,
      title: Focus(
        focusNode: _focus,
        child: Text(
          widget.extensionOnly ? '$testBalanceLabel市场 · 先登录再选段' : '个人远程文本任务',
        ),
      ),
      leading: const Icon(Icons.cloud_outlined),
      onExpansionChanged: (expanded) {
        setState(() {
          _expanded = expanded;
          _endpoint = null;
          _reset();
        });
        if (expanded) _discover();
      },
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_endpoint case final endpoint?) ...[
          Text('个人推理服务 · ${endpoint.origin}'),
          if (_requireNetwork && !_linked)
            Text(_scope == 'public' ? '仅公共算力 · 尚未发送文本' : '仅好友授权 · 尚未发送文本'),
          if (_follow case final source?)
            Text('正在追问 · 来源作业 ${source.key.jobId} · 仅本次有效'),
          if (_selected case final key?) ...[
            SelectableText('个人账户 ${key.ownerId} · 作业 ${key.jobId}'),
            if (_mode == _Mode.cancellation && _linked) _cancelPanel(),
            if (_recovering case final message?)
              Semantics(
                liveRegion: true,
                child: Text(message, key: const ValueKey('stream-recovery')),
              ),
            if (_frame case final frame?) _streamPanel(key, frame),
            if (_answer case final answer?)
              _block('模型回复', [
                SelectableText(
                  answer.text.isEmpty ? '（空回复）' : answer.text,
                  key: const ValueKey('order-answer'),
                ),
                const Text('仅按纯文本显示。离开应用或断开授权将清除正文。'),
                SelectableText('提交编号 ${answer.commitId}'),
                if (!widget.extensionOnly && answer.text.trim().isNotEmpty) ...[
                  const Text('追问会保留当前只读授权至原到期时间。重新登录下单后，仅在你核对并批准时发送上轮回复。'),
                  OutlinedButton(
                    key: const ValueKey('order-follow-up'),
                    onPressed: _busy
                        ? null
                        : () => _continueAnswer(key, answer),
                    child: const Text('引用此回复并重新授权下单'),
                  ),
                ],
              ]),
          ],
          if (_login == null) ...[
            Text(
              _mode == _Mode.stream
                  ? '使用原账户授权查看临时片段和最终回复。预览不会自动执行命令或发起新任务。'
                  : _mode == _Mode.cancellation
                  ? '请用原账户单独授权。配对后仅显示任务信息，确认前不会取消。'
                  : _selected == null
                  ? '下单需单独授权。配对后可查看预算、上传文本询价并提交个人订单，授权最长十分钟。'
                  : '回复需独立只读配对。请登录原账户，核对编号后读取。不会重新下单。',
            ),
            if (endpoint.allowLocalDevelopmentCertificate)
              TextField(
                key: const ValueKey('order-ca'),
                controller: _pem,
                minLines: 2,
                maxLines: 4,
                enabled: !_busy,
                decoration: const InputDecoration(labelText: '个人服务开发证书'),
              ),
            const SizedBox(height: 10),
            FilledButton(
              key: const ValueKey('order-login'),
              onPressed: _busy ? null : _begin,
              child: Text(
                _mode == _Mode.stream
                    ? '登录并授权实时预览'
                    : _mode == _Mode.cancellation
                    ? '登录并授权取消任务'
                    : _selected == null
                    ? '登录并授权个人下单'
                    : '登录并授权读取回复',
              ),
            ),
          ] else if (!_linked) ...[
            SelectableText('在系统浏览器内核对配对编号 ${_login!.pairingId}'),
            if (_manual) SelectableText(_login!.loginUrl),
            TextField(
              key: const ValueKey('order-proof'),
              controller: _proof,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: '一次性配对码'),
            ),
            FilledButton(
              key: const ValueKey('order-confirm-login'),
              onPressed: _busy ? null : _confirm,
              child: Text(
                _mode == _Mode.stream
                    ? '确认配对并查看进度'
                    : _mode == _Mode.cancellation
                    ? '完成配对并核对状态'
                    : _selected == null
                    ? '完成下单配对'
                    : '确认配对并读取回复',
              ),
            ),
          ],
          if (_login != null || _selected != null)
            TextButton(
              key: const ValueKey('order-disconnect'),
              onPressed: () => setState(() => _reset()),
              child: Text(
                _mode == _Mode.stream
                    ? '关闭预览并断开授权'
                    : _mode == _Mode.cancellation
                    ? '退出取消流程并断开授权'
                    : _selected == null
                    ? '断开下单授权'
                    : '关闭回复并断开只读授权',
              ),
            ),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (_notice != null)
          Semantics(
            liveRegion: true,
            child: SelectableText(
              _notice!,
              key: const ValueKey('order-notice'),
            ),
          ),
        if (_shortfall &&
            !widget.extensionOnly &&
            widget.onCheckout != null &&
            _compatible())
          TextButton.icon(
            onPressed: _busy ? null : widget.onCheckout,
            icon: const Icon(Icons.account_balance_wallet_outlined),
            label: const Text("购买测试额度"),
          ),
        if (_page case final p?) ...[
          SelectableText('用户 ${p.userId}  ·  个人账户 ${p.ownerId}'),
          if (_receipt case final r?) _result(r),
          if (_draft case final d?)
            _reviewCard(d, _quote)
          else if (!_sending) ...[
            if (_pendingLookup case final invocation?)
              OutlinedButton.icon(
                key: const ValueKey('order-recover-original'),
                onPressed: _busy ? null : () => _recover(invocation),
                icon: const Icon(Icons.receipt_long_outlined),
                label: const Text('只读查询原订单'),
              ),
            if (p.recent.isNotEmpty)
              _block('本机最近的订单', [
                OrderHistory(
                  key: ObjectKey(_login),
                  busy: _busy,
                  recent: p.recent,
                  receipt: _receipt,
                  load: _browse,
                  open: (ref) =>
                      _recover(ref.invocationId, expectedJob: ref.jobId),
                ),
              ]),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const ValueKey('order-sharing'),
                onPressed: _busy ? null : _readSharing,
                icon: const Icon(Icons.handshake_outlined),
                label: const Text('查看共享邀请与额度'),
              ),
            ),
            if (_sharing case final info?) _sharingDetails(info),
            if (widget.extensionOnly && _prompt.text.isEmpty) ...[
              if (!_busy)
                Text(
                  _models.isEmpty
                      ? '暂时没有可用模型，请断开授权后重新登录。'
                      : '下单授权已就绪。在本页调用工具，再选择需要发送的文字。',
                ),
            ] else
              _compose(p),
          ],
        ],
      ],
    ),
  );
}
