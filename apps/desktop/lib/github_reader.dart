import 'dart:async';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'src/rust/api/github.dart';
import 'src/rust/api/host.dart' show BridgeError;

const _actions = {
  'list_repositories': '查看所选仓库',
  'read_file': '读取文本文件',
  'list_issues': '浏览开放的问题',
  'read_issue': '按编号读取问题',
  'list_pull_requests': '浏览开放的合并请求',
  'read_pull_request': '按编号读取合并请求',
};

String _describe(Object error) =>
    switch (error is BridgeError ? error.code : '') {
      'GITHUB_INVALID' => '请核对仓库名、文件路径、版本或编号。每次仅可读取一个目标。',
      'GITHUB_STALE' => '本次许可已失效，请重新核对。',
      'GITHUB_SCHEMA' => '返回内容与所选资源或格式不匹配，已拒绝显示。',
      'GITHUB_TOKEN' => '请使用仅授予所选仓库读取权限的细粒度令牌。',
      'GITHUB_DENIED' => '访问被拒绝。请检查令牌有效期和所选仓库的权限。',
      'GITHUB_RATE' => 'GitHub 已限制请求频率，请稍后手动重试。',
      'GITHUB_MISSING' || 'GITHUB_OBJECT' => '仓库、版本或对象不存在，或当前没有读取权限。',
      'GITHUB_IS_PULL' => '此编号属于合并请求，请改用“按编号读取合并请求”。',
      'GITHUB_REDIRECT' => 'GitHub 要求跳转，已停止。请核对仓库是否改名或迁移。',
      'GITHUB_FILE' => '仅支持 UTF-8 普通文本文件。无法读取链接、子模块或二进制文件。',
      'GITHUB_LIMIT' => '内容超过本次读取上限，请选择较小的对象。',
  'GITHUB_CONNECT_TIMEOUT' => '建立 GitHub 安全连接时超时。请检查网络，重新核对后再试。',
  'GITHUB_TIMEOUT' => '读取超时，已停止等待。没有自动重试。',
      'GITHUB_NETWORK' => '无法连接 GitHub，请检查网络。',
      'GITHUB_SERVICE' => 'GitHub 暂时未能完成读取。',
      _ => '未能核对结果，本次操作已停止。',
    };

class GithubReader extends StatefulWidget {
  const GithubReader({super.key, required this.gateway});
  final ChatGateway gateway;
  @override
  State<GithubReader> createState() => _GithubReaderState();
}

class _GithubReaderState extends State<GithubReader>
    with WidgetsBindingObserver {
  final repositories = TextEditingController();
  final target = TextEditingController();
  final revision = TextEditingController(text: 'HEAD');
  final credential = TextEditingController();
  final scroll = ScrollController();
  String action = 'list_repositories';
  bool authenticated = false;
  int page = 1;
  int generation = 0;
  GithubReadReview? preview;
  GithubReadResult? result;
  String? busy, notice, summary, request;
  bool showExcerpt = false, attempted = false;
  Timer? expiry;
  late final gateway = widget.gateway;
  String get handle => gateway.handle;
  bool live(int n) => mounted && generation == n;
  bool get file => action == 'read_file';
  bool get issues => action == 'list_issues';
  bool get listing => issues || action == 'list_pull_requests';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  Future<void> release(String id, String? chat) async {
    try {
      await Future.wait([
        discardGithubRead(handle: handle, id: id),
        if (chat != null) gateway.cancelLocal(chat),
      ]);
    } catch (_) {
      if (mounted && preview == null) {
        setState(() => notice = '已收起内容，未能确认后台任务是否结束。');
      }
    }
  }

  void clear({bool wipe = false}) {
    generation++;
    expiry?.cancel();
    final id = preview?.id;
    if (id != null) unawaited(release(id, request));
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
    final n = ++generation;
    setState(() {
      busy = '正在本机核对读取范围…';
      notice = null;
    });
    try {
      final checked = await reviewGithubRead(
        handle: handle,
        repositories: repositories.text
            .split('\n')
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList(),
        action: action,
        target: action.startsWith('read_') ? target.text.trim() : '',
        revision: file ? revision.text.trim() : '',
        page: page,
        authenticated: authenticated,
      );
      if (!live(n)) {
        await release(checked.id, null);
        return;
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
      busy = '正在向 GitHub 读取已确认的内容…';
      notice = null;
    });
    try {
      final pending = confirmGithubRead(
        handle: handle,
        id: p.id,
        digest: p.digest,
        credential: p.authenticated ? credential.text : null,
      );
      credential.clear();
      final data = await pending;
      if (!live(n)) return;
      if (data.id != p.id ||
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
      if (mounted) start();
    }
  }

  Future<void> summarize() async {
    final data = result;
    if (data == null || busy != null || !showExcerpt || attempted) return;
    final n = generation;
    setState(() {
      busy = '正在用本机模型整理选段…';
      notice = null;
    });
    try {
      final model = await gateway.localModel();
      if (!live(n)) return;
      final task = await gateway.prepareLocal();
      if (!live(n)) {
        await gateway.cancelLocal(task);
        return;
      }
      request = task;
      attempted = true;
      final answer = await summarizeGithubRead(
        handle: handle,
        id: data.id,
        excerpt: data.excerpt,
        requestId: task,
        modelId: model.modelId,
      );
      if (live(n)) setState(() => summary = answer);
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
      const Text('只读取你指定的仓库，不搜索账号下的其他项目。核对后才会连接 api.github.com。'),
      const SizedBox(height: 16),
      DropdownButtonFormField<String>(
        key: ValueKey('github-action-$action'),
        initialValue: action,
        isExpanded: true,
        decoration: const InputDecoration(
          labelText: '读取操作',
          border: OutlineInputBorder(),
        ),
        items: [
          for (final a in _actions.entries)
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
        key: const ValueKey('github-repos'),
        readOnly: busy != null,
        enableSuggestions: false,
        autocorrect: false,
        minLines: 1,
        maxLines: action == 'list_repositories' ? 5 : 1,
        onChanged: (_) {
          if (page != 1) setState(() => page = 1);
        },
        decoration: InputDecoration(
          labelText: '所有者/仓库',
          hintText: 'owner/project',
          helperText: action == 'list_repositories'
              ? '一次最多五个，每行一个。'
              : '仅填写一个仓库。',
          border: const OutlineInputBorder(),
        ),
      ),
      if (file) ...[
        const SizedBox(height: 12),
        TextField(
          controller: revision,
          key: const ValueKey('github-ref'),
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
          key: const ValueKey('github-target'),
          readOnly: busy != null,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: file ? '文件相对路径' : '编号',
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
        title: const Text('本次使用细粒度访问令牌'),
        subtitle: const Text('公开仓库可匿名读取。令牌仅在确认页输入，不保存。'),
        onChanged: busy != null
            ? null
            : (v) => setState(() => authenticated = v),
      ),
      FilledButton(
        key: const ValueKey('github-review'),
        onPressed: busy == null ? review : null,
        child: const Text('核对读取范围'),
      ),
    ],
  );

  Widget consent(GithubReadReview p) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(_actions[p.action]!, style: Theme.of(context).textTheme.titleMedium),
      for (final name in p.repositories) Text(name),
      if (p.target.isNotEmpty) SelectableText(p.target),
      if (p.revision.isNotEmpty) Text('版本 ${p.revision}'),
      if (listing) Text('第 ${p.page} 页 · 每页最多 10 条'),
      const Divider(height: 24),
      Text(
        '向 api.github.com 发送以上目标，最多 ${p.maxRequests} 次只读 GET 请求。不附带会话、记忆或本机文件。',
      ),
      if (file) const Text('逐层读取目录元数据以核对文件，拒绝链接和子模块。'),
      if (p.authenticated) ...[
        const SizedBox(height: 12),
        TextField(
          key: const ValueKey('github-token'),
          controller: credential,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          enableIMEPersonalizedLearning: false,
          readOnly: busy != null,
          autofillHints: null,
          decoration: const InputDecoration(
            labelText: '仅本次使用的 github_pat_ 令牌',
            border: OutlineInputBorder(),
            helperText: '只给所选仓库和相应功能授予读取权限。',
            helperMaxLines: 2,
          ),
        ),
      ] else
        const Text('匿名读取 · 不使用账号令牌'),
      const SizedBox(height: 16),
      FilledButton(
        key: const ValueKey('github-confirm'),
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

  Widget record(GithubRecord row) {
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
              SelectableText(row.text),
            ],
            if (row.truncated) const Text('正文只显示前 32 KiB。'),
            if (listing)
              TextButton(
                onPressed: busy != null
                    ? null
                    : () => change(
                        operation: issues ? 'read_issue' : 'read_pull_request',
                        repo: row.repository,
                        value: row.number.toString(),
                      ),
                child: const Text('核对详情范围'),
              ),
            if (action == 'list_repositories')
              Wrap(
                spacing: 8,
                children: [
                  for (final item in [
                    'read_file',
                    'list_issues',
                    'list_pull_requests',
                  ])
                    TextButton(
                      onPressed: busy != null
                          ? null
                          : () => change(operation: item, repo: row.repository),
                      child: Text(_actions[item]!),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget output(GithubReadResult data) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('本次读取 ${data.records.length} 项 · ${data.requests} 次请求'),
      const Text('外部资料只作参考。两分钟后自动清空，不写入会话。手动复制的内容会留在剪贴板。'),
      if (issues) const Text('已过滤合并请求，单页可能为空。'),
      if (summary != null) ...[
        const Divider(),
        const Text('本机摘要 · 请对照原文核实'),
        SelectableText(summary!, key: const ValueKey('github-summary')),
      ],
      if (data.excerpt.isNotEmpty && summary == null) ...[
        if (!showExcerpt)
          OutlinedButton(
            key: const ValueKey('github-show-excerpt'),
            onPressed: busy == null
                ? () => setState(() => showExcerpt = true)
                : null,
            child: const Text('预览本机摘要输入'),
          ),
        if (showExcerpt) ...[
          const Text('仅使用下列前段文字，最多 1600 字节。不使用工具和历史。'),
          SelectableText(data.excerpt),
          FilledButton(
            key: const ValueKey('github-summarize'),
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
    final p = preview, data = result;
    return AlertDialog(
      title: const Text('GitHub 仓库 · 只读'),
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
                Text(notice!, key: const ValueKey('github-note')),
            ],
          ),
        ),
      ),
      actions: [
        if (p != null || busy != null)
          TextButton(
            key: const ValueKey('github-discard'),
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
