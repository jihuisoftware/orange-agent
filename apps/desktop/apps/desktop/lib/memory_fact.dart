import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;

import 'memory_purpose.dart';
import 'src/rust/api/memory.dart';
import 'src/rust/api/studio.dart';
import 'studio_routing.dart' show ModelNeed;

/// A preview may show aggregate counts only while the same grants are live.
/// Clicking it performs a fresh lookup and never reuses a prior excerpt.
typedef RecallHint = ({int count, bool conflict});

bool sameMemoryAccess(MemorySelection? now, MemorySelection selection) =>
    now != null &&
    now.scopeId == selection.scopeId &&
    now.sessionToken == selection.sessionToken &&
    listEquals(now.sources.workspaceIds, selection.sources.workspaceIds) &&
    listEquals(now.sources.memoryTokens, selection.sources.memoryTokens);

Future<RecallHint?> recallHint(
  String handle,
  StudioProject project,
  String text,
  MemorySelection? Function() access,
  bool Function() current,
) async {
  final selection = access();
  final question = text.trim();
  if (selection == null ||
      !current() ||
      question.isEmpty ||
      utf8.encode(question).length > 1200 ||
      ModelNeed.requiresLocal(question)) {
    return null;
  }
  final hits = await recallProjectMemoriesV2(
    handle: handle,
    query: ProjectRecallQuery(
      projectId: project.id,
      projectRevision: project.revision,
      selection: selection,
      question: question,
    ),
  );
  if (!current() ||
      !sameMemoryAccess(access(), selection) ||
      hits.isEmpty ||
      hits.length > 5) {
    return null;
  }
  return (
    count: hits.length,
    conflict: hits.any((hit) => (hit.alternatives ?? 0) > 0),
  );
}

/// A local suggestion from the user's current input only. No answer,
/// website, tool output, hidden history or clipboard access.
class MemoryFact {
  const MemoryFact._(this.kind, this.body, this.original);
  final String kind, body, original;
  String get label => memoryLabel(kind);
  String get title =>
      isFact(kind) ? '$label · ${body.split('=').first}' : label;
  String? get bucket => memoryBucket(kind, body);

  static final _avoid = RegExp(
    r'不要记|不用记|别记|不要保存|无需保存|不保存|忘记|不再|例如|假设|举例|引用|转述|不要记录|do not (?:save|remember)|forget|https?://|[<>@\x60]|验证码|密码|私钥|密钥|secret|password|bearer|[a-z0-9_+/=-]{32,}',
    caseSensitive: false,
  );
  static final _typed = RegExp(
    r'^(?:(?:请)?记住[，,：: ]*)?(约束|限制|要求|已决定|决定|决策|待办|下一步|constraint|decision|todo)\s*[：:]\s*([^=：:\n]{1,32})\s*[=：:]\s*(.+)$',
    caseSensitive: false,
  );
  static final _preference = RegExp(
    r'^(?:(?:请)?记住[，,：: ]*)?(?:以后|今后|默认|我希望以后|我偏好|请始终|请一直|一直|每次)(.{2,64})$',
  );
  static final _plain = RegExp(
    r'^(?:(?:请)?记住[，,：: ]*)?(?:(?:我们|我)?(已决定|决定|确定)|(?:我的)?(待办|下一步)|(?:本项目|项目|后续)?(必须|只能|禁止|不得))\s*[：:]?\s*(.+)$',
  );

  static List<MemoryFact> suggest(String input) {
    if (input.length > 3000 ||
        ModelNeed.requiresLocal(input) ||
        _avoid.hasMatch(input)) {
      return const [];
    }
    final facts = <String, MemoryFact>{};
    for (final raw in input.split(RegExp(r'[\n。；;！!]'))) {
      final line = raw.trim();
      if (line.isEmpty ||
          line.contains(
            RegExp(r'[？?\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]'),
          ) ||
          utf8.encode(line).length > 200) {
        continue;
      }
      String kind, body;
      final typed = _typed.firstMatch(line), plain = _plain.firstMatch(line);
      if (typed != null) {
        kind = switch (typed[1]!.toLowerCase()) {
          '已决定' || '决定' || '决策' || 'decision' => 'decision',
          '待办' || '下一步' || 'todo' => 'todo',
          _ => 'constraint',
        };
        body = '${typed[2]!.trim()}=${typed[3]!.trim()}';
      } else if (_preference.hasMatch(line)) {
        kind = switch (line) {
          _ when RegExp('中文|英文|日文|语言|法语|简体|繁体').hasMatch(line) => 'language',
          _
              when RegExp(
                r'格式|表格|列表|markdown|json',
                caseSensitive: false,
              ).hasMatch(line) =>
            'format',
          _ when RegExp('简洁|简短|详细|语气|精简|字数').hasMatch(line) => 'style',
          _ when RegExp('美元|单位|公制|英制').hasMatch(line) => 'units',
          _
              when RegExp(
                r'代码|编程|缩进|\b(?:rust|dart|flutter|python|typescript|javascript)\b',
                caseSensitive: false,
              ).hasMatch(line) =>
            'coding',
          _ => '',
        };
        body = line;
      } else if (plain != null) {
        kind = plain[1] != null
            ? 'decision'
            : plain[2] != null
            ? 'todo'
            : 'constraint';
        final value = plain[4]!.trim();
        if (value.length < 2) continue;
        // Never turn a prohibition into a positive statement.
        final lead = value.split(RegExp(r'[，, ]|采用|改为|选用|设为')).first;
        final subject = (lead.isEmpty ? value : lead).runes.take(10);
        body = '${String.fromCharCodes(subject)}=$line';
      } else {
        continue;
      }
      if (kind.isEmpty ||
          memoryBucket(kind, body) == null ||
          utf8.encode(body).length > 200) {
        continue;
      }
      final fact = MemoryFact._(kind, body, line);
      facts.putIfAbsent('$kind\n$body', () => fact);
      if (facts.length == 5) break;
    }
    return facts.values.toList(growable: false);
  }
}

/// Idempotent journal access. A read of an old outcome never creates a new
/// entry or silently resurrects a corrected, disabled or deleted version.
class FactJournal {
  FactJournal({
    required this.handle,
    required this.selection,
    required this.scope,
    required this.current,
    required this.access,
    required this.fact,
  });
  final String handle;
  final MemorySelection selection;
  final StudioToolScope scope;
  final MemoryFact fact;
  final bool Function() current;
  final MemorySelection? Function() access;
  late final String _key = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'personal-fact-v1',
            selection.scopeId,
            scope.projectId,
            fact.kind,
            fact.body,
          ]),
        ),
      )
      .toString();
  String get entry => 'fact-$_key';
  String get request => 'record-$_key';

  bool get live => current() && sameMemoryAccess(access(), selection);

  Future<void> check() async {
    if (!live) throw StateError('grant changed');
    await validateStudioToolScope(handle: handle, scope: scope);
    if (!live) throw StateError('scope changed');
  }

  Future<MemoryOutcome?> lookup() async {
    await check();
    final prior = await inspectEdit(
      handle: handle,
      scopeId: selection.scopeId,
      requestId: request,
    );
    if (!live ||
        prior != null &&
            (prior.entryId != entry || prior.scopeId != selection.scopeId)) {
      throw StateError('receipt mismatch');
    }
    return prior;
  }

  void validate(MemoryReview r) {
    if (!live ||
        r.scopeId != selection.scopeId ||
        r.entryId != entry ||
        r.title != fact.title ||
        r.content != fact.body ||
        r.enabled != true ||
        r.expectedVersion != null ||
        r.prior != null ||
        r.delete) {
      throw StateError('review mismatch');
    }
  }

  Future<MemoryReview> prepare() async {
    final prior = await lookup();
    if (prior != null && prior.state != 'pending') {
      throw StateError('existing fact');
    }
    final r = prior == null
        ? await prepareEdit(
            handle: handle,
            selection: selection,
            edit: MemoryEdit(
              requestId: request,
              entryId: entry,
              title: fact.title,
              content: fact.body,
              enabled: true,
              delete: false,
            ),
          )
        : await reviewEdit(
            handle: handle,
            selection: selection,
            draftId: prior.draftId,
          );
    validate(r);
    await check();
    return r;
  }

  Future<MemoryExcerpt> resolve(MemoryOutcome result) async {
    await check();
    final version = result.resultVersion;
    if (result.entryId != entry ||
        result.scopeId != selection.scopeId ||
        result.state != 'approved' ||
        version == null) {
      throw StateError('unconfirmed');
    }
    final row = await readEntry(
      handle: handle,
      selection: selection,
      entryId: entry,
      expectedVersion: version,
      startByte: 0,
      maxBytes: 1200,
      includeDisabled: false,
    );
    if (!live ||
        !row.enabled ||
        row.version != version ||
        row.entryId != entry ||
        row.scopeId != selection.scopeId ||
        row.content != fact.body ||
        row.nextByte != null) {
      throw StateError('changed fact');
    }
    return MemoryExcerpt(
      entryId: entry,
      version: version,
      startByte: 0,
      text: row.content,
    );
  }

  Future<MemoryExcerpt> approve(MemoryReview shown) async {
    await check();
    validate(shown);
    final result = await approveEdit(
      handle: handle,
      selection: selection,
      draftId: shown.draftId,
      approvalDigest: shown.approvalDigest,
    );
    if (result.draftId != shown.draftId) throw StateError('unconfirmed draft');
    return resolve(result);
  }

  Future<void> bind(
    MemoryExcerpt saved,
    GoalMemoryTarget target, {
    int days = 30,
  }) async {
    if (!const {7, 30, 90, 365}.contains(days)) {
      throw StateError('invalid retention');
    }
    if (target.projectId != scope.projectId ||
        target.projectRevision != scope.projectRevision ||
        target.binding != null ||
        saved.entryId != entry ||
        saved.text != fact.body) {
      throw StateError('target changed');
    }
    await check();
    await bindGoalMemoryV3(
      handle: handle,
      target: target,
      selection: selection,
      excerpt: saved,
      purpose: fact.kind,
      expiresUnix:
          (DateTime.now().millisecondsSinceEpoch ~/ 1000 + days * 86400)
              .toString(),
      confirmed: true,
    );
    await check();
  }
}
