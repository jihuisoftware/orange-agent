import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../src/rust/api/studio.dart';
import '../tool_capabilities.dart';
import 'reader.dart';

/// The host schedules by digest. Only the live reader owns the address and
/// may show the permission dialog or read the approved page.
Future<void> runReadingWork({
  required String handle,
  required StudioToolScope scope,
  required List<Uri> addresses,
  required Map<Uri, String> cached,
  required ResearchClient client,
  required bool Function() current,
  required Future<bool> Function() verify,
  required Future<bool> Function(Uri, int, bool) approve,
  required void Function(ReadingPage) receive,
}) async {
  final pages = List<Uri>.unmodifiable(addresses);
  if (pages.isEmpty ||
      pages.length > PersonalTool.pages.limit ||
      pages.toSet().length != pages.length ||
      !pages.every(permittedPage) ||
      scope.sessionId == null ||
      scope.sessionRevision == null) {
    throw const FormatException('请在当前会话中选择 1 至 3 个不同的公开地址。');
  }
  final targets = [
    for (final page in pages)
      sha256.convert(utf8.encode(page.toString())).toString(),
  ];
  final snapshots = [for (final page in pages) cached[page] ?? ''];
  bool live() => current();
  Future<bool> authorized() async => live() && await verify() && live();
  for (int budget = pages.length; budget >= 0; budget--) {
    if (!await authorized()) return;
    final step = await studioResearchStep(
      handle: handle,
      scope: scope,
      targets: targets,
      snapshots: snapshots,
    );
    if (!live()) return;
    final remaining = snapshots.where((s) => s.isEmpty).length;
    if (step.action == 'review' && remaining == 0 && step.remaining == 0) {
      return;
    }
    final i = step.slot;
    if (step.action == 'unknown' && i < pages.length) {
      throw FormatException('第 ${i + 1} 页的上次请求未确认。未重发，可移除该页后继续其余资料。');
    }
    if (!const {'visit', 'restore'}.contains(step.action) ||
        remaining == 0 ||
        remaining > budget ||
        step.remaining != remaining ||
        i >= pages.length ||
        snapshots[i].isNotEmpty) {
      throw const FormatException('阅读步骤或预算已变化，已停止。');
    }
    final page = pages[i];
    if (!await approve(page, i + 1, step.action == 'restore') ||
        !await authorized()) {
      return;
    }
    final ticket = await reserveResearchStep(
      handle: handle,
      scope: scope,
      targets: targets,
      snapshots: snapshots,
      revision: step.revision,
      approved: targets[i],
    );
    if (!await authorized()) return;
    late final ReadingPage result;
    try {
      result = await client.open(page);
      if (!await authorized()) return;
      if (result.url != page) throw const FormatException('来源变化。');
      await observeResearchStep(
        handle: handle,
        scope: scope,
        ticket: ticket,
        target: targets[i],
        digest: result.digest,
      );
    } catch (_) {
      throw FormatException('第 ${i + 1} 页的读取结果未确认。已暂停，不会自动重发。');
    }
    if (!await authorized()) return;
    snapshots[i] = result.digest;
    receive(result);
  }
  throw const FormatException('阅读次数已用完。');
}
