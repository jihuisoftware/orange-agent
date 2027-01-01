import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../tool_capabilities.dart';
import '../owned_path.dart';
import '../chat_gateway.dart';
import '../assistant_run.dart';
import '../owned_model.dart';
import '../personal_identity.dart' show PersonalExcerpt;
import '../src/rust/api/host.dart' show BridgeError;
import '../src/rust/api/studio.dart' as studio;
import '../src/rust/api/owned_node.dart' show OwnedDevice;
import '../studio_routing.dart' show ModelNeed;
import '../studio_markdown.dart';
import 'analysis.dart';
import 'device.dart';
import 'document_diff.dart';
import 'document_copies.dart';
import 'document_editor.dart';
import 'reader.dart';
import 'reading_work.dart';
import 'page_watch.dart';
import 'report.dart';
import 'sheet_view.dart';
import 'workbook.dart';
import 'web_brief.dart';
import 'web_brief_dialog.dart';

part 'desk_actions.dart';

class ResearchDesk extends StatefulWidget {
  const ResearchDesk({
    super.key,
    required this.gateway,
    required this.model,
    this.device,
    this.studioQuestion,
    this.assistantStep,
    this.assistantAttempt,
    this.openPicker = true,
    this.networkStarted,
    this.observed,
    this.deliveryScope,
    required this.current,
    this.client,
    this.now = DateTime.now,
  });
  final ChatGateway gateway;
  final String? model;
  final OwnedDevice? device;
  final PersonalExcerpt? studioQuestion;
  final studio.AssistantStep? assistantStep;
  final String? assistantAttempt;
  final bool openPicker;
  final VoidCallback? networkStarted;
  final ValueChanged<AssistantOutcome>? observed;
  final studio.StudioToolScope? deliveryScope;
  final bool Function() current;
  final ResearchClient? client;
  final DateTime Function() now;
  @override
  State<ResearchDesk> createState() => _ResearchState();
}

ReadingPage readDocument(Map data) => ReadingPage.snapshot(
  name: data['name'] as String,
  text: data['text'] as String,
  digest: data['sha256'] as String,
  markup: const {'html', 'htm'}.contains(data['extension']),
  csv: data['extension'] == 'csv',
);

class _ResearchState extends State<ResearchDesk> with WidgetsBindingObserver {
  static const native = MethodChannel('orange_agent/platform');
  late final client = widget.client ?? ResearchClient();
  final address = TextEditingController(),
      siteInput = TextEditingController(),
      filter = TextEditingController(),
      question = TextEditingController();
  final history = <ReadingPage>[];
  final readingList = <Uri>{};
  final reviewedPages = <Uri, String>{};
  bool deliveryRecorded = false;
  final brief = ResearchReport();
  int briefRevision = 0;
  final pendingReports = <String>{};
  String? fileIndex;
  DocumentCopies? copies;
  void clearIndex() {
    final old = copies;
    copies = null;
    fileIndex = null;
    if (old != null) unawaited(old.close());
  }

  Future<void> publishCopies(int n, DocumentCopies plan) async {
    try {
      final reply = await plan.publish(
        () async =>
            live(n) &&
            identical(plan, copies) &&
            await verifyStudio(n) &&
            live(n),
      );
      if (live(n)) message = reply;
    } on PlatformException {
      if (live(n)) message = '文件选择已过期或无法核对。请重新选择文件。';
    } finally {
      if (identical(plan, copies)) copies = null;
      await plan.close();
    }
  }

  int index = -1, epoch = 0, limit = 12;
  ReadingPage? get page => index < 0 ? null : history[index];
  List<PageLink> results = const [];
  List<PageLink>? siteResults;
  TextDownload? preview;
  final downloadWrites = <String, bool>{};
  final selected = <int>{};
  String lang = 'zh';
  String? message;
  bool busy = false, allowFind = false, explore = false, codex = false;
  ReadingSession? session;
  ResearchAnswer? result;
  DeviceReading? pendingReading;
  int deviceTextRevision = 0;
  bool checkingDevice = false;
  bool get hasDeviceText =>
      result?.deviceExpiry != null || brief.hasDeviceAnswers;
  Timer? poll, scheduled;
  ReadingDelta? delta;
  bool changesOnly = false;
  PageWatch? monitor;
  PageComparison? comparison;

  DialogRoute<bool>? approval;
  bool questionOffered = false;
  bool usedProposal = false;

  ReadingProposal? get proposedPages {
    final source = widget.studioQuestion;
    if (source == null ||
        source.count != 0 ||
        !source.current() ||
        usedProposal ||
        readingList.isNotEmpty ||
        history.isNotEmpty ||
        ModelNeed.requiresLocal(source.text)) {
      return null;
    }
    return ReadingProposal.fromDraft(source.text);
  }

  Future<void> reviewProposal(int n, ReadingProposal shown) async {
    if (!await verifyStudio(n) || !live(n)) return;
    final current = proposedPages;
    if (current == null ||
        shown.topic != current.topic ||
        shown.urls.length != current.urls.length ||
        shown.urls.indexed.any((item) => current.urls[item.$1] != item.$2)) {
      throw const FormatException('清单已变化，请重新核对。');
    }
    setState(() {
      usedProposal = true;
      readingList.addAll(current.urls);
    });
    // Each URL still requires its own approval, then a fresh grant check.
    await readList(n, organize: true);
  }

  DocumentTask? get localTask {
    final source = widget.studioQuestion;
    if (source == null || !source.current()) return null;
    return DocumentTask.infer(source.text);
  }

  // A handoff is bound to this reader session. It must never populate the
  // network address, search query, follow-up pages or scheduled website checks.
  Future<bool> verifyStudio(int n) async {
    final source = widget.studioQuestion;
    if (!live(n)) return false;
    if (source == null) return true;
    try {
      if (source.count == 0 &&
          source.current() &&
          !ModelNeed.requiresLocal(source.text) &&
          await source.verify() &&
          live(n) &&
          source.current()) {
        return true;
      }
    } catch (_) {
      // A failed read cannot establish that the original question is current.
    }
    if (mounted && epoch == n) {
      setState(() {
        clear();
        message = '工作台来源已变化或无法核对，已清除本次资料。';
      });
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final step = widget.assistantStep;
    if (step != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted || !widget.current() || busy) return;
        if (step.tool == 'document' && widget.openPicker) {
          await perform(document);
        } else if (step.tool == 'web' && step.query.isNotEmpty) {
          // The user clicked this exact search suggestion. The browser
          // still needs its own explicit destination approval.
          address.text = step.query;
          await search();
        } else if (step.tool == 'browser') {
          final raw = widget.studioQuestion?.text ?? '';
          final url = RegExp(r'https://[^\s<>"，。；、]+')
              .allMatches(raw)
              .singleOrNull
              ?.group(0);
          if (url != null) {
            address.text = url;
            final target = Uri.tryParse(url);
            if (target == null || !permittedPage(target)) {
              setState(() => message = '仅支持文档站点和百科的公开 HTTPS 页面。本次未联网。');
              return;
            }
            await navigate(target);
          }
        }
      });
    }
    poll = Timer.periodic(const Duration(seconds: 2), (_) {
      if (mounted && !widget.current()) {
        setState(clear);
      } else if (mounted && hasDeviceText && !checkingDevice) {
        unawaited(refreshPairing());
      }
    });
  }

  bool live(int n) => mounted && epoch == n && widget.current();
  // The pairing registry is local. Refreshing it never sends a question,
  // retrieves a task from the peer, or grants a new transfer.
  Future<bool> paired() async {
    final target = widget.device;
    if (target == null || !DeviceReading.eligible(target)) return false;
    try {
      final peers = await widget.gateway.devices();
      return peers.any(
        (p) =>
            p.peer == target.peer &&
            p.device == target.device &&
            p.endpoint == target.endpoint &&
            p.backend == target.backend &&
            p.state == 'ready' &&
            (p.modelSha256 == target.modelSha256 ||
                p.modelSha256 == LocalWeights.small),
      );
    } catch (_) {
      return false;
    }
  }

  Future<void> refreshPairing() async {
    checkingDevice = true;
    final n = epoch;
    final ok = await paired();
    checkingDevice = false;
    if (!live(n)) return;
    final expired =
        result?.deviceExpiry != null &&
        (!ok || !ChatGateway.validUntil(result!.deviceExpiry));
    final removed = brief.removeExpired(
      paired: ok,
      nowSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    if (expired || removed) {
      deviceTextRevision++;
      setState(() {
        if (expired) result = null;
        message = '设备配对或结果已失效，已清除相应回答和报告摘录。';
      });
    }
  }

  Future<bool> canExport(int n) async {
    if (!await verifyStudio(n)) return false;
    if (!hasDeviceText) return true;
    final ok = await paired();
    if (!live(n)) return false;
    if (!ok ||
        (result?.deviceExpiry != null &&
            !ChatGateway.validUntil(result!.deviceExpiry)) ||
        brief.items.any(
          (v) =>
              v.deviceExpiry != null && !ChatGateway.validUntil(v.deviceExpiry),
        )) {
      setState(clear);
      return false;
    }
    return true;
  }

  void cancelCheck() {
    scheduled?.cancel();
    scheduled = null;
    monitor?.stop();
    monitor = null;
  }

  void resetSiteResults() {
    if (siteResults != null) setState(() => siteResults = null);
  }

  void discardPreview() => setState(() => preview = null);

  void resetPage() {
    cancelCheck();
    comparison = null;
    delta = null;
    changesOnly = false;
    session?.cancel();
    session = null;
    pendingReading = null;
    selected.clear();
    siteInput.clear();
    siteResults = null;
    preview = null;
    filter.clear();
    question.clear();
    limit = 12;
    allowFind = false;
    explore = false;
    result = null;
  }

  void clear() {
    ++epoch;
    questionOffered = true;
    usedProposal = true;
    final pending = approval;
    approval = null;
    if (pending != null && pending.isActive) {
      pending.navigator?.removeRoute(pending);
    }
    client.cancel();
    resetPage();
    address.clear();
    results = const [];
    history.clear();
    downloadWrites.clear();
    readingList.clear();
    reviewedPages.clear();
    deliveryRecorded = false;
    brief.clear();
    briefRevision = 0;
    clearIndex();
    index = -1;
    busy = false;
    codex = false;
    message = '临时资料已清除。';
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && state != AppLifecycleState.resumed) setState(clear);
  }

  @override
  void dispose() {
    poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    clear();
    address.dispose();
    siteInput.dispose();
    filter.dispose();
    question.dispose();
    super.dispose();
  }

  void showPage(ReadingPage value) {
    resetPage();
    final source = widget.studioQuestion;
    if (!questionOffered && source != null) {
      questionOffered = true;
      if (localTask == null &&
          source.count == 0 &&
          source.current() &&
          utf8.encode(source.text).length <= 600 &&
          !ModelNeed.requiresLocal(source.text)) {
        question.text = source.text;
      }
    }
    if (reviewedPages.isEmpty) history.removeRange(index + 1, history.length);
    history.add(value);
    if (history.length > PersonalTool.snapshots.limit) history.removeAt(0);
    index = history.length - 1;
  }

  void go(int target) {
    if (busy || target < 0 || target >= history.length) return;
    setState(() {
      resetPage();
      index = target;
      message = null;
    });
  }

  Future<void> perform(Future<void> Function(int) work) async {
    if (busy || !widget.current()) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      message = null;
    });
    try {
      await work(n);
    } catch (e) {
      if (live(n)) {
        message = switch (e) {
          BridgeError(code: 'TEXT_LOCAL_ONLY') => ModelNeed.privateNotice,
          BridgeError(code: 'CHAT_LIMIT') => '选段与问题过长，请减少选段。',
          BridgeError(code: 'WORK_UNCONFIRMED') => '本会话有未确认的阅读请求，未重复访问。',
          BridgeError(code: 'REPORT_RECORDED') =>
            '原会话已有这份报告，请到任务进度核对原文件。未重复写入。',
          BridgeError(code: 'STUDIO_CHANGED' || 'STUDIO_LOCKED') =>
            '原会话或目录授权已变化，请返回原会话核对。',
          BridgeError(
            code: 'STUDIO_MODEL_MISSING' || 'OWNED_DENIED' || 'OWNED_CHANGED',
          ) =>
            '设备或配对已变化，请重新选择。不会自动更换模型。',
          FormatException() => e.message,
          PlatformException(code: 'MEDIA_TOO_LARGE') => '文件超过大小限制。',
          PlatformException() => '无法提取文字。请检查文件格式、权限或加密状态。',
          TimeoutException() || SocketException() => '请求未完成，请检查网络。不会自动重发。',
          _ => '无法确认来源或操作结果。请核对后重试。',
        };
      }
    } finally {
      if (live(n)) setState(() => busy = false);
    }
  }

  Future<bool> allow(Uri url, String title, {String? watchScope}) async {
    if (ModelNeed.requiresLocal(Uri.decodeComponent(url.toString()))) {
      throw const FormatException('网址或关键词包含仅本机标记或疑似凭据，未访问网站。');
    }
    final route = DialogRoute<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(url.toString()),
              if (watchScope != null) ...[
                const SizedBox(height: 12),
                Text(watchScope),
              ],
              const SizedBox(height: 12),
              const Text('将直接请求此公开地址。站点可见你的网络地址和请求内容。不附加对话、项目文件或账号凭据。'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(watchScope == null ? '仅允许此次访问' : '仅批准这 3 次复查'),
          ),
        ],
      ),
    );
    if (!await reviewDialog(route) || !mounted || !widget.current()) {
      return false;
    }
    if (widget.deliveryScope case final scope?) {
      await studio.validateStudioToolScope(
        handle: widget.gateway.handle,
        scope: scope,
      );
    }
    if (!mounted || !widget.current()) return false;
    widget.networkStarted?.call();
    return true;
  }

  Future<bool> reviewDialog(DialogRoute<bool> route) async {
    approval = route;
    try {
      return await Navigator.of(context).push(route) ?? false;
    } finally {
      if (identical(approval, route)) approval = null;
    }
  }

  Future<void> navigate(Uri url) => perform((n) async {
    if (!permittedPage(url)) {
      throw const FormatException('只允许指定公开 HTTPS 站点，不支持跳转、查询参数或登录链接。');
    }
    if (!await allow(url, '打开网页') || !live(n)) return;
    setState(() => message = '正在读取公开页面…');
    final value = await client.open(url);
    if (widget.studioQuestion != null && !await verifyStudio(n)) return;
    if (live(n)) {
      if (widget.deliveryScope case final scope?) {
        await studio.validateStudioToolScope(
          handle: widget.gateway.handle,
          scope: scope,
        );
      }
      if (!live(n)) return;
      message = null;
      showPage(value);
      if (widget.assistantStep?.tool == 'browser') {
        widget.observed?.call(
          AssistantOutcome(
            '已读取 ${url.host}',
            proof: AssistantJournal.digest([url.toString(), value.digest]),
          ),
        );
      }
    }
  });
  bool get keepPage =>
      selected.isNotEmpty ||
      question.text.isNotEmpty ||
      pendingReading != null ||
      result != null ||
      preview != null ||
      siteInput.text.isNotEmpty ||
      filter.text.isNotEmpty;

  void applyComparison(PageComparison change) {
    if (!identical(page, change.source) ||
        pendingReading != null ||
        !widget.current()) {
      return;
    }
    showPage(change.latest);
    delta = change.delta;
    if (change.keyword.isNotEmpty) filter.text = change.keyword;
    message = change.delta.added.isEmpty && change.delta.removed.isEmpty
        ? '本次读取的正文段落没有增减。'
        : '复查完成。旧版可从后退按钮查看。';
  }

  Future<void> checkPage(int n, ReadingPage source, {PageWatch? plan}) async {
    bool current() =>
        live(n) &&
        identical(page, source) &&
        (plan == null ||
            (identical(plan, monitor) &&
                plan.running &&
                WidgetsBinding.instance.lifecycleState ==
                    AppLifecycleState.resumed &&
                ModalRoute.of(context)?.isCurrent == true));
    try {
      final url = source.url;
      if (!current() || url == null || !permittedPage(url)) return;
      final refreshed = await client.open(url);
      if (!current()) return;
      final change = PageComparison(source, refreshed, plan?.keyword ?? '');
      if (plan != null && plan.finish(change)) {
        setState(() {
          message = '已复查 ${plan.count} / ${plan.maximum} 次，暂未发现关注的变化。';
          arm(plan);
        });
        return;
      }
      setState(() {
        cancelCheck();
        if (keepPage || plan?.maximum == 3) {
          comparison = change;
          message = change.hit ? '复查已停止，发现关注的变化。' : '复查已结束，未发现关注的段落增减。';
        } else {
          applyComparison(change);
        }
      });
    } finally {
      // A read error, loss of focus or source change never earns another try.
      if (plan != null && identical(monitor, plan) && plan.running) {
        cancelCheck();
      }
    }
  }

  Future<void> reviewCheck(
    int n,
    ReadingPage source,
    int minutes, {
    bool repeat = false,
  }) async {
    final url = source.url;
    if (!live(n) ||
        url == null ||
        !permittedPage(url) ||
        !identical(page, source) ||
        !const {0, 5, 15}.contains(minutes) ||
        (repeat && minutes == 0) ||
        monitor != null ||
        comparison != null ||
        pendingReading != null) {
      return;
    }
    final keyword = repeat ? filter.text.trim() : '';
    if (!PageWatch.safeKeyword(keyword)) {
      throw const FormatException('请将关注词缩短至 120 个字符以内，并移除控制字符。');
    }
    final title = repeat
        ? '在前台限次复查此网页'
        : minutes == 0
        ? '重新访问并比较正文'
        : '$minutes 分钟后仅复查一次，切页或失焦取消';
    final scope = repeat
        ? '每 $minutes 分钟读取一次，最多 3 次，共 ${minutes * 3} 分钟。'
              '${keyword.isEmpty ? "正文段落有增减" : "含「$keyword」的段落有增减"}就停止。'
              '关注词仅在本机匹配，不上传、不调用模型。切页、失焦、读取失败或超时会结束本次监测。'
        : null;
    if (!await allow(url, title, watchScope: scope) ||
        !live(n) ||
        !identical(page, source)) {
      return;
    }
    if (minutes == 0) return checkPage(n, source);
    final plan = PageWatch(
      source: source,
      minutes: minutes,
      maximum: repeat ? 3 : 1,
      keyword: keyword,
      start: widget.now(),
    );
    monitor = plan;
    arm(plan);
  }

  void arm(PageWatch plan) {
    scheduled?.cancel();
    final delay = plan.due.difference(widget.now());
    if (delay <= Duration.zero ||
        delay > Duration(minutes: plan.minutes, seconds: 30)) {
      cancelCheck();
      message = '复查时间已变化，已停止访问。';
      return;
    }
    // Dart timers have millisecond precision. Do not round a deadline down.
    final rounded = Duration(
      milliseconds: (delay.inMicroseconds + 999) ~/ 1000,
    );
    scheduled = Timer(rounded, () {
      if (!mounted || !identical(plan, monitor)) return;
      if (!widget.current() ||
          !identical(page, plan.source) ||
          busy ||
          pendingReading != null ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          ModalRoute.of(context)?.isCurrent != true ||
          !plan.begin(widget.now())) {
        setState(() {
          cancelCheck();
          message = '复查条件已变化，已取消本次访问。';
        });
        return;
      }
      unawaited(
        perform((ticket) => checkPage(ticket, plan.source, plan: plan)),
      );
    });
  }

  void stopWatching() {
    final plan = monitor;
    if (plan == null) return;
    final running = plan.running;
    setState(() {
      if (running) {
        ++epoch;
        busy = false;
        client.cancel();
      }
      cancelCheck();
      message = running ? '已停止等待和后续复查。已发出的访问无法撤回。' : '已取消后续复查。';
    });
  }

  void togglePage(Uri uri) {
    if (busy || pendingReading != null) return;
    setState(() {
      if (readingList.remove(uri)) {
        reviewedPages.remove(uri);
      } else if (readingList.length < PersonalTool.pages.limit &&
          permittedPage(uri)) {
        readingList.add(uri);
      }
    });
  }

  // Keep only approved fingerprints between attempts. A replaced or evicted
  // snapshot needs a new explicit selection, never a background refetch.
  List<ReadingPage> reviewedSnapshots() => [
    for (final uri in readingList)
      if (reviewedPages.containsKey(uri)) reviewedSnapshot(uri),
  ];

  ReadingPage reviewedSnapshot(Uri uri) {
    final latest = history.reversed
        .where((page) => page.url == uri)
        .firstOrNull;
    if (latest == null || latest.digest != reviewedPages[uri]) {
      throw FormatException('快照已变化或移出，请移除后重新选择 $uri');
    }
    return latest;
  }

  Future<void> readList(int n, {bool organize = false}) async {
    if (pendingReading != null ||
        monitor != null ||
        !await verifyStudio(n) ||
        !live(n)) {
      return;
    }
    if (readingList.isEmpty || readingList.length > PersonalTool.pages.limit) {
      return;
    }
    final done = reviewedSnapshots().length;
    final total = readingList.length;
    Future<bool> approve(Uri uri, int position, bool restore) async {
      final title = restore ? '原快照已清除，重新核对后访问' : '阅读清单';
      if (!await allow(uri, '$title · $position / $total') || !live(n)) {
        return false;
      }
      setState(() => message = '正在读取第 $position / $total 页…');
      return true;
    }

    void receive(ReadingPage value) => setState(() {
      showPage(value);
      if (organize) {
        reviewedPages[value.url!] = value.digest;
      } else {
        readingList.remove(value.url);
      }
      message = null;
    });
    final scope = widget.deliveryScope;
    if (scope != null) {
      await runReadingWork(
        handle: widget.gateway.handle,
        scope: scope,
        addresses: readingList.toList(),
        cached: reviewedPages,
        client: client,
        current: () => live(n) && widget.deliveryScope == scope,
        verify: () => verifyStudio(n),
        approve: approve,
        receive: receive,
      );
    } else if (done < total) {
      // Standalone reader windows have no durable session to bind.
      await readSelection(
        readingList.where((uri) => !reviewedPages.containsKey(uri)).toList(),
        client: client,
        current: () => live(n),
        verify: () => verifyStudio(n),
        allow: (uri, i) => approve(uri, done + i, false),
        receive: receive,
      );
    }
    if (!live(n)) return;
    if (!organize) {
      message = '已读取 ${total - readingList.length} 页，可在最近的网页快照中查找。';
      return;
    }
    final pages = reviewedSnapshots();
    if (pages.length != total) {
      message = '已暂停。继续时仅请求余下的 ${total - pages.length} 页。';
      return;
    }
    await organizePages(n, batch: pages);
  }

  Future<void> search() => perform((n) async {
    final text = address.text.trim();
    final language = lang;
    if (language != 'python' && ModelNeed.requiresLocal(text)) {
      throw const FormatException('关键词包含仅本机标记或疑似凭据，未发送搜索请求。');
    }
    final uri = ResearchClient.searchUri(language, text);
    if (!await allow(
          uri,
          language == 'python' ? '下载 Python 库目录并在本机筛选' : '搜索维基百科 · $text',
        ) ||
        !live(n)) {
      return;
    }
    setState(() => message = '正在搜索…');
    final hits = await client.search(language, text);
    if (!live(n)) return;
    results = hits;
    if (widget.assistantStep?.tool == 'web') {
      widget.observed?.call(
        AssistantOutcome(
          '已查到 ${hits.length} 条结果',
          proof: AssistantJournal.digest([
            text,
            language,
            for (final hit in hits) [hit.label, hit.url.toString()],
          ]),
        ),
      );
    }
    message = null;
    if (hits.isEmpty) message = '没有匹配的公开页面。';
  });

  Future<void> document(int n) async {
    final data = await native.invokeMapMethod<String, dynamic>(
      'selectResearchDocument',
      ['pdf', 'docx', 'xlsx', 'pptx', 'md', 'txt', 'csv', 'html', 'htm'],
    );
    if (!live(n) || data == null) return;
    final value = await Isolate.run(() => readDocument(data));
    if (widget.studioQuestion != null && !await verifyStudio(n)) return;
    if (live(n)) {
      showPage(value);
      if (widget.assistantStep?.tool == 'document') {
        widget.observed?.call(
          AssistantOutcome('已读取 ${value.name}', proof: value.digest),
        );
      }
    }
  }

  Future<void> analyze(int n) async {
    if (!await verifyStudio(n)) return;
    final snapshot = page!;
    final job = ReadingSession(
      api: widget.gateway,
      page: snapshot,
      identity: widget.model!,
      codex: codex,
      current: () => live(n) && identical(page, snapshot),
      progress: (value) {
        if (live(n)) setState(() => message = value);
      },
    );
    session = job;
    setState(() => result = null);
    try {
      final answer = await job.run(
        question.text.trim(),
        Set.of(selected),
        allowFind: allowFind,
        explore: explore,
      );
      if (live(n)) {
        result = answer;
        message = null;
      }
    } finally {
      if (identical(session, job)) session = null;
    }
  }

  Future<void> analyzeDevice(int n) async {
    if (!await verifyStudio(n)) return;
    final doc = page!;
    final device = widget.device!;
    final prompt = question.text.trim();
    final indexes = Set<int>.of(selected);
    bool current() =>
        live(n) &&
        identical(page, doc) &&
        question.text.trim() == prompt &&
        widget.device == device &&
        selected.length == indexes.length &&
        selected.containsAll(indexes);
    if (pendingReading != null || !current()) return;
    final job = await DeviceReading.prepare(
      api: widget.gateway,
      device: device,
      page: doc,
      question: prompt,
      selected: indexes,
      current: current,
    );
    try {
      if (!mounted || !current()) return;
      final review = job.review;
      final route = DialogRoute<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('发送所选段落到自有设备？'),
          scrollable: true,
          content: SizedBox(
            width: 550,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Qwen3.5 9B · ${review.destination}'),
                const Text(
                  '仅发送下面这条文本，最多 256 输出 tokens，不收费。设备会保留任务记录。不会追加查找、读取其他段落或附带文件。',
                ),
                const Divider(),
                SelectableText(
                  review.question!,
                  key: const ValueKey('reading-device-text'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('reading-device-confirm'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('仅发送本次'),
            ),
          ],
        ),
      );
      approval = route;
      final allowed = await Navigator.of(context).push(route);
      if (identical(approval, route)) approval = null;
      if (allowed != true || !current()) return;
      if (!await paired()) throw const FormatException('原配对不可用，未发送。');
      if (!await verifyStudio(n)) return;
      if (!current() || !job.valid) {
        throw const FormatException('预览已变化或过期，请重新核对。');
      }
      setState(() {
        pendingReading = job;
        result = null;
        message = '正在提交到自有设备…';
      });
      try {
        await job.confirm(current);
      } catch (_) {
        if (current()) {
          if (!job.submitted) pendingReading = null;
          message = job.submitted ? '提交结果未确认，请只查询原任务。' : '预览已失效，未发送。';
        }
        return;
      }
      if (current()) await syncDevice(n);
    } finally {
      if (!job.submitted) await job.discard();
    }
  }

  Future<void> syncDevice(int n) async {
    final job = pendingReading;
    if (job == null) return;
    bool current() => live(n) && identical(job, pendingReading);
    setState(() => message = '正在查询自有设备原任务…');
    try {
      final answer = await job.read(current);
      if (!current()) return;
      if (answer == null) {
        message = '尚未取得完整回答，请稍后查询原任务。';
        return;
      }
      final authorized = await paired();
      if (!current()) return;
      pendingReading = null;
      if (!authorized || !ChatGateway.validUntil(answer.deviceExpiry)) {
        message = '原配对或结果已失效，未显示回答。';
        return;
      }
      result = answer;
      message = null;
    } catch (e) {
      if (!current()) return;
      if (job.terminal) pendingReading = null;
      message = e is FormatException ? e.message : '设备结果未确认，请只查询原任务。';
    }
  }

  Future<void> indexFiles(int n) async {
    final records = await native.invokeListMethod<Map>('selectResearchFiles', [
      'pdf',
      'docx',
      'xlsx',
      'pptx',
      'md',
      'txt',
      'csv',
    ]);
    if (records == null) return;
    final plan = DocumentCopies.reviewed(records);
    try {
      if (!live(n)) return;
      clearIndex();
      final content = await Isolate.run(() => ResearchReport.index(records));
      if (!live(n) || !await verifyStudio(n) || !live(n)) return;
      fileIndex = content;
      copies = plan;
    } finally {
      if (!identical(copies, plan)) await plan.close();
    }
  }

  Future<void> editDocument(int n, [ReadingPage? source]) async {
    if (!await verifyStudio(n) || !mounted || !live(n)) return;
    bool current() =>
        live(n) &&
        (source == null ||
            (identical(page, source) &&
                source.url == null &&
                !source.truncated));
    if (!current()) return;
    final saved = await reviewDialog(
      DialogRoute<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => DocumentEditor(
          source: source,
          current: current,
          verify: () => verifyStudio(n),
        ),
      ),
    );
    if (saved && current()) message = '已另存新文档，原文件保持不变。';
  }

  Future<void> compareDocuments(int n) async {
    if (!await verifyStudio(n) || !mounted || !live(n)) return;
    final files = history.where((p) => p.url == null).toList();
    if (files.length < 2) return;
    late DocumentDiff diff;
    late Set<int> selected;
    final accepted = await reviewDialog(
      DialogRoute<bool>(
        context: context,
        builder: (_) => DocumentComparison(
          pages: files,
          reviewed: (value, picks) {
            diff = value;
            selected = picks;
          },
        ),
      ),
    );
    if (!accepted || !live(n) || !await canExport(n) || !live(n)) return;
    brief.addAll(diff.selected(selected, history));
    briefRevision++;
    message = '已加入勾选的差异段落，核对原文后可另存。';
  }

  Future<void> organizePages(int n, {List<ReadingPage>? batch}) async {
    if (!await verifyStudio(n) || !mounted || !live(n)) return;
    final pages =
        batch ?? history.where((p) => p.url != null).toList(growable: false);
    if (pages.isEmpty) return;
    final source = widget.studioQuestion;
    final topic =
        source != null &&
            source.current() &&
            source.count == 0 &&
            utf8.encode(source.text).length <= 600
        ? (ReadingProposal.fromDraft(source.text)?.topic ?? source.text)
        : '';
    List<ResearchNote> notes = const [];
    final accepted = await reviewDialog(
      DialogRoute<bool>(
        context: context,
        builder: (_) => WebBriefDialog(
          pages: pages,
          initialTopic: topic,
          reviewed: (reviewed) => notes = reviewed,
        ),
      ),
    );
    if (!accepted || !live(n) || !await canExport(n) || !live(n)) return;
    if (notes.isEmpty ||
        notes.any((note) {
          final latest = history.reversed
              .where((page) => page.url?.toString() == note.source)
              .firstOrNull;
          return latest == null || note.match([latest]) == null;
        })) {
      throw const FormatException('来源已变化，请重新核对网页。');
    }
    brief.addAll(notes);
    if (batch != null) {
      readingList.clear();
      reviewedPages.clear();
    }
    briefRevision++;
    message = '已整理 ${notes.length} 份网页，核对下方报告后可另存。';
  }

  Future<void> viewCitation(int n, ResearchCitation ref) async {
    if (!await canExport(n) || !live(n)) return;
    if (widget.deliveryScope case final scope?) {
      await studio.validateStudioToolScope(
        handle: widget.gateway.handle,
        scope: scope,
      );
    }
    if (!mounted || !live(n)) return;
    final paragraph = brief.resolve(ref, history);
    if (paragraph == null) throw const FormatException('原快照已关闭，请重新选择来源。');
    await reviewDialog(
      DialogRoute<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(ref.label),
          scrollable: true,
          content: SizedBox(
            width: 480,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(ref.note.name),
                SelectableText(ref.note.source),
                const Divider(),
                SelectableText(paragraph),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> collect(int n) async {
    final doc = page!;
    if (!await canExport(n)) return;
    final analysis = result;
    if (!live(n)) return;
    brief.add(
      ResearchNote(
        doc,
        analysis?.sources ?? selected.toList(),
        answer: analysis?.answer,
        deviceExpiry: analysis?.deviceExpiry,
        question: analysis == null ? null : question.text,
      ),
    );
    message = '已加入报告 · 共 ${brief.items.length} 条。';
  }

  Future<void> save(int n) async {
    final value = page!;
    final body = result == null
        ? value.extract(selected)
        : '${value.extract(result!.sources)}\n\n${result!.origin}（请核实）\n${result!.answer}';
    final bytes = Uint8List.fromList(
      utf8.encode(
        '${value.name}\n${value.url ?? "本机文件"}\nSHA-256 ${value.digest}\n\n$body',
      ),
    );
    await saveBytes(n, bytes, 'txt');
  }

  Future<void> export(int n, String text, String ext, {bool report = false}) =>
      saveBytes(n, Uint8List.fromList(utf8.encode(text)), ext, report: report);
  Future<void> saveBytes(
    int n,
    Uint8List bytes,
    String ext, {
    String? downloadDigest,
    bool report = false,
  }) async {
    final includesDevice = hasDeviceText;
    final reviewed = deviceTextRevision;
    if (!await canExport(n) || !live(n)) return;
    final digest = sha256.convert(bytes).toString();
    final key = '$ext-$digest';
    final scope = report && ext == 'md' ? widget.deliveryScope : null;
    if (scope != null) {
      final existing = await studio.studioDeliveries(
        handle: widget.gateway.handle,
        scope: scope,
      );
      if (!live(n)) return;
      if (existing.any(
        (item) => item.kind == 'markdown' && item.digest == digest,
      )) {
        throw const FormatException('原会话已有这份报告，请到任务进度核对原文件。未重复写入。');
      }
    }
    if (report && pendingReports.contains(key)) {
      throw const FormatException('此报告的保存结果未确认，请核对原文件。本次不会重复写入。');
    }
    if (downloadDigest != null &&
        (downloadDigest != digest || downloadWrites.containsKey(digest))) {
      throw const FormatException('下载内容已变更或已提交保存，请核对本机文件。');
    }
    final bound = const {'docx', 'xlsx', 'pptx', 'pdf'}.contains(ext)
        ? 192 * 1024
        : 65536;
    if (bytes.length > bound) throw const FormatException('导出内容过大，请减少选段。');
    final token = await native.invokeMethod<String>(
      ext == 'txt'
          ? 'choosePersonalAttachmentDestination'
          : 'chooseResearchDestination',
      {'extension': ext, 'sha256': digest},
    );
    if (token == null) return;
    String? receipt;
    bool committed = false;
    try {
      if (!live(n) ||
          !await verifyStudio(n) ||
          (includesDevice &&
              (!hasDeviceText ||
                  !await canExport(n) ||
                  reviewed != deviceTextRevision))) {
        return;
      }
      if (scope != null) {
        receipt = await studio.reserveResearchReportV2(
          attempt: widget.assistantAttempt,
          handle: widget.gateway.handle,
          scope: scope,
          content: utf8.decode(bytes),
        );
        if (!live(n) ||
            !await canExport(n) ||
            reviewed != deviceTextRevision ||
            !live(n)) {
          return;
        }
      }
      committed = true;
    } finally {
      if (!committed) {
        await native.invokeMethod<void>(
          'discardPersonalAttachmentDestination',
          {'token': token},
        );
      }
    }
    if (downloadDigest != null) downloadWrites[digest] = false;
    if (report) pendingReports.add(key);
    bool? ok;
    try {
      ok = await native.invokeMethod<bool>('savePersonalAttachment', {
        'token': token,
        'content': bytes,
      });
      if (ok == true && scope != null && receipt != null && live(n)) {
        await studio.confirmResearchReport(
          handle: widget.gateway.handle,
          scope: scope,
          id: receipt,
          content: utf8.decode(bytes),
        );
      }
    } catch (_) {
      if (downloadDigest == null && !report) rethrow;
      ok = false;
      // The write may already have finished. Never reuse this approval.
    }
    if (live(n)) {
      if (report && ok == true) pendingReports.remove(key);
      if (downloadDigest != null) downloadWrites[digest] = ok == true;
      message = ok == true
          ? '已另存为本机 ${ext.toUpperCase()} 文件。'
          : '保存结果未确认，请核对文件。';
      if (scope != null) {
        deliveryRecorded = true;
        message = '$message 可从原会话的任务进度核对。';
      }
    }
  }

  Widget link(PageLink item) => ListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(item.label, maxLines: 2, overflow: TextOverflow.ellipsis),
    subtitle: Text(
      item.url.toString(),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
    trailing: IconButton(
      tooltip: readingList.contains(item.url) ? '移出阅读清单' : '加入阅读清单',
      onPressed:
          busy ||
              pendingReading != null ||
              (!readingList.contains(item.url) &&
                  readingList.length >= PersonalTool.pages.limit)
          ? null
          : () => togglePage(item.url),
      icon: Icon(
        readingList.contains(item.url)
            ? Icons.playlist_add_check
            : Icons.playlist_add,
      ),
    ),
    onTap: busy ? null : () => navigate(item.url),
  );
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final deviceMode = DeviceReading.eligible(widget.device);
    final locked = busy || pendingReading != null;
    final doc = page;
    final found = doc?.find(filter.text) ?? const <int>[];
    final matches = changesOnly && delta != null
        ? found.where(delta!.added.toSet().contains).toList()
        : found;
    final size = selected.isEmpty
        ? 0
        : utf8.encode(doc!.extract(selected)).length;
    final url = Uri.tryParse(address.text.trim());
    final typedUrl = url?.hasScheme == true;
    final textUrl = url != null && permittedDownload(url);
    return AlertDialog(
      title: const Text('文档与网页'),
      content: SizedBox(
        width: 680,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (proposedPages case final proposal?) ...[
                Text('来自本条输入的 ${proposal.urls.length} 个公开地址，尚未访问。'),
                for (final target in proposal.urls) Text(target.toString()),
                FilledButton.icon(
                  key: const ValueKey('review-draft-pages'),
                  onPressed: locked || monitor != null
                      ? null
                      : () => perform((n) => reviewProposal(n, proposal)),
                  icon: const Icon(Icons.fact_check_outlined),
                  label: const Text('逐页确认并整理原文'),
                ),
              ] else if (localTask case final task?)
                Text(task.steps.join(' '))
              else if (!questionOffered && widget.studioQuestion != null)
                const Text('问题已从工作台带入。打开资料并勾选段落后可核对问题。'),
              Wrap(
                spacing: 12,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (Platform.isMacOS)
                    OutlinedButton.icon(
                      key: const ValueKey('read-file'),
                      onPressed: busy ? null : () => perform(document),
                      icon: const Icon(Icons.description_outlined),
                      label: const Text('选择本机文件'),
                    ),
                  if (Platform.isMacOS)
                    TextButton.icon(
                      onPressed: busy ? null : () => perform(editDocument),
                      icon: const Icon(Icons.note_add_outlined),
                      label: const Text('新建文档'),
                    ),
                  if (Platform.isMacOS)
                    TextButton.icon(
                      onPressed: busy ? null : () => perform(indexFiles),
                      icon: const Icon(Icons.folder_copy_outlined),
                      label: const Text('批量整理文件'),
                    ),
                  IconButton(
                    tooltip: '后退',
                    onPressed: !busy && index > 0 ? () => go(index - 1) : null,
                    icon: const Icon(Icons.arrow_back),
                  ),
                  IconButton(
                    tooltip: '前进',
                    onPressed: !busy && index + 1 < history.length
                        ? () => go(index + 1)
                        : null,
                    icon: const Icon(Icons.arrow_forward),
                  ),
                  DropdownButton<String>(
                    value: lang,
                    items: const [
                      DropdownMenuItem(value: 'zh', child: Text('中文维基百科')),
                      DropdownMenuItem(value: 'en', child: Text('英文维基百科')),
                      DropdownMenuItem(
                        value: 'python',
                        child: Text('Python 标准库'),
                      ),
                    ],
                    onChanged: busy
                        ? null
                        : (v) => setState(() {
                            lang = v!;
                            results = const [];
                          }),
                  ),
                ],
              ),
              if (Platform.isMacOS)
                const Text(
                  'PDF（最多 80 页）、DOCX、XLSX、PPTX 每份最多 8 MiB。仅提取文字，跳过公式、批注和嵌入内容。UTF-8 文本、Markdown、CSV 或 HTML 最多 512 KiB。',
                ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('reader-address'),
                controller: address,
                enabled: !busy,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: '公开关键词或 HTTPS 地址',
                  border: OutlineInputBorder(),
                ),
                onChanged: (_) => setState(() => results = const []),
              ),
              FilledButton.tonalIcon(
                onPressed: busy || address.text.trim().isEmpty
                    ? null
                    : textUrl
                    ? () => perform((n) => readText(n, url))
                    : typedUrl
                    ? () => navigate(url!)
                    : search,
                icon: const Icon(Icons.travel_explore),
                label: Text(
                  textUrl
                      ? '核对并下载文本'
                      : typedUrl
                      ? '核对并打开网页'
                      : '核对搜索请求',
                ),
              ),
              if (url != null && permittedPage(url) && !textUrl)
                TextButton.icon(
                  key: const ValueKey('reader-list-address'),
                  onPressed:
                      locked ||
                          (!readingList.contains(url) &&
                              readingList.length >= PersonalTool.pages.limit)
                      ? null
                      : () => togglePage(url),
                  icon: const Icon(Icons.playlist_add),
                  label: Text(readingList.contains(url) ? '移出阅读清单' : '加入阅读清单'),
                ),
              if (doc == null)
                Text(
                  '只读浏览，支持公开搜索表单与小型文本下载，不运行脚本或加载图片。支持 ${researchHosts.join("、")}。',
                ),
              if (preview case final file?) fileCard(file, locked),
              if (results.isNotEmpty)
                ExpansionTile(
                  initiallyExpanded: doc == null,
                  title: Text('搜索结果 · ${results.length}'),
                  children: [for (final item in results) link(item)],
                ),
              if (readingList.isNotEmpty) ...[
                const Divider(),
                Text(
                  '阅读清单 · ${readingList.length} / ${PersonalTool.pages.limit} · 逐页确认，取消后停止',
                ),
                for (final uri in readingList)
                  ListTile(
                    title: Text(uri.toString()),
                    subtitle: Text(
                      reviewedPages.containsKey(uri) ? '已核对 · 复用快照' : '待确认访问',
                    ),
                    trailing: IconButton(
                      tooltip: '移除网址',
                      onPressed: locked ? null : () => togglePage(uri),
                      icon: const Icon(Icons.close),
                    ),
                  ),
                FilledButton(
                  key: const ValueKey('reader-list-report'),
                  onPressed: locked || monitor != null
                      ? null
                      : () => perform((n) => readList(n, organize: true)),
                  child: Text(
                    reviewedPages.isEmpty
                        ? '逐页核对并整理报告'
                        : reviewedPages.length == readingList.length
                        ? '核对已读原文'
                        : '继续核对余下网页',
                  ),
                ),
                if (reviewedPages.isEmpty)
                  OutlinedButton(
                    onPressed: locked || monitor != null
                        ? null
                        : () => perform(readList),
                    child: const Text('依次核对网址'),
                  ),
              ],
              if (busy && message != null) const LinearProgressIndicator(),
              if (message != null) Text(message!),
              if (fileIndex case final catalog?)
                ExpansionTile(
                  title: const Text('本机文件索引'),
                  children: [
                    if (copies case final plan?) ...[
                      Text('整理到新目录 ${plan.directory}。按类型和摘要重命名，同格式且内容一致只复制一份。'),
                      for (final row in plan.review) Text(row),
                      const Text('原件不变。副本保留全部原始内容，包括链接、隐藏数据和元信息。授权 10 分钟有效。'),
                      FilledButton(
                        onPressed: busy
                            ? null
                            : () => perform((n) => publishCopies(n, plan)),
                        child: Text('选择目标并复制 ${plan.count} 份文件'),
                      ),
                    ],
                    SelectableText(catalog),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => perform((n) => export(n, catalog, 'md')),
                      child: const Text('另存索引 Markdown'),
                    ),
                    TextButton(
                      onPressed: busy ? null : () => setState(clearIndex),
                      child: const Text('清除索引'),
                    ),
                  ],
                ),
              if (history.where((p) => p.url == null).length >= 2)
                OutlinedButton.icon(
                  onPressed: busy ? null : () => perform(compareDocuments),
                  icon: const Icon(Icons.compare_arrows),
                  label: const Text('比较两份本机文档'),
                ),
              if (history.any((p) => p.url != null))
                OutlinedButton.icon(
                  key: const ValueKey('reader-web-brief'),
                  onPressed: locked || monitor != null
                      ? null
                      : () => perform(organizePages),
                  icon: const Icon(Icons.article_outlined),
                  label: const Text('按主题整理已打开的网页'),
                ),
              if (brief.items.isNotEmpty)
                ExpansionTile(
                  key: ValueKey(('brief', briefRevision)),
                  initiallyExpanded: briefRevision > 0,
                  title: Text('多来源报告 · ${brief.items.length} 条'),
                  children: [
                    if (brief.items.length > 1) ...[
                      const Text('核对同名指标 · 来源一致也不能证明因果关系'),
                      if (brief.findings.isEmpty)
                        const Text('证据不足，未找到可直接比较的同名指标。'),
                      for (final finding in brief.findings)
                        ListTile(
                          title: Text(finding.title),
                          subtitle: Wrap(
                            children: [
                              for (final ref in finding.citations)
                                TextButton(
                                  onPressed:
                                      locked ||
                                          brief.resolve(ref, history) == null
                                      ? null
                                      : () => perform(
                                          (n) => viewCitation(n, ref),
                                        ),
                                  child: Text(ref.label),
                                ),
                            ],
                          ),
                        ),
                    ],
                    for (final (i, note) in brief.items.indexed)
                      ExpansionTile(
                        key: ObjectKey(note),
                        title: Text(note.name),
                        subtitle: Text(
                          '段 ${note.paragraphs.map((p) => p + 1).join("、")} · 摘要 ${note.digest.substring(0, 12)}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        leading: IconButton(
                          tooltip: '移除摘录',
                          onPressed: busy
                              ? null
                              : () => setState(() => brief.remove(i)),
                          icon: const Icon(Icons.remove_circle_outline),
                        ),
                        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SelectableText(
                            '${note.source}\nSHA-256 ${note.digest}',
                          ),
                          if (note.match(history) case final snapshot?) ...[
                            const Text('原快照核对 · 相邻段落仅供查看，不随摘录导出。'),
                            SelectableText(
                              snapshot.extract([
                                for (final p in note.paragraphs) ...[
                                  if (p > 0) p - 1,
                                  p,
                                  if (p + 1 < snapshot.blocks.length) p + 1,
                                ],
                              ]),
                            ),
                          ] else ...[
                            const Text('对应的原快照已不在阅读窗口中。仅显示已收录的摘录。'),
                            SelectableText(note.evidence),
                          ],
                        ],
                      ),
                    SelectableText(brief.render()),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => perform(
                              (n) =>
                                  export(n, brief.render(), 'md', report: true),
                            ),
                      child: const Text('另存报告 Markdown'),
                    ),
                    if (Platform.isMacOS) ...[
                      const Text('按上方摘录生成新文件，内容仅作为文字，不含外链、公式或宏。'),
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final fmt in const {
                            'docx': 'Word',
                            'xlsx': 'Excel',
                            'pptx': 'PowerPoint',
                            'pdf': 'PDF',
                          }.entries)
                            OutlinedButton(
                              onPressed: busy
                                  ? null
                                  : () => perform(
                                      (n) => export(
                                        n,
                                        brief.office(),
                                        fmt.key,
                                        report: true,
                                      ),
                                    ),
                              child: Text(fmt.value),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              if (doc != null) ...[
                const Divider(height: 28),
                if (doc.url != null) ...[
                  if (monitor case final plan?) ...[
                    if (plan.maximum > 1)
                      Text(
                        '${plan.condition}即停止 · 已发起 ${plan.count}/${plan.maximum} 次 · 每 ${plan.minutes} 分钟一次',
                      ),
                    TextButton(
                      onPressed: stopWatching,
                      child: Text(
                        plan.running
                            ? '停止当前读取与后续复查'
                            : plan.maximum == 1
                            ? '取消 ${plan.label} 的单次复查'
                            : '取消连续复查 · 下次 ${plan.label}',
                      ),
                    ),
                  ] else if (comparison case final change?) ...[
                    Text(
                      '${change.keyword.isEmpty ? "正文" : "关注词「${change.keyword}」"} · 新增 ${change.additions.length} 段 · 移除 ${change.removals.length} 段${change.delta.partial ? " · 仅比较截取范围" : ""}',
                    ),
                    for (final entry in {
                      '新增内容': change.additions,
                      '旧版移除内容': change.removals,
                    }.entries)
                      if (entry.value.isNotEmpty)
                        ExpansionTile(
                          title: Text(entry.key),
                          children: [
                            for (final text in entry.value.take(12))
                              SelectableText(text),
                            if (entry.value.length > 12)
                              const Text('仅预览前 12 段。打开新快照后可查看完整差异。'),
                          ],
                        ),
                    Wrap(
                      spacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: locked
                              ? null
                              : () => setState(() => applyComparison(change)),
                          child: Text(
                            selected.isNotEmpty ||
                                    question.text.isNotEmpty ||
                                    result != null
                                ? '清空当前选段和问答，打开新快照'
                                : '打开新快照',
                          ),
                        ),
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => setState(() {
                                  comparison = null;
                                  message = '已保留当前快照。';
                                }),
                          child: const Text('保留当前快照'),
                        ),
                      ],
                    ),
                  ] else ...[
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          onPressed: locked
                              ? null
                              : () => perform((n) => reviewCheck(n, doc, 0)),
                          child: const Text('复查网页变化'),
                        ),
                        PopupMenuButton<({int minutes, bool repeat})>(
                          enabled: !locked,
                          onSelected: (rule) => perform(
                            (n) => reviewCheck(
                              n,
                              doc,
                              rule.minutes,
                              repeat: rule.repeat,
                            ),
                          ),
                          itemBuilder: (_) => [
                            for (final m in [5, 15])
                              PopupMenuItem(
                                value: (minutes: m, repeat: false),
                                child: Text('$m 分钟后复查一次'),
                              ),
                            for (final m in [5, 15])
                              PopupMenuItem(
                                value: (minutes: m, repeat: true),
                                child: Text('每 $m 分钟复查，最多 3 次'),
                              ),
                          ],
                          child: const Padding(
                            padding: EdgeInsets.all(12),
                            child: Text('定时复查'),
                          ),
                        ),
                      ],
                    ),
                    const Text('连续复查只在前台运行。可先在下方查找框填写关注词，匹配段落有增减即停。'),
                  ],
                  if (delta case final diff?) ...[
                    Text(
                      '新增 ${diff.added.length} 段 · 移除 ${diff.removed.length} 段${diff.partial ? " · 仅比较截取范围" : ""}',
                    ),
                    if (diff.added.isNotEmpty)
                      FilterChip(
                        label: const Text('仅看新增段落'),
                        selected: changesOnly,
                        onSelected: locked
                            ? null
                            : (v) => setState(() {
                                changesOnly = v;
                                selected.clear();
                                result = null;
                                limit = 12;
                              }),
                      ),
                    if (diff.removed.isNotEmpty)
                      ExpansionTile(
                        title: const Text('旧版移除内容'),
                        children: [
                          for (final line in diff.removed.take(20)) Text(line),
                          if (diff.removed.length > 20)
                            const Text('仅列出前 20 段，可后退查看旧版快照。'),
                        ],
                      ),
                  ],
                ],
                if (doc.tableWarning case final warning?)
                  Text('无法汇总，仍可阅读原文。$warning'),
                if (doc.sheet case final sheet?)
                  SheetView(
                    key: ObjectKey(sheet),
                    sheet: sheet,
                    busy: busy,
                    onExport: (text) => perform((n) => export(n, text, 'csv')),
                    onWorkbook: (rows) => perform(
                      (n) => export(
                        n,
                        CsvSheet.analysisPayload(rows, doc.digest),
                        'xlsx',
                        report: true,
                      ),
                    ),
                  ),
                Text(doc.name, style: theme.textTheme.titleMedium),
                SelectableText(
                  '${doc.url ?? "本机导入"} · 快照 ${doc.digest.substring(0, 12)}',
                ),
                if (Platform.isMacOS && doc.url == null && !doc.truncated)
                  TextButton.icon(
                    onPressed: busy
                        ? null
                        : () => perform((n) => editDocument(n, doc)),
                    icon: const Icon(Icons.edit_note),
                    label: const Text('编辑文字副本'),
                  ),
                if (doc.truncated) const Text('只展示前 600 段、最多 320,000 字节。'),
                TextField(
                  key: const ValueKey('reader-find'),
                  enabled: !busy,
                  controller: filter,
                  decoration: const InputDecoration(labelText: '在当前快照中查找'),
                  onChanged: (_) => setState(() => limit = 12),
                ),
                Text(
                  '${matches.length} 段匹配 · 已选 ${selected.length} 段 · $size 字节',
                ),
                if (history.where((p) => p.url != null).length >= 2)
                  ExpansionTile(
                    title: const Text('最近的网页快照 · 本机查找'),
                    children: [
                      for (final (i, entry) in history.indexed)
                        if (entry.url != null)
                          ListTile(
                            selected: i == index,
                            title: Text(
                              '${entry.name} · ${entry.find(filter.text).length} 段匹配',
                            ),
                            subtitle: Text(entry.url.toString()),
                            onTap: busy || i == index
                                ? null
                                : () {
                                    final term = filter.text;
                                    go(i);
                                    filter.text = term;
                                  },
                          ),
                    ],
                  ),
                if (filter.text.trim().isNotEmpty && matches.isNotEmpty)
                  TextButton(
                    onPressed: locked
                        ? null
                        : () => setState(() {
                            selected.clear();
                            for (final i in matches) {
                              if (utf8
                                      .encode(doc.extract([...selected, i]))
                                      .length <=
                                  1700) {
                                selected.add(i);
                              }
                              if (selected.length >= 5) break;
                            }
                            result = null;
                          }),
                    child: const Text('选取匹配段落 · 最多 5 段'),
                  ),
                for (final i in matches.take(limit))
                  CheckboxListTile(
                    key: ValueKey('paragraph-$i'),
                    contentPadding: EdgeInsets.zero,
                    title: Text('[段 ${i + 1}] ${doc.blocks[i]}'),
                    value: selected.contains(i),
                    onChanged: locked
                        ? null
                        : (on) => setState(() {
                            if (on == true) {
                              selected.add(i);
                            } else {
                              selected.remove(i);
                            }
                            result = null;
                          }),
                  ),
                if (matches.length > limit)
                  TextButton(
                    onPressed: busy ? null : () => setState(() => limit += 12),
                    child: const Text('显示更多段落'),
                  ),
                if (doc.searchForm case final form?)
                  sitePanel(doc, form, locked),
                if (doc.downloads.isNotEmpty)
                  ExpansionTile(
                    title: Text('可下载的文本 · ${doc.downloads.length}'),
                    children: [
                      for (final item in doc.downloads)
                        ListTile(
                          leading: const Icon(Icons.file_download_outlined),
                          title: Text(item.label),
                          subtitle: Text(item.url.toString()),
                          onTap: locked
                              ? null
                              : () => perform(
                                  (n) => readText(n, item.url, source: doc),
                                ),
                        ),
                    ],
                  ),
                if (doc.links.isNotEmpty)
                  ExpansionTile(
                    title: Text('可访问的页面链接 · ${doc.links.length}'),
                    children: doc.links.map(link).toList(),
                  ),
                if (selected.isNotEmpty) ...[
                  const Divider(),
                  TextField(
                    key: const ValueKey('reader-question'),
                    controller: question,
                    enabled: !locked,
                    maxLines: 3,
                    minLines: 1,
                    decoration: const InputDecoration(labelText: '根据所选资料提问'),
                    onChanged: (_) => setState(() => result = null),
                  ),
                  if (deviceMode) ...[
                    Text('自有设备 · Qwen3.5 9B · ${widget.device!.endpoint}'),
                    if (size > 1700) const Text('所选段落超过 1,700 字节，请减少选择。'),
                    if (pendingReading case final pending?) ...[
                      SelectableText('设备任务 · ${pending.review.reviewId}'),
                      if (busy)
                        TextButton(
                          onPressed: () => setState(() {
                            ++epoch;
                            busy = false;
                            message = '已停止等待。设备任务可能仍在运行，可查询原任务。';
                          }),
                          child: const Text('停止等待'),
                        )
                      else
                        Wrap(
                          children: [
                            FilledButton(
                              onPressed: () => perform(syncDevice),
                              child: const Text('查询设备原任务'),
                            ),
                            TextButton(
                              onPressed: () => setState(() {
                                pendingReading = null;
                                message = '已离开本次提问。设备上的任务可在自有设备中查看或清除。';
                              }),
                              child: const Text('离开本次提问'),
                            ),
                          ],
                        ),
                    ] else ...[
                      const Text('只分析当前勾选的段落和问题。预览不发送，确认后调用一次。'),
                      FilledButton(
                        key: const ValueKey('reading-device-preview'),
                        onPressed:
                            busy || size > 1700 || question.text.trim().isEmpty
                            ? null
                            : () => perform(analyzeDevice),
                        child: const Text('预览发给 9B 的选段'),
                      ),
                    ],
                  ] else ...[
                    if (widget.gateway.codexPreview)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('使用本机 Codex'),
                        value: codex,
                        onChanged: busy
                            ? null
                            : (v) => setState(() {
                                codex = v;
                                result = null;
                              }),
                      ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(explore ? '允许在当前快照内查找' : '允许模型在当前快照中再查找一次'),
                      subtitle: Text(
                        explore
                            ? '仅在本机读取本次快照，不访问其他文件或网页。'
                            : '可追加一个匹配段落。最多两次本机推理，每次上限 256 tokens。不访问其他文件或网页。',
                      ),
                      value: allowFind,
                      onChanged: busy
                          ? null
                          : (v) => setState(() {
                              allowFind = v;
                              if (!v) explore = false;
                              result = null;
                            }),
                    ),
                    if (allowFind)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        key: const ValueKey('research-explore'),
                        title: const Text('多步查证'),
                        subtitle: const Text(
                          '允许模型查词、统计匹配段数、阅读相邻段落。最多三次操作、四次本机推理，每次上限 256 tokens。',
                        ),
                        value: explore,
                        onChanged: busy
                            ? null
                            : (v) => setState(() {
                                explore = v;
                                result = null;
                              }),
                      ),
                    if (widget.model == null)
                      const Text('如需提问，请在会话中选择本机通用模型或自有 9B 设备。'),
                    if (size > 1700) const Text('提问的选段上限为 1700 字节。'),
                    FilledButton(
                      onPressed:
                          busy ||
                              size > 1700 ||
                              question.text.trim().isEmpty ||
                              widget.model == null
                          ? null
                          : () => perform(analyze),
                      child: const Text('在本机分析'),
                    ),
                  ],
                  if (result case final report?) ...[
                    Text('${report.origin} · 待核实'),
                    if (report.steps.isNotEmpty) Text(report.steps.join(' → ')),
                    if (report.search != null) Text('追加查找：${report.search}'),
                    Text(
                      '本次依据 · ${report.sources.map((i) => "段 ${i + 1}").join("、")}',
                    ),
                    StudioMarkdown(report.answer),
                  ],
                  if (Platform.isMacOS)
                    TextButton.icon(
                      onPressed: busy ? null : () => perform(collect),
                      icon: const Icon(Icons.playlist_add),
                      label: const Text('加入多来源报告'),
                    ),
                  if (Platform.isMacOS)
                    TextButton(
                      onPressed: busy ? null : () => perform(save),
                      child: Text(result == null ? '另存所选段落' : '另存回答与依据'),
                    ),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (doc != null ||
            preview != null ||
            readingList.isNotEmpty ||
            results.isNotEmpty ||
            fileIndex != null)
          TextButton(
            onPressed: busy ? null : () => setState(clear),
            child: const Text('清空快照'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(busy ? '停止等待并关闭' : '关闭'),
        ),
        if (deliveryRecorded && !locked)
          FilledButton(
            key: const ValueKey('research-return'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('返回原会话查看交付'),
          ),
      ],
    );
  }
}
