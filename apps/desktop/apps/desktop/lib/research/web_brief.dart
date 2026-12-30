import 'dart:convert';

import '../tool_capabilities.dart';
import 'reader.dart';
import 'report.dart';

/// Only literal, whitespace-separated URLs from the user's current draft.
/// A proposal has no network authority. Do not repair, truncate or follow
/// partial URLs, or accept a subset when another address is out of scope.
class ReadingProposal {
  const ReadingProposal._(this.topic, this.urls);
  final String topic;
  final List<Uri> urls;
  static ReadingProposal? fromDraft(String input) {
    if (utf8.encode(input).length > 600) return null;
    final urls = <Uri>{};
    final topic = <String>[];
    for (final token in input.trim().split(RegExp(r'\s+'))) {
      if (!token.contains('://')) {
        topic.add(token);
        continue;
      }
      final url = Uri.tryParse(token);
      if (url == null ||
          !permittedPage(url) ||
          token != url.toString() ||
          token.contains(RegExp(r'[^a-zA-Z0-9:/_.~-]')) ||
          token.endsWith('.') ||
          token.indexOf('://', 8) != -1) {
        return null;
      }
      urls.add(url);
      if (urls.length > PersonalTool.pages.limit) return null;
    }
    if (urls.isEmpty) return null;
    return ReadingProposal._(topic.join(' '), List.unmodifiable(urls));
  }
}

/// Rank literal passages from the last approved snapshot of each URL. No
/// network, file, model, or browser capability is available to this step.
class WebBrief {
  const WebBrief._(
    this.topic,
    this.passages,
    this.skipped,
    this.terms,
    this.suggested,
  );
  final Set<int> suggested;
  final Set<String> terms;
  final String topic;
  final List<WebPassage> passages;
  final int skipped;

  static final _tokens = RegExp(r'[a-z0-9][a-z0-9_.+-]*|[\u3400-\u9fff]+');
  static final _boilerplate = RegExp(
    r'请帮我|请你|帮我|请|根据|查阅|网页|调研|研究|分析|整理|生成|一份|报告|对比|比较|关于|以及|哪些|如何|分别|的|与|和',
  );

  static Set<String> _terms(String topic) {
    final words = <String>{};
    for (final part in _tokens.allMatches(
      topic.toLowerCase().replaceAll(_boilerplate, ' '),
    )) {
      final word = part[0]!;
      if (word.length < 2 ||
          const {
            'the',
            'for',
            'from',
            'and',
            'report',
            'compare',
            'research',
            'about',
          }.contains(word)) {
        continue;
      }
      if (word.codeUnitAt(0) < 128 || word.length == 2) {
        words.add(word);
      } else {
        for (int i = 0; i + 1 < word.length; i++) {
          words.add(word.substring(i, i + 2));
        }
      }
    }
    if (words.isEmpty) throw const FormatException('请填写更具体的主题，例如产品名称或要查找的指标。');
    if (words.length > 48) throw const FormatException('关键词过多，请缩短报告主题。');
    return words;
  }

  factory WebBrief.prepare(String input, List<ReadingPage> history) {
    final topic = input.trim();
    if (topic.isEmpty ||
        utf8.encode(topic).length > 600 ||
        topic.contains('\u0000')) {
      throw const FormatException('请输入 1 至 600 字节的报告主题。');
    }
    final terms = _terms(topic);
    final seen = <Uri>{};
    final digests = <String>{};
    final ranked = <ReadingPage, List<WebPassage>>{};
    int skipped = 0;
    for (final page in history.reversed) {
      if (page.url == null || !seen.add(page.url!)) continue;
      if (!digests.add(page.digest)) {
        skipped++;
        continue;
      }
      final matches = <WebPassage>[];
      for (final (index, block) in page.blocks.indexed) {
        final text = block.toLowerCase();
        final hits = terms.where(text.contains).toList();
        if (hits.isEmpty) continue;
        matches.add(WebPassage(page, index, hits));
      }
      if (matches.isEmpty) {
        skipped++;
        continue;
      }
      matches.sort((a, b) {
        final score = b.hits.length.compareTo(a.hits.length);
        return score == 0 ? a.index.compareTo(b.index) : score;
      });
      ranked[page] = matches;
    }
    if (ranked.isEmpty) {
      throw const FormatException('已打开的网页没有匹配段落。请调整主题或先打开相关网页。');
    }
    // Start with one passage per approved snapshot. Reassess after each
    // addition, preferring missing terms, then a second distinct host. A
    // page may contribute at most one extra passage, even on a partial hit.
    final hosts = <String, Set<String>>{};
    void observe(WebPassage passage) {
      for (final term in passage.hits) {
        (hosts[term] ??= <String>{}).add(passage.page.url!.host);
      }
    }

    for (final candidates in ranked.values) {
      observe(candidates.first);
    }
    final extras = <ReadingPage, WebPassage>{};
    while (extras.length < ranked.length) {
      WebPassage? best;
      int score = 0;
      for (final entry in ranked.entries) {
        if (extras.containsKey(entry.key)) continue;
        for (final candidate in entry.value.skip(1)) {
          int gain = 0;
          for (final term in candidate.hits) {
            final sites = hosts[term];
            if (sites == null) {
              gain += terms.length + 1;
            } else if (sites.length == 1 &&
                !sites.contains(entry.key.url!.host)) {
              gain++;
            }
          }
          if (gain > score) {
            best = candidate;
            score = gain;
          }
        }
      }
      if (best == null) break;
      extras[best.page] = best;
      observe(best);
    }
    final passages = <WebPassage>[];
    final suggested = <int>{};
    for (final entry in ranked.entries) {
      suggested.add(passages.length);
      passages.add(entry.value.first);
      if (extras[entry.key] case final extra?) {
        suggested.add(passages.length);
        passages.add(extra);
      } else if (entry.value.length > 1) {
        // Still offer a manual alternative, but do not select redundant text.
        passages.add(entry.value[1]);
      }
    }
    return WebBrief._(
      topic,
      List.unmodifiable(passages),
      skipped,
      Set.unmodifiable(terms),
      Set.unmodifiable(suggested),
    );
  }

  String coverage(Set<int> selected) {
    final pages = <String>{};
    final covered = <String>{};
    final sites = <String, Set<String>>{};
    for (final i in selected) {
      pages.add(passages[i].page.digest);
      covered.addAll(passages[i].hits);
      for (final term in passages[i].hits) {
        (sites[term] ??= <String>{}).add(passages[i].page.url!.host);
      }
    }
    final missing = terms.difference(covered);
    final single = sites.entries
        .where((e) => e.value.length == 1)
        .map((e) => e.key);
    return '已选 ${pages.length} 页 · ${selected.length} 段 · 命中 ${covered.length} / ${terms.length} 个检索词'
        '${single.isEmpty ? "" : "\n仅命中一个站点 · ${single.take(6).join("、")}"}'
        '${missing.isEmpty ? "" : "\n选段中未找到 ${missing.take(6).join("、")}${missing.length > 6 ? "…" : ""}"}';
  }

  List<ResearchNote> notes(Set<int> selected, List<ReadingPage> history) {
    if (selected.isEmpty ||
        selected.any((i) => i < 0 || i >= passages.length)) {
      throw const FormatException('请勾选至少一段原文。');
    }
    final groups = <ReadingPage, List<int>>{};
    for (final (i, passage) in passages.indexed) {
      if (!selected.contains(i)) continue;
      final page = passage.page;
      if (!identical(
        history.reversed.where((p) => p.url == page.url).firstOrNull,
        page,
      )) {
        throw const FormatException('网页快照已变化，请重新整理。');
      }
      (groups[page] ??= []).add(passage.index);
    }
    return [
      for (final entry in groups.entries)
        ResearchNote(
          entry.key,
          entry.value,
          question: topic,
          highlight: [
            for (final p in passages)
              if (p.page == entry.key && entry.value.contains(p.index))
                p.highlight,
          ].join('\n'),
          matches: {
            for (final p in passages)
              if (p.page == entry.key && entry.value.contains(p.index))
                p.index: List.unmodifiable(p.hits),
          },
        ),
    ];
  }
}

class WebPassage {
  const WebPassage(this.page, this.index, this.hits);
  final ReadingPage page;
  final int index;
  final List<String> hits;

  String get highlight {
    final block = page.blocks[index];
    final keyword = hits.first;
    final sentence = block
        .split(RegExp(r'(?<=[。！？.!?])\s+|(?<=[。！？])'))
        .firstWhere(
          (line) => line.toLowerCase().contains(keyword),
          orElse: () => block,
        );
    return '[段 ${index + 1}] ${sentence.trim()}';
  }
}
