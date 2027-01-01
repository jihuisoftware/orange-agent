import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'assistant_model.dart';
import 'src/rust/api/studio.dart';

/// Explicit commands can be resolved locally without a planning request.
/// Passing a command selects a tool surface, never its grants.
enum AssistantCommand {
  sales,
  records,
  reviewSales,
  workspaceSearch,
  project,
  reader,
  browser,
  search,
  terminal,
  plugin;

  String proposal(String goal) {
    final tools = switch (this) {
      sales => ['sales'],
      reviewSales => ['sales_review'],
      workspaceSearch => ['files'],
      project => ['code'],
      reader => ['document'],
      plugin => ['mcp'],
      terminal => ['terminal'],
      browser => ['browser'],
      search => ['web'],
      records => [
        if (!goal.startsWith('列出') || goal.contains('会话')) 'database',
        if (RegExp('交付|定稿|成果|报告|已完成的任务').hasMatch(goal) ||
            goal.startsWith('列出'))
          'results',
      ],
    };
    return jsonEncode({
      'steps': [
        for (final name in tools)
          {
            'tool': name,
            if (name == 'files')
              'query': goal.trim().replaceFirst(
                RegExp(
                  r'^(?:请|帮我|麻烦|你|\s)*(?:在)?(?:项目|工作区)(?:文件)?(?:中|里)?(?:查找|搜索|检索)\s*',
                ),
                '',
              ),
            if (name == 'web')
              'query': goal.trim().replaceFirst(
                RegExp(r'^(?:请|帮我|麻烦|你|\s)*(?:联网)?(?:检索|搜索|搜一下)\s*'),
                '',
              ),
          },
      ],
    });
  }
}

/// Only a projection. Rust owns revisions, permissions and write receipts.
class AssistantJournal {
  AssistantJournal(this.model, this.scope, this.goal);

  final AssistantModel model;
  final StudioToolScope scope;
  final String goal;
  String get handle => model.api.handle;
  final versions = <AssistantRun>[];
  AssistantRun? selected;
  String get location => model.provider != null
      ? 'external'
      : model.device != null
      ? 'owned'
      : 'local';
  static String digest(Object data) =>
      sha256.convert(utf8.encode(jsonEncode(data))).toString();
  String get target => digest([
    location,
    model.provider?.id,
    model.device?.peer,
    model.device?.modelSha256,
    model.path?.label,
    model.path?.review,
    model.localId,
  ]);
  bool get sameTarget =>
      model.available &&
      selected?.target == target &&
      selected?.budget == model.limit;
  List<AssistantStage> get stages => selected?.stages ?? const [];

  Future<void> load() async {
    final rows = await studioAssistantRuns(handle: handle, scope: scope);
    versions
      ..clear()
      ..addAll(rows);
    selected =
        rows.where((r) => r.id == selected?.id).firstOrNull ??
        rows.where((r) => r.objective == goal).firstOrNull ??
        rows.firstOrNull;
  }

  void _accept(AssistantRun updated) {
    final index = versions.indexWhere((v) => v.id == updated.id);
    if (index == -1) {
      versions.insert(0, updated);
    } else {
      versions[index] = updated;
    }
    selected = updated;
  }

  Future<void> start({AssistantCommand? command}) async {
    _accept(
      await startStudioAssistant(
        handle: handle,
        scope: scope,
        expected: versions.firstOrNull?.revision,
        location: command == null ? location : 'local',
        target: command == null
            ? target
            : digest(['local-command-v1', command.name]),
        budget: command == null ? model.limit : 64,
      ),
    );
    if (selected!.objective != goal) {
      throw const FormatException('会话目标已变化，请重新打开。');
    }
  }

  Future<void> adopt(String proposal) async {
    final item = selected!;
    _accept(
      await adoptStudioAssistant(
        handle: handle,
        scope: scope,
        id: item.id,
        revision: item.revision,
        proposal: proposal,
      ),
    );
    if (selected!.phase != 'planned') {
      throw const FormatException('未得到可执行计划，请调整需求。');
    }
  }

  Future<String> change(int slot, String command, {String? proof}) async {
    final item = selected!;
    _accept(
      await updateStudioAssistant(
        handle: handle,
        scope: scope,
        id: item.id,
        revision: item.revision,
        slot: slot,
        command: command,
        proof: proof,
      ),
    );
    return selected!.revision;
  }
}

class AssistantOutcome {
  const AssistantOutcome(this.label, {this.proof, this.notSent = false});
  final bool notSent;
  final String label;
  final String? proof;
}

/// Only remove a matching outer quote pair. This is a single, local
/// re-query of a literal already present in the user's request.
String? retryLiteral(String kind, String query, String objective) {
  if (!const {'files', 'history', 'results'}.contains(kind) ||
      query.length < 3) {
    return null;
  }
  const pairs = {'“': '”', '「': '」', '"': '"', '‘': '’'};
  if (pairs[query[0]] != query[query.length - 1]) return null;
  final value = query.substring(1, query.length - 1).trim();
  return value.isNotEmpty && objective.contains(value) && !value.contains('\n')
      ? value
      : null;
}
