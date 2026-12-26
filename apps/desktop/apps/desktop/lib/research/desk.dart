import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../chat_gateway.dart';
import '../studio_markdown.dart';
import 'analysis.dart';
import 'reader.dart';
import 'report.dart';
import 'sheet_view.dart';

class ResearchDesk extends StatefulWidget {
  const ResearchDesk({
    super.key,
    required this.gateway,
    required this.model,
    required this.current,
    this.client,
    this.now = DateTime.now,
  });
  final ChatGateway gateway;
  final String? model;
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
      filter = TextEditingController(),
      question = TextEditingController();
  final history = <ReadingPage>[];
  final readingList = <Uri>{};
  final brief = ResearchReport();
  String? fileIndex;
  int index = -1, epoch = 0, limit = 12;
  ReadingPage? get page => index < 0 ? null : history[index];
  List<PageLink> results = const [];
  final selected = <int>{};
  String lang = 'zh';
  String? message;
  bool busy = false, allowFind = false, explore = false, codex = false;
  ReadingSession? session;
  ResearchAnswer? result;
  Timer? poll, scheduled;
  ReadingDelta? delta;
  bool changesOnly = false;
  String? due;

  DialogRoute<bool>? approval;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    poll = Timer.periodic(const Duration(seconds: 2), (_) {
      if (mounted && !widget.current()) {
        setState(clear);
      }
    });
  }

  bool live(int n) => mounted && epoch == n && widget.current();
  void cancelCheck() {
    scheduled?.cancel();
    scheduled = null;
    due = null;
  }

  void resetPage() {
    cancelCheck();
    delta = null;
    changesOnly = false;
    session?.cancel();
    session = null;
    selected.clear();
    filter.clear();
    question.clear();
    limit = 12;
    allowFind = false;
    explore = false;
    result = null;
  }

  void clear() {
    ++epoch;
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
    readingList.clear();
    brief.clear();
    fileIndex = null;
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
    filter.dispose();
    question.dispose();
    super.dispose();
  }

  void showPage(ReadingPage value) {
    resetPage();
    history.removeRange(index + 1, history.length);
    history.add(value);
    if (history.length > 6) history.removeAt(0);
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

  Future<bool> allow(Uri url, String title) async {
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
            child: const Text('仅允许此次访问'),
          ),
        ],
      ),
    );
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
    if (live(n)) {
      message = null;
      showPage(value);
    }
  });
  Future<void> checkPage(int n, ReadingPage source) async {
    if (!live(n) || !identical(page, source)) return;
    final url = source.url;
    if (url == null || !permittedPage(url)) return;
    final refreshed = await client.open(url);
    if (!live(n) || !identical(page, source)) return;
    final diff = ReadingDelta(source, refreshed);
    setState(() {
      showPage(refreshed);
      delta = diff;
      message = diff.added.isEmpty && diff.removed.isEmpty
          ? '本次读取的正文段落没有增减。'
          : '复查完成。旧版可从后退按钮查看。';
    });
  }

  Future<void> reviewCheck(int n, ReadingPage source, int minutes) async {
    final url = source.url;
    if (!live(n) ||
        url == null ||
        !permittedPage(url) ||
        !identical(page, source) ||
        !const {0, 5, 15}.contains(minutes)) {
      return;
    }
    final title = minutes == 0 ? '重新访问并比较正文' : '$minutes 分钟后仅复查一次，切页或失焦取消';
    if (!await allow(url, title) || !live(n) || !identical(page, source)) {
      return;
    }
    cancelCheck();
    if (minutes == 0) return checkPage(n, source);
    final delay = Duration(minutes: minutes);
    final when = widget.now().add(delay);
    final watch = Stopwatch()..start();
    due = when.toLocal().toIso8601String().substring(11, 16);
    scheduled = Timer(delay, () {
      if (!mounted) return;
      setState(cancelCheck);
      if (!widget.current() ||
          !identical(page, source) ||
          busy ||
          watch.elapsed > delay + const Duration(seconds: 30) ||
          widget.now().difference(when).abs() > const Duration(seconds: 30) ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        setState(() => message = '复查条件已变化，已取消本次访问。');
        return;
      }
      unawaited(perform((ticket) => checkPage(ticket, source)));
    });
  }

  Future<void> readList(int n) async {
    final selected = readingList.toList();
    await readSelection(
      selected,
      client: client,
      current: () => live(n),
      allow: (uri, i) => allow(uri, '阅读清单 · $i / ${selected.length}'),
      receive: (value) => setState(() {
        readingList.remove(value.url);
        showPage(value);
        message = '已读取 ${selected.length - readingList.length} 页，可在最近的网页快照中查找。';
      }),
    );
  }

  Future<void> search() => perform((n) async {
    final text = address.text.trim();
    final language = lang;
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
    if (live(n)) showPage(value);
  }

  Future<void> analyze(int n) async {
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
    if (!live(n) || records == null) return;
    final content = await Isolate.run(() => ResearchReport.index(records));
    if (live(n)) fileIndex = content;
  }

  Future<void> collect(int n) async {
    final doc = page!;
    final analysis = result;
    if (!live(n)) return;
    brief.add(
      ResearchNote(
        doc,
        analysis?.sources ?? selected.toList(),
        answer: analysis?.answer,
        question: analysis == null ? null : question.text,
      ),
    );
    message = '已加入报告 · 共 ${brief.items.length} 条。';
  }

  Future<void> save(int n) async {
    final value = page!;
    final body = result == null
        ? value.extract(selected)
        : '${value.extract(result!.sources)}\n\n本机分析（请核实）\n${result!.answer}';
    final bytes = Uint8List.fromList(
      utf8.encode(
        '${value.name}\n${value.url ?? "本机文件"}\nSHA-256 ${value.digest}\n\n$body',
      ),
    );
    await saveBytes(n, bytes, 'txt');
  }

  Future<void> export(int n, String text, String ext) =>
      saveBytes(n, Uint8List.fromList(utf8.encode(text)), ext);
  Future<void> saveBytes(int n, Uint8List bytes, String ext) async {
    if (!live(n)) return;
    final bound = const {'docx', 'xlsx', 'pptx', 'pdf'}.contains(ext)
        ? 192 * 1024
        : 65536;
    if (bytes.length > bound) throw const FormatException('导出内容过大，请减少选段。');
    final token = await native.invokeMethod<String>(
      ext == 'txt'
          ? 'choosePersonalAttachmentDestination'
          : 'chooseResearchDestination',
      {'extension': ext, 'sha256': sha256.convert(bytes).toString()},
    );
    if (token == null) return;
    if (!live(n)) {
      await native.invokeMethod<void>('discardPersonalAttachmentDestination', {
        'token': token,
      });
      return;
    }
    final ok = await native.invokeMethod<bool>('savePersonalAttachment', {
      'token': token,
      'content': bytes,
    });
    if (live(n)) {
      message = ok == true
          ? '已另存为本机 ${ext.toUpperCase()} 文件。'
          : '保存结果未确认，请核对文件。';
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
          busy || (!readingList.contains(item.url) && readingList.length >= 3)
          ? null
          : () => setState(() {
              if (!readingList.remove(item.url)) readingList.add(item.url);
            }),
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
    return AlertDialog(
      title: const Text('文档与网页'),
      content: SizedBox(
        width: 680,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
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
                    : typedUrl
                    ? () => navigate(url!)
                    : search,
                icon: const Icon(Icons.travel_explore),
                label: Text(typedUrl ? '核对并打开网页' : '核对搜索请求'),
              ),
              if (doc == null)
                Text('只读浏览，不运行脚本、不加载图片或表单。支持 ${researchHosts.join("、")}。'),
              if (results.isNotEmpty)
                ExpansionTile(
                  initiallyExpanded: doc == null,
                  title: Text('搜索结果 · ${results.length}'),
                  children: [for (final item in results) link(item)],
                ),
              if (readingList.isNotEmpty) ...[
                const Divider(),
                Text('阅读清单 · ${readingList.length} / 3 · 逐页确认，取消后停止'),
                for (final uri in readingList)
                  ListTile(
                    title: Text(uri.toString()),
                    trailing: IconButton(
                      tooltip: '移除网址',
                      onPressed: busy
                          ? null
                          : () => setState(() => readingList.remove(uri)),
                      icon: const Icon(Icons.close),
                    ),
                  ),
                OutlinedButton(
                  onPressed: busy ? null : () => perform(readList),
                  child: const Text('依次核对网址'),
                ),
              ],
              if (busy && message != null) const LinearProgressIndicator(),
              if (message != null) Text(message!),
              if (fileIndex case final catalog?)
                ExpansionTile(
                  title: const Text('本机文件索引'),
                  children: [
                    SelectableText(catalog),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => perform((n) => export(n, catalog, 'md')),
                      child: const Text('另存索引 Markdown'),
                    ),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => setState(() => fileIndex = null),
                      child: const Text('清除索引'),
                    ),
                  ],
                ),
              if (brief.items.isNotEmpty)
                ExpansionTile(
                  title: Text('多来源报告 · ${brief.items.length} 条'),
                  children: [
                    for (final (i, note) in brief.items.indexed)
                      ListTile(
                        title: Text(note.name),
                        subtitle: Text(
                          note.evidence,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: IconButton(
                          tooltip: '移除摘录',
                          onPressed: busy
                              ? null
                              : () => setState(() => brief.remove(i)),
                          icon: const Icon(Icons.remove_circle_outline),
                        ),
                      ),
                    SelectableText(brief.render()),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () =>
                                perform((n) => export(n, brief.render(), 'md')),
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
                                      (n) => export(n, brief.office(), fmt.key),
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
                  if (scheduled != null)
                    TextButton(
                      onPressed: () => setState(cancelCheck),
                      child: Text('取消 $due 的单次复查'),
                    )
                  else
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => perform((n) => reviewCheck(n, doc, 0)),
                          child: const Text('复查网页变化'),
                        ),
                        PopupMenuButton<int>(
                          enabled: !busy,
                          onSelected: (minutes) =>
                              perform((n) => reviewCheck(n, doc, minutes)),
                          itemBuilder: (_) => [
                            for (final m in [5, 15])
                              PopupMenuItem(
                                value: m,
                                child: Text('$m 分钟后复查一次'),
                              ),
                          ],
                          child: const Padding(
                            padding: EdgeInsets.all(12),
                            child: Text('定时复查'),
                          ),
                        ),
                      ],
                    ),
                  if (delta case final diff?) ...[
                    Text(
                      '新增 ${diff.added.length} 段 · 移除 ${diff.removed.length} 段${diff.partial ? " · 仅比较截取范围" : ""}',
                    ),
                    if (diff.added.isNotEmpty)
                      FilterChip(
                        label: const Text('仅看新增段落'),
                        selected: changesOnly,
                        onSelected: busy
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
                  ),
                Text(doc.name, style: theme.textTheme.titleMedium),
                SelectableText(
                  '${doc.url ?? "本机导入"} · 快照 ${doc.digest.substring(0, 12)}',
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
                    onPressed: busy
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
                    onChanged: busy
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
                    enabled: !busy,
                    maxLines: 3,
                    minLines: 1,
                    decoration: const InputDecoration(labelText: '根据所选资料提问'),
                    onChanged: (_) => setState(() => result = null),
                  ),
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
                  if (widget.model == null) const Text('如需提问，请先选择本机模型。'),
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
                  if (result case final report?) ...[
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
      ],
    );
  }
}
