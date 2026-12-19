import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'src/rust/api/repository.dart';
import 'src/rust/api/host.dart' show BridgeError;

enum RepositorySite {
  github('GitHub', 'api.github.com', 'list_repositories', 'pull_request'),
  gitlab('GitLab', 'gitlab.com', 'list_projects', 'merge_request');

  const RepositorySite(
    this.label,
    this.domain,
    this.inventory,
    this.reviewKind,
  );
  final String label, domain, inventory, reviewKind;
  String get listReviews => 'list_${reviewKind}s';
  String get readReview => 'read_$reviewKind';
  Map<String, String> get actions => {
    inventory: this == gitlab ? '查看所选项目' : '查看所选仓库',
    'read_file': '读取文本文件',
    'list_issues': '浏览开放的问题',
    'read_issue': '按编号读取问题',
    listReviews: '浏览开放的合并请求',
    readReview: '按编号读取合并请求',
  };
}

String _describe(Object error) =>
    switch (error is BridgeError ? error.code : '') {
      'REPOSITORY_INVALID' => '请核对仓库名、文件路径、版本或编号。每次仅可读取一个目标。',
      'REPOSITORY_STALE' => '本次许可已失效，请重新核对。',
      'REPOSITORY_SCHEMA' => '返回内容与所选资源或格式不匹配，已拒绝显示。',
      'REPOSITORY_TOKEN' => '令牌格式与所选服务不匹配。请使用该平台的只读令牌。',
      'REPOSITORY_DENIED' => '访问被拒绝。请检查令牌有效期和所选仓库的权限。',
      'REPOSITORY_RATE' => '服务已限制请求频率，请稍后手动重试。',
      'REPOSITORY_MISSING' || 'REPOSITORY_OBJECT' => '仓库、版本或对象不存在，或当前没有读取权限。',
      'REPOSITORY_IS_PULL' => '此编号属于合并请求，请改用“按编号读取合并请求”。',
      'REPOSITORY_REDIRECT' => '服务要求跳转，已停止。请核对仓库是否改名或迁移。',
      'REPOSITORY_FILE' => '仅支持 UTF-8 普通文本文件。无法读取链接、子模块或二进制文件。',
      'REPOSITORY_LIMIT' => '内容超过本次读取上限，请选择较小的对象。',
      'REPOSITORY_CONNECT_TIMEOUT' => '建立安全连接时超时。请检查网络，重新核对后再试。',
      'REPOSITORY_TIMEOUT' => '读取超时，已停止等待。没有自动重试。',
      'REPOSITORY_NETWORK' => '无法连接仓库服务，请检查网络。',
      'REPOSITORY_SERVICE' => '仓库服务暂时未能完成读取。',
      _ => '未能核对结果，本次操作已停止。',
    };

class RepositoryReader extends StatefulWidget {
  const RepositoryReader({
    super.key,
    required this.gateway,
    required this.site,
    this.verifyProject,
  });
  final RepositorySite site;
  final Future<bool> Function()? verifyProject;
  final ChatGateway gateway;
  @override
  State<RepositoryReader> createState() => _RepositoryReaderState();
}

class _RepositoryReaderState extends State<RepositoryReader>
    with WidgetsBindingObserver {
  final repositories = TextEditingController();
  final target = TextEditingController();
  final revision = TextEditingController(text: 'HEAD');
  final credential = TextEditingController();
  final scroll = ScrollController();
  RepositorySite get site => widget.site;
  bool get lab => site == RepositorySite.gitlab;
  late String action = site.inventory;
  bool authenticated = false;
  int page = 1;
  int generation = 0;
  RepositoryReadReview? preview;
  RepositoryReadResult? result;
  String? busy, notice, summary, request;
  bool showExcerpt = false, attempted = false;
  Timer? expiry, scopeWatch;
  bool expired = false;
  late ChatGateway gateway;
  String get handle => gateway.handle;
  bool live(int n) => mounted && !expired && generation == n;
  bool get file => action == 'read_file';
  bool get issues => action == 'list_issues';
  bool get listing => issues || action == site.listReviews;

  @override
  void initState() {
    super.initState();
    gateway = widget.gateway;
    WidgetsBinding.instance.addObserver(this);
    watchProject();
  }

  Future<bool> checkProject() async {
    final verify = widget.verifyProject;
    if (!mounted || expired) return false;
    if (verify == null) return true;
    bool ok = false;
    try {
      ok = await verify();
    } catch (_) {}
    if (!mounted || expired) return false;
    if (!ok) {
      scopeWatch?.cancel();
      setState(() {
        expired = true;
        clear(wipe: true);
      });
    }
    return ok;
  }

  void watchProject() {
    if (widget.verifyProject == null || expired) return;
    scopeWatch = Timer(const Duration(seconds: 2), () async {
      if (await checkProject() && mounted) watchProject();
    });
  }

  @override
  void didUpdateWidget(covariant RepositoryReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.site != oldWidget.site ||
        oldWidget.gateway.handle != widget.gateway.handle) {
      clear(wipe: true);
      action = site.inventory;
    }
    gateway = widget.gateway;
  }

  Future<void> release(
    ChatGateway owner,
    int n,
    String id,
    String? chat,
  ) async {
    try {
      await Future.wait([
        discardRepositoryRead(handle: owner.handle, id: id),
        if (chat != null) owner.cancelLocal(chat),
      ]);
    } catch (_) {
      if (live(n) && handle == owner.handle && preview == null) {
        setState(() => notice = '已收起内容，未能确认后台任务是否结束。');
      }
    }
  }

  void clear({bool wipe = false}) {
    generation++;
    expiry?.cancel();
    final id = preview?.id;
    if (id != null) unawaited(release(gateway, generation, id, request));
    credential.clear();
    preview = null;
    result = null;
    request = null;
    summary = null;
    busy = null;
    notice = null;
    attempted = false;
    showExcerpt = false;
    if (wipe) {
      target.clear();
      repositories.clear();
      revision.text = 'HEAD';
      page = 1;
      authenticated = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        clear(wipe: true);
        notice = '已清空本次许可、凭据和内容。';
      });
    }
  }

  @override
  void dispose() {
    scopeWatch?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    clear();
    for (final c in [repositories, target, revision, credential]) {
      c.dispose();
    }
    scroll.dispose();
    super.dispose();
  }

  void limit(int n) {
    expiry?.cancel();
    expiry = Timer(const Duration(minutes: 2), () {
      if (live(n)) {
        setState(() {
          clear(wipe: true);
          notice = '已到两分钟期限，内容与本次许可已清空。';
        });
      }
    });
  }

  void start() {
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  Future<void> review() async {
    if (busy != null || preview != null) return;
    // A host switch invalidates the UI, but the old host still owns the permit.
    final owner = gateway;
    final n = ++generation;
    setState(() {
      busy = '正在本机核对读取范围…';
      notice = null;
    });
    try {
      final scope = repositories.text
          .split('\n')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      final object = action.startsWith('read_') ? target.text.trim() : '';
      final ref = file ? revision.text.trim() : '';
      final checked = await reviewRepositoryReadV2(
        handle: owner.handle,
        request: RepositoryReadRequest(
          provider: site.name,
          repositories: scope,
          action: action,
          target: object,
          revision: ref,
          page: page,
          authenticated: authenticated,
        ),
      );
      if (!live(n)) {
        await release(owner, n, checked.id, null);
        return;
      }
      if (checked.provider != site.name ||
          checked.action != action ||
          checked.target != object ||
          checked.revision != ref ||
          checked.page != page ||
          checked.authenticated != authenticated ||
          !listEquals(checked.repositories, scope)) {
        await release(owner, n, checked.id, null);
        throw const FormatException();
      }
      setState(() => preview = checked);
      limit(n);
    } catch (error) {
      if (live(n)) setState(() => notice = _describe(error));
    } finally {
      if (live(n)) {
        setState(() => busy = null);
        start();
      }
    }
  }

  Future<void> confirm() async {
    if (busy != null || preview == null || result != null) return;
    final p = preview!;
    final n = generation;
    setState(() {
      busy = '正在向 ${site.label} 读取已确认的内容…';
      notice = null;
    });
    try {
      if (!await checkProject() || !live(n) || p != preview) return;
      final pending = confirmRepositoryRead(
        handle: handle,
        id: p.id,
        digest: p.digest,
        credential: p.authenticated ? credential.text : null,
      );
      credential.clear();
      final data = await pending;
      if (!live(n) || !await checkProject() || !live(n)) return;
      if (data.id != p.id ||
          data.provider != site.name ||
          data.requests < 1 ||
          data.requests > p.maxRequests ||
          data.records.any((row) => !p.repositories.contains(row.repository))) {
        throw const FormatException();
      }
      setState(() => result = data);
      limit(n);
    } catch (error) {
      if (live(n)) {
        setState(() {
          clear();
          notice = _describe(error);
        });
      }
    } finally {
      if (live(n)) setState(() => busy = null);
      if (live(n)) start();
    }
  }

  Future<void> summarize() async {
    final data = result;
    if (data == null || busy != null || !showExcerpt || attempted) return;
    final owner = gateway;
    final n = generation;
    setState(() {
      busy = '正在用本机模型整理选段…';
      notice = null;
    });
    try {
      if (!await checkProject() || !live(n)) return;
      final model = await owner.localModel();
      if (!live(n)) return;
      final task = await owner.prepareLocal();
      if (!live(n)) {
        await owner.cancelLocal(task);
        return;
      }
      request = task;
      attempted = true;
      final answer = await summarizeRepositoryRead(
        handle: owner.handle,
        id: data.id,
        excerpt: data.excerpt,
        requestId: task,
        modelId: model.modelId,
      );
      if (live(n) && await checkProject() && live(n)) {
        setState(() => summary = answer);
      }
    } catch (_) {
      if (live(n)) {
        setState(
          () => notice = attempted
              ? '本次摘要未完成，未自动重试。请重新读取后再试。'
              : '请先启动本机通用模型。没有把内容发送到其他设备。',
        );
      }
    } finally {
      if (live(n)) {
        setState(() {
          busy = null;
          request = null;
        });
        start();
      }
    }
  }

  Widget form() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('只读取你指定的仓库，不搜索账号下的其他项目。核对后才会连接 ${site.domain}。'),
      const SizedBox(height: 16),
      DropdownButtonFormField<String>(
        key: ValueKey('repository-action-$action'),
        initialValue: action,
        isExpanded: true,
        decoration: const InputDecoration(
          labelText: '读取操作',
          border: OutlineInputBorder(),
        ),
        items: [
          for (final a in site.actions.entries)
            DropdownMenuItem(value: a.key, child: Text(a.value)),
        ],
        onChanged: busy != null
            ? null
            : (value) {
                if (value != null) {
                  setState(() {
                    action = value;
                    page = 1;
                    target.clear();
                    notice = null;
                  });
                }
              },
      ),
      const SizedBox(height: 12),
      TextField(
        controller: repositories,
        key: const ValueKey('repository-repos'),
        readOnly: busy != null,
        enableSuggestions: false,
        autocorrect: false,
        minLines: 1,
        maxLines: action == site.inventory ? 5 : 1,
        onChanged: (_) {
          if (page != 1) setState(() => page = 1);
        },
        decoration: InputDecoration(
          labelText: lab ? 'GitLab.com 项目路径' : '所有者/仓库',
          hintText: lab ? 'namespace/project' : 'owner/project',
          helperText: action == site.inventory ? '一次最多五个，每行一个。' : '仅填写一个仓库。',
          border: const OutlineInputBorder(),
        ),
      ),
      if (file) ...[
        const SizedBox(height: 12),
        TextField(
          controller: revision,
          key: const ValueKey('repository-ref'),
          readOnly: busy != null,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: '版本',
            helperText: '默认 HEAD，也可填简单分支名或 Git 对象编号。',
            border: OutlineInputBorder(),
          ),
        ),
      ],
      if (action.startsWith('read_')) ...[
        const SizedBox(height: 12),
        TextField(
          controller: target,
          key: const ValueKey('repository-target'),
          readOnly: busy != null,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: file
                ? '文件相对路径'
                : lab
                ? '项目内编号（IID）'
                : '编号',
            hintText: file ? 'docs/README.md' : '123',
            helperText: file ? '最多八层，限 32 KiB 以内的 UTF-8 普通文件。' : null,
            border: const OutlineInputBorder(),
          ),
        ),
      ],
      if (listing) Text('第 $page 页 · 每页最多 10 条'),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: authenticated,
        title: Text(lab ? '本次使用 GitLab 访问令牌' : '本次使用细粒度访问令牌'),
        subtitle: const Text('公开仓库可匿名读取。令牌仅在确认页输入，不保存。'),
        onChanged: busy != null
            ? null
            : (v) => setState(() => authenticated = v),
      ),
      FilledButton(
        key: const ValueKey('repository-review'),
        onPressed: busy == null ? review : null,
        child: const Text('核对读取范围'),
      ),
    ],
  );

  Widget consent(RepositoryReadReview p) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        site.actions[p.action]!,
        style: Theme.of(context).textTheme.titleMedium,
      ),
      for (final name in p.repositories) Text(name),
      if (p.target.isNotEmpty) SelectableText(p.target),
      if (p.revision.isNotEmpty) Text('版本 ${p.revision}'),
      if (listing) Text('第 ${p.page} 页 · 每页最多 10 条'),
      const Divider(height: 24),
      Text(
        '向 ${site.domain} 发送以上目标，最多 ${p.maxRequests} 次只读 GET 请求。不附带会话、记忆或本机文件。',
      ),
      if (file)
        Text(
          lab
              ? '核对指定项目，并在同一提交中检查文件摘要和目录记录，拒绝链接和子模块。'
              : '逐层读取目录元数据以核对文件，拒绝链接和子模块。',
        ),
      if (p.authenticated) ...[
        const SizedBox(height: 12),
        TextField(
          key: const ValueKey('repository-token'),
          controller: credential,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          enableIMEPersonalizedLearning: false,
          readOnly: busy != null,
          autofillHints: null,
          decoration: InputDecoration(
            labelText: lab ? '仅本次使用的 glpat- 令牌' : '仅本次使用的 github_pat_ 令牌',
            border: const OutlineInputBorder(),
            helperText: '只给所选仓库和相应功能授予读取权限。',
            helperMaxLines: 2,
          ),
        ),
      ] else
        const Text('匿名读取 · 不使用账号令牌'),
      const SizedBox(height: 16),
      FilledButton(
        key: const ValueKey('repository-confirm'),
        onPressed: busy == null ? confirm : null,
        child: const Text('仅批准本次读取'),
      ),
    ],
  );

  void change({String? operation, String? repo, String? value, int next = 1}) {
    setState(() {
      clear();
      if (operation != null) action = operation;
      if (repo != null) repositories.text = repo;
      target.text = value ?? '';
      page = next;
    });
    start();
  }

  Widget record(RepositoryRecord row) {
    return Card.filled(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              row.repository,
              style: Theme.of(context).textTheme.labelMedium,
            ),
            SelectableText(
              '${row.number == 0 ? "" : "#${row.number}  "}${row.title}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text(file ? 'Git blob ${row.state}' : row.state),
            if (row.text.isNotEmpty) ...[
              const SizedBox(height: 8),
              SelectableText(
                row.text,
                key: file ? const ValueKey('repository-file-text') : null,
              ),
            ],
            if (row.truncated) const Text('正文只显示前 32 KiB。'),
            if (listing)
              TextButton(
                onPressed: busy != null
                    ? null
                    : () => change(
                        operation: issues ? 'read_issue' : site.readReview,
                        repo: row.repository,
                        value: row.number.toString(),
                      ),
                child: const Text('核对详情范围'),
              ),
            if (action == site.inventory)
              Wrap(
                spacing: 8,
                children: [
                  for (final item in [
                    'read_file',
                    'list_issues',
                    site.listReviews,
                  ])
                    TextButton(
                      onPressed: busy != null
                          ? null
                          : () => change(operation: item, repo: row.repository),
                      child: Text(site.actions[item]!),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget output(RepositoryReadResult data) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('本次读取 ${data.records.length} 项 · ${data.requests} 次请求'),
      const Text('外部资料只作参考。两分钟后自动清空，不写入会话。手动复制的内容会留在剪贴板。'),
      if (issues && !lab) const Text('已过滤合并请求，单页可能为空。'),
      if (summary != null) ...[
        const Divider(),
        const Text('本机摘要 · 请对照原文核实'),
        SelectableText(summary!, key: const ValueKey('repository-summary')),
      ],
      if (data.excerpt.isNotEmpty && summary == null) ...[
        if (!showExcerpt)
          OutlinedButton(
            key: const ValueKey('repository-show-excerpt'),
            onPressed: busy == null
                ? () => setState(() => showExcerpt = true)
                : null,
            child: const Text('预览本机摘要输入'),
          ),
        if (showExcerpt) ...[
          const Text('仅使用下列前段文字，最多 1600 字节。不使用工具和历史。'),
          SelectableText(data.excerpt),
          FilledButton(
            key: const ValueKey('repository-summarize'),
            onPressed: busy == null && !attempted ? summarize : null,
            child: const Text('仅批准本机摘要'),
          ),
        ],
      ],
      for (final row in data.records) record(row),
      if (listing)
        Wrap(
          spacing: 8,
          children: [
            if (page > 1)
              TextButton(
                onPressed: busy != null ? null : () => change(next: page - 1),
                child: const Text('上一页'),
              ),
            if (data.hasNext)
              TextButton(
                onPressed: busy != null ? null : () => change(next: page + 1),
                child: const Text('下一页'),
              ),
          ],
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    if (expired) {
      return AlertDialog(
        title: const Text('项目授权已变化'),
        content: const Text('已收起本次仓库资料，未确认的操作不会自动重试。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      );
    }
    final p = preview, data = result;
    return AlertDialog(
      title: Text('${site.label} 仓库 · 只读'),
      content: SizedBox(
        width: 540,
        child: SingleChildScrollView(
          controller: scroll,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (p == null)
                form()
              else if (data == null)
                consent(p)
              else
                output(data),
              if (busy != null) ...[
                const LinearProgressIndicator(),
                Text(busy!),
              ],
              if (notice != null)
                Text(notice!, key: const ValueKey('repository-note')),
            ],
          ),
        ),
      ),
      actions: [
        if (p != null || busy != null)
          TextButton(
            key: const ValueKey('repository-discard'),
            onPressed: () {
              setState(() => clear(wipe: true));
              start();
            },
            child: const Text('撤销并清空'),
          ),
        if (p != null && busy == null)
          TextButton(
            onPressed: () {
              setState(clear);
              start();
            },
            child: const Text('重新选择'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
