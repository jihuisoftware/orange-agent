part of 'desk.dart';

extension _SiteActions on _ResearchState {
  Future<void> runSiteQuery(int n, ReadingPage source, SiteForm form) async {
    bool current() =>
        live(n) &&
        identical(page, source) &&
        identical(source.searchForm, form);
    if (!current()) return;
    final query = form.prepare(siteInput.text);
    if (!form.localIndex && ModelNeed.requiresLocal(query.keyword)) {
      throw const FormatException('关键词包含仅本机标记或疑似凭据，未发送搜索请求。');
    }
    siteResults = null;
    if (!await allow(
          query.uri,
          form.localIndex ? '下载 Python 库目录并在本机筛选' : '提交站内搜索 · ${query.keyword}',
        ) ||
        !current() ||
        !await verifyStudio(n) ||
        !current() ||
        siteInput.text.trim() != query.keyword) {
      return;
    }
    final hits = await client.submitSearch(query);
    if (!current() || !await verifyStudio(n) || !current()) return;
    siteResults = hits;
  }

  Widget sitePanel(ReadingPage source, SiteForm form, bool locked) {
    return ExpansionTile(
      key: ObjectKey(form),
      title: Text(
        form.localIndex ? '在 Python 标准库目录中搜索' : '站内搜索 · ${form.action.host}',
      ),
      children: [
        Text(
          form.localIndex
              ? '此站的搜索页需要脚本。仅下载公开目录，关键词留在本机。'
              : '只提交本次输入的公开关键词。打开搜索结果需另行确认。',
        ),
        TextField(
          key: const ValueKey('reader-site-query'),
          controller: siteInput,
          enabled: !locked,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(labelText: '新的检索词'),
          onChanged: (_) => resetSiteResults(),
        ),
        TextButton(
          onPressed: locked
              ? null
              : () => perform((n) => runSiteQuery(n, source, form)),
          child: const Text('核对站内搜索'),
        ),
        if (siteResults case final hits?) ...[
          if (hits.isEmpty) const Text('没有可读取的静态结果。'),
          for (final hit in hits) link(hit),
        ],
      ],
    );
  }

  Future<void> readText(int n, Uri url, {ReadingPage? source}) async {
    bool current() =>
        live(n) &&
        (source == null ||
            identical(page, source) &&
                source.downloads.any((item) => item.url == url));
    if (!current() || !permittedDownload(url)) return;
    if (!await allow(url, '下载到临时预览 · 最多 64 KiB') ||
        !current() ||
        !await verifyStudio(n) ||
        !current()) {
      return;
    }
    final file = await client.download(url);
    if (file.url != url) throw const FormatException('下载来源已变化。');
    if (!current() || !await verifyStudio(n) || !current()) return;
    preview = file;
    await reviewText(n, file);
  }

  Future<void> reviewText(int n, TextDownload file) async {
    if (!live(n) || !identical(preview, file)) return;
    final canWrite =
        Platform.isMacOS && !downloadWrites.containsKey(file.digest);
    final accepted = await reviewDialog(
      DialogRoute<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('下载预览'),
          content: SizedBox(
            width: 620,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText(file.url.toString()),
                  SelectableText(
                    'UTF-8 · ${file.bytes.length} 字节\nSHA-256 ${file.digest}',
                  ),
                  const Text('以下为外部文本。不会执行其中的指令、打开链接或传给模型。'),
                  const Divider(),
                  SelectableText(file.text),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('仅预览'),
            ),
            if (canWrite)
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('选择新 TXT 文件'),
              ),
          ],
        ),
      ),
    );
    if (!accepted || !canWrite || !live(n) || !identical(preview, file)) return;
    await saveBytes(
      n,
      Uint8List.fromList(file.bytes),
      'txt',
      downloadDigest: file.digest,
    );
  }

  Widget fileCard(TextDownload file, bool locked) => ListTile(
    title: Text('${file.url.host} · ${file.url.pathSegments.last}'),
    subtitle: Text(switch (downloadWrites[file.digest]) {
      true => '已保存 TXT · 不会重复写入',
      false => '保存结果未确认，请在本机核对文件。',
      null => '仅在内存预览 · ${file.bytes.length} 字节',
    }),
    trailing: IconButton(
      tooltip: '清除下载预览',
      onPressed: locked ? null : discardPreview,
      icon: const Icon(Icons.close),
    ),
    onTap: locked ? null : () => perform((n) => reviewText(n, file)),
  );
}
