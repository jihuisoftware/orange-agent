import 'package:flutter/material.dart';

import 'reader.dart';
import 'report.dart';
import 'web_brief.dart';

class WebBriefDialog extends StatefulWidget {
  const WebBriefDialog({
    super.key,
    required this.pages,
    required this.initialTopic,
    required this.reviewed,
  });
  final List<ReadingPage> pages;
  final String initialTopic;
  final ValueChanged<List<ResearchNote>> reviewed;

  @override
  State<WebBriefDialog> createState() => _WebBriefDialogState();
}

class _WebBriefDialogState extends State<WebBriefDialog> {
  late final topic = TextEditingController(text: widget.initialTopic);
  WebBrief? plan;
  String? problem;
  final picked = <int>{};

  @override
  void initState() {
    super.initState();
    if (topic.text.trim().isNotEmpty) prepare();
  }

  @override
  void dispose() {
    topic.dispose();
    super.dispose();
  }

  void reset() {
    plan = null;
    picked.clear();
    problem = null;
  }

  void prepare() {
    reset();
    try {
      final result = WebBrief.prepare(topic.text, widget.pages);
      final seen = <String>{};
      for (final (i, p) in result.passages.indexed) {
        if (seen.add(p.page.digest)) picked.add(i);
      }
      plan = result;
    } on FormatException catch (error) {
      problem = error.message;
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('按主题整理网页'),
    scrollable: true,
    content: SizedBox(
      width: 620,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('仅在本机匹配已打开的网页。每页预选一段，主题和勾选的原文将写入报告。'),
          TextField(
            key: const ValueKey('web-brief-topic'),
            controller: topic,
            minLines: 1,
            maxLines: 3,
            decoration: const InputDecoration(labelText: '报告主题'),
            onChanged: (_) => setState(reset),
            onSubmitted: (_) => setState(prepare),
          ),
          if (problem != null) Text(problem!),
          if (plan case final draft?) ...[
            Text(
              draft.coverage(picked),
              key: const ValueKey('web-brief-coverage'),
            ),
            if (draft.skipped > 0) Text('已略过 ${draft.skipped} 个内容重复或未匹配的网页。'),
            for (final (i, passage) in draft.passages.indexed)
              CheckboxListTile(
                key: ValueKey('web-brief-pick-$i'),
                contentPadding: EdgeInsets.zero,
                value: picked.contains(i),
                title: Text('${passage.page.name} · 段 ${passage.index + 1}'),
                subtitle: Text(
                  '${passage.page.url}\n${passage.page.blocks[passage.index]}',
                ),
                onChanged: (on) => setState(() {
                  if (on == true) {
                    picked.add(i);
                  } else {
                    picked.remove(i);
                  }
                }),
              ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('取消'),
      ),
      if (plan == null)
        FilledButton(
          key: const ValueKey('web-brief-rank'),
          onPressed: () => setState(prepare),
          child: const Text('匹配网页原文'),
        )
      else
        FilledButton(
          key: const ValueKey('web-brief-add'),
          onPressed: picked.isEmpty
              ? null
              : () {
                  widget.reviewed(plan!.notes(picked, widget.pages));
                  Navigator.pop(context, true);
                },
          child: Text('加入报告 · ${picked.length} 段'),
        ),
    ],
  );
}
