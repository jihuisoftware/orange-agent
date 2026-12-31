import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'external_models.dart';
import 'studio_budget.dart';
import 'src/rust/api/gateway.dart';

class ProviderManager extends StatefulWidget {
  const ProviderManager(this.api, this.book, {super.key, this.only});
  final ChatGateway api;
  final ProviderBook book;
  final String? only;
  @override
  State<ProviderManager> createState() => _Manager();
}

class _Manager extends State<ProviderManager> {
  late ProviderBook book = widget.book;
  String? error;
  bool busy = false;
  Future<void> change(String op, Map<String, Object> fields) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      book = await book.change(op, fields);
      if (op == 'migrate' && book.providers.isEmpty) {
        error = '未找到旧版配置。';
      }
    } catch (e) {
      error = providerError(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> edit([ProviderInfo? p]) async {
    final next = await showDialog<ProviderBook>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ProviderEditor(widget.api, book, p),
    );
    if (mounted && next != null) {
      setState(() {
        book = next;
        error = null;
      });
    }
  }

  Future<void> remove(ProviderInfo p) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除 ${p.name}？'),
        content: const Text('删除本机数据库中的配置与令牌。保留历史回答，原会话不会自动切换模型。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (yes == true && mounted) await change('delete', {'id': p.id});
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('常用外部模型'),
    scrollable: true,
    content: SizedBox(
      width: 490,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('点击模型使用。星标设为新会话默认，项目首选设备优先。聊天点发送后直接调用，服务商可能计费。'),
          if (widget.only != null) const Text('此任务只能使用原模型。'),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          for (final p in book.providers) ...[
            const Divider(),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${p.name}\n${p.origin} · ${p.policy == 0 ? "使用模型上限" : "最多 ${p.policy} tokens"}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                IconButton(
                  tooltip: '编辑或刷新',
                  onPressed: busy ? null : () => edit(p),
                  icon: const Icon(Icons.edit_outlined),
                ),
                IconButton(
                  tooltip: '删除提供商',
                  onPressed: busy ? null : () => remove(p),
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
            for (final m in book.models.where((m) => m.provider == p))
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(m.name),
                subtitle: Text('默认上限 ${m.maxOutput} tokens'),
                enabled: !busy && (widget.only == null || m.id == widget.only),
                onTap: () => Navigator.pop(context, m),
                trailing: IconButton(
                  tooltip: book.preferred == m.id ? '取消默认' : '设为默认',
                  onPressed: busy
                      ? null
                      : () => change('default', {
                          'model': book.preferred == m.id ? '' : m.id,
                        }),
                  icon: Icon(
                    book.preferred == m.id ? Icons.star : Icons.star_outline,
                  ),
                ),
              ),
          ],
          if (book.needsMigration)
            const Text('旧配置需要一次系统授权。迁移后由本机管理，日常启动无需再访问钥匙串。'),
          if (book.providers.isEmpty && book.revision.isEmpty)
            TextButton.icon(
              onPressed: busy ? null : () => change('migrate', const {}),
              icon: const Icon(Icons.lock_open_outlined),
              label: Text(book.needsMigration ? '重试迁移' : '导入旧版钥匙串配置'),
            ),
          if (!book.needsMigration)
            OutlinedButton.icon(
              onPressed: busy || book.providers.length >= 16
                  ? null
                  : () => edit(),
              icon: const Icon(Icons.add),
              label: const Text('添加提供商'),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Text('完成'),
      ),
    ],
  );
}

class ProviderEditor extends StatefulWidget {
  const ProviderEditor(this.api, this.book, this.original, {super.key});
  final ChatGateway api;
  final ProviderBook book;
  final ProviderInfo? original;
  @override
  State<ProviderEditor> createState() => _Editor();
}

class _Editor extends State<ProviderEditor> with WidgetsBindingObserver {
  ProviderInfo? get old => widget.original;
  late final name = TextEditingController(text: old?.name);
  late final address = TextEditingController(text: old?.origin);
  final token = TextEditingController();
  late String protocol = old?.protocol ?? 'chat_completions';
  late int limit = old?.policy ?? 0;
  late bool reuse = old?.protected == true;
  final selected = <String, String>{};
  List<TextRoute> routes = [];
  String filter = '';
  String? error;
  bool busy = false;
  int epoch = 0;
  String get origin => httpsOrigin(address.text);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    name.dispose();
    address.dispose();
    token.clear();
    token.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed &&
        mounted &&
        token.text.isNotEmpty) {
      setState(() {
        reset();
        busy = false;
      });
    }
  }

  void reset({bool clear = true}) {
    epoch++;
    routes = [];
    selected.clear();
    filter = '';
    error = null;
    if (clear) {
      reuse = false;
      token.clear();
    }
  }

  Future<void> act(bool save) async {
    if (busy) return;
    final ticket = ++epoch;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (origin.isEmpty) throw const FormatException('请填写 HTTPS 域名，可带 /v1。');
      if (save) {
        if (name.text.trim().isEmpty || selected.isEmpty) {
          throw const FormatException('请填写名称并选择常用模型。');
        }
        final next = await widget.book.change('save', {
          'id': old?.id ?? '',
          'name': name.text.trim(),
          'origin': origin,
          'protocol': protocol,
          'token': token.text.trim(),
          'reuse': reuse,
          'models': selected,
          'snapshots': {
            for (final r in routes)
              if (selected.containsKey(r.id)) r.id: routeSnapshot(r),
          },
          'outputCaps': {
            for (final r in routes)
              if (selected.containsKey(r.id)) r.id: r.maxOutput,
          },
          'limit': limit,
        });
        if (mounted) Navigator.pop(context, next);
        return;
      }
      final key = reuse
          ? await widget.book.credential(old!)
          : token.text.trim();
      if (!mounted || ticket != epoch) return;
      final items = await widget.api.discoverHttps(origin, protocol, key);
      if (!mounted || ticket != epoch) return;
      if (items.isEmpty ||
          items.any(
            (r) =>
                r.location != 'https' ||
                r.endpoint != origin ||
                r.protocol != protocol ||
                r.permitsReferences ||
                !r.needsApproval,
          )) {
        throw const FormatException('未取得可信的文本模型列表。');
      }
      routes = items;
      selected.clear();
      for (final r in items) {
        if (old?.models[r.id] == r.model || items.length == 1) {
          selected[r.id] = r.model;
        }
      }
      if (name.text.trim().isEmpty) name.text = Uri.parse(origin).host;
    } catch (e) {
      if (mounted && ticket == epoch) error = providerError(e);
    } finally {
      if (mounted && ticket == epoch) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final matches = routes
        .where((r) => r.model.toLowerCase().contains(filter))
        .toList();
    return AlertDialog(
      title: Text(old == null ? '添加提供商' : '编辑提供商'),
      scrollable: true,
      content: SizedBox(
        width: 470,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: name,
              enabled: !busy,
              maxLength: 60,
              decoration: const InputDecoration(
                labelText: '显示名称',
                counterText: '',
              ),
            ),
            TextField(
              controller: address,
              enabled: !busy,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                labelText: 'HTTPS 服务地址',
                hintText: 'https://api.example.org/v1',
              ),
              onChanged: (_) => setState(() => reset()),
            ),
            DropdownButton<String>(
              value: protocol,
              isExpanded: true,
              items: const [
                DropdownMenuItem(
                  value: 'chat_completions',
                  child: Text('Chat Completions'),
                ),
                DropdownMenuItem(value: 'responses', child: Text('Responses')),
              ],
              onChanged: busy
                  ? null
                  : (v) => setState(() {
                      protocol = v!;
                      reset();
                    }),
            ),
            if (reuse)
              TextButton.icon(
                icon: const Icon(Icons.lock_outline),
                label: const Text('使用已保存的令牌 · 更换'),
                onPressed: busy ? null : () => setState(() => reset()),
              )
            else
              TextField(
                key: const ValueKey('provider-key'),
                controller: token,
                enabled: !busy,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                autofillHints: null,
                maxLength: 2048,
                decoration: const InputDecoration(
                  labelText: 'API Key（可选）',
                  counterText: '',
                  helperText: '无需 Bearer 前缀。加密保存在此 Mac 的个人数据库。',
                ),
                onChanged: (_) => setState(() => reset(clear: false)),
              ),
            DropdownButton<int>(
              value: limit,
              isExpanded: true,
              items: [
                const DropdownMenuItem(value: 0, child: Text('使用各模型上限（默认）')),
                for (final n in StudioBudget.httpsLimits)
                  DropdownMenuItem(value: n, child: Text('单次最多 $n 输出 tokens')),
              ],
              onChanged: busy ? null : (v) => setState(() => limit = v!),
            ),
            const Text(
              '读取列表将向该域名发送令牌。请核对提供商计费。未声明的上限按模型预设估算。更换凭据或地址后，旧会话需重新选择。',
            ),
            OutlinedButton(
              onPressed: busy ? null : () => act(false),
              child: const Text('授权读取模型列表'),
            ),
            if (busy) const LinearProgressIndicator(),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (routes.isNotEmpty) ...[
              Text('选择常用模型 · 已选 ${selected.length} / 32'),
              if (routes.length > 6)
                TextField(
                  decoration: const InputDecoration(hintText: '筛选模型'),
                  onChanged: (s) =>
                      setState(() => filter = s.trim().toLowerCase()),
                ),
              SizedBox(
                height: matches.length.clamp(1, 4) * 82.0,
                child: ListView.builder(
                  itemCount: matches.length,
                  itemBuilder: (_, i) {
                    final r = matches[i];
                    final has = selected.containsKey(r.id);
                    return CheckboxListTile(
                      value: has,
                      title: Text(r.model),
                      subtitle: Text(
                        '默认上限 ${limit == 0 ? r.maxOutput : limit.clamp(64, r.maxOutput)} tokens',
                      ),
                      onChanged: busy || !has && selected.length >= 32
                          ? null
                          : (v) => setState(() {
                              if (has) {
                                selected.remove(r.id);
                              } else {
                                selected[r.id] = r.model;
                              }
                            }),
                    );
                  },
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: busy || selected.isEmpty ? null : () => act(true),
          child: const Text('保存常用模型'),
        ),
      ],
    );
  }
}
