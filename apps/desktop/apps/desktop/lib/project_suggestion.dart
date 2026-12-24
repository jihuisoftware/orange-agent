// A model suggestion is always untrusted, editable text. This widget has
// no edit grant and cannot invoke the project runner or apply a patch.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';

bool _singleLine(String value) =>
    value.isNotEmpty &&
    !RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029\u202a-\u202e\u2066-\u2069`]')
        .hasMatch(value);

/// Keep signatures, test and dependency selection outside model control.
/// Require a unique full expression-bodied declaration in the preview.
List<String> repairLines(String excerpt) => [
  for (final line in const LineSplitter().convert(excerpt).map((s) => s.trim()))
    if (_singleLine(line) &&
        utf8.encode(line).length <= 128 &&
        RegExp(
          r'^[A-Za-z_][A-Za-z0-9_<>?, ]* [A-Za-z_][A-Za-z0-9_]*\([^)]*\)\s*=>\s*[^;]+;$',
        ).hasMatch(line) &&
        excerpt.indexOf(line) == excerpt.lastIndexOf(line))
      line,
];

String repairQuestion(String line, String goal) =>
    'Correct the code according to the requirement. $goal Output one line only. Format: int name(int x, int y) => expression;\n$line';

String? replacementLine(String original, String reply) {
  final line = reply.trim();
  if (!repairLines(original).contains(original) ||
      line == original ||
      !_singleLine(line) ||
      utf8.encode(line).length > 512 ||
      !line.endsWith(';') ||
      line.indexOf(';') != line.length - 1 ||
      line.contains('//') ||
      line.contains('/*')) {
    return null;
  }
  final prefix = original.substring(0, original.indexOf('=>') + 2);
  if (!line.startsWith(prefix) ||
      line.substring(prefix.length, line.length - 1).trim().isEmpty) {
    return null;
  }
  return line;
}

class LocalRepairSuggestion extends StatefulWidget {
  const LocalRepairSuggestion({
    super.key,
    required this.handle,
    required this.project,
    required this.scope,
    required this.path,
    required this.onDraft,
  });
  final String handle, project, path;
  final HostWorkspaceRef scope;
  final void Function(String before, String after) onDraft;
  @override
  State<LocalRepairSuggestion> createState() => _SuggestionState();
}

class _SuggestionState extends State<LocalRepairSuggestion>
    with WidgetsBindingObserver {
  final goal = TextEditingController();
  StudioReferencePlan? plan;
  String? selected, answer, notice, request;
  bool busy = false;
  int epoch = 0;
  Timer? monitor;
  bool live(int n) => mounted && epoch == n;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(LocalRepairSuggestion old) {
    super.didUpdateWidget(old);
    if (old.scope != widget.scope ||
        old.path != widget.path ||
        old.handle != widget.handle ||
        old.project != widget.project) {
      reset(old.handle);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      setState(() => reset(widget.handle));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset(widget.handle);
    goal.dispose();
    super.dispose();
  }

  void reset(String handle) {
    epoch++;
    monitor?.cancel();
    final id = request;
    request = null;
    if (id != null) {
      unawaited(
        ChatGateway(handle).cancelLocal(id).catchError((Object _) {
          // A retired one-use ticket is already inactive. The epoch still fences late results.
        }),
      );
    }
    busy = false;
    plan = null;
    selected = null;
    answer = null;
    notice = null;
    goal.clear();
  }

  Future<StudioReferencePlan> read() => studioReferences(
    handle: widget.handle,
    projectId: widget.project,
    scope: widget.scope,
    paths: [widget.path],
  );
  void watch(int n) {
    monitor?.cancel();
    if (plan == null) return;
    monitor = Timer(const Duration(seconds: 2), () async {
      try {
        final current = await read();
        if (!live(n)) return;
        if (current.fingerprint != plan?.fingerprint) {
          throw StateError('changed');
        }
        watch(n);
      } catch (_) {
        if (live(n)) setState(() => reset(widget.handle));
      }
    });
  }

  Future<void> perform({bool infer = false, bool accept = false}) async {
    if (busy) return;
    monitor?.cancel();
    final n = ++epoch;
    final api = ChatGateway(widget.handle);
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      final current = await read();
      if (!live(n)) return;
      if (current.files.length != 1 ||
          current.files.single.path != widget.path ||
          (plan != null && plan!.fingerprint != current.fingerprint)) {
        throw StateError('changed');
      }
      if (plan == null) {
        final lines = repairLines(current.files.single.text);
        if (lines.isEmpty) {
          notice = '预览中没有可唯一定位的单行 Dart 函数，请使用手动补丁。';
          return;
        }
        plan = current;
        selected = lines.first;
        return;
      }
      final before = selected!;
      if (accept) {
        final after = replacementLine(before, answer ?? '');
        if (after == null) throw StateError('invalid');
        widget.onDraft(before, after);
        return;
      }
      if (!infer || goal.text.trim().isEmpty) return;
      answer = null;
      final model = await api.localModel();
      if (!live(n)) return;
      final id = await api.prepareLocal();
      if (!live(n)) {
        await api.cancelLocal(id);
        return;
      }
      request = id;
      final result = await searchStudioReferences(
        handle: widget.handle,
        projectId: widget.project,
        scope: widget.scope,
        plan: current,
        requestId: id,
        modelId: model.modelId,
        term: before,
        question: repairQuestion(before, goal.text.trim()),
      );
      if (!live(n)) return;
      answer = replacementLine(before, result);
      if (answer == null) notice = '模型没有返回符合要求的单行修改，未填入草稿。可调整要求或手动修改。';
    } catch (_) {
      if (live(n)) {
        reset(widget.handle);
        notice = '无法确认本机建议或文件版本，已清除预览。请检查授权、模型和 Codex 配置。';
        setState(() {});
      }
    } finally {
      if (live(n)) {
        request = null;
        setState(() {
          busy = false;
        });
        watch(n);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = plan?.files.single;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (file == null && !busy)
          TextButton.icon(
            onPressed: () => perform(),
            icon: const Icon(Icons.lightbulb_outline),
            label: const Text('预览 Codex 修复范围'),
          ),
        if (file != null) ...[
          const Text('仅将下方片段、所选原行和你的要求交给本机 Codex 与模型，不发送测试日志。'),
          SelectableText(file.text),
          DropdownButton<String>(
            value: selected,
            isExpanded: true,
            items: [
              for (final line in repairLines(file.text))
                DropdownMenuItem(
                  value: line,
                  child: Text(line, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: busy
                ? null
                : (line) => setState(() {
                    selected = line;
                    answer = null;
                    notice = null;
                  }),
          ),
          TextField(
            controller: goal,
            enabled: !busy,
            maxLength: 120,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(labelText: '期望行为，例如两数相加'),
            onChanged: (_) => setState(() {
              answer = null;
              notice = null;
            }),
          ),
          if (answer case final text?) ...[
            const Text('候选修改 · 尚未测试或写入'),
            SelectableText(text),
          ],
          if (!busy)
            OutlinedButton(
              onPressed: goal.text.trim().isEmpty
                  ? null
                  : answer == null
                  ? () => perform(infer: true)
                  : () => perform(accept: true),
              child: Text(answer == null ? '批准本次本机分析' : '填入补丁草稿'),
            ),
        ],
        if (busy) const LinearProgressIndicator(),
        if (busy || file != null)
          TextButton(
            onPressed: () => setState(() => reset(widget.handle)),
            child: Text(busy ? '取消本次操作' : '清除建议'),
          ),
        if (notice case final text?) Text(text),
      ],
    );
  }
}
