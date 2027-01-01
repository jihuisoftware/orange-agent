import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'src/rust/api/collaboration.dart';
import 'mission_sources.dart';
import 'src/rust/api/goals.dart' show GoalCheckpoint;

enum FinalExport {
  saved,
  cancelled,
  stale,
  unknown;

  static const formats = ['txt', 'docx', 'pdf'];
  static const _channel = MethodChannel('orange_agent/platform');

  static String? finalText(Mission m) {
    if (m.state != 'accepted' ||
        m.progress.isEmpty ||
        m.progress.last.state != 'passed') {
      return null;
    }
    final text = m.resolution?.output ?? m.progress.last.output;
    final steps = m.plan.assignments;
    final includeSources =
        m.placements != null ||
        steps.map((a) => a.slot).join('/') == 'proposal/audit/final' ||
        (steps.first.slot == 'plan' && steps.any((a) => a.slot == 'part_a'));
    if (text == null || !includeSources) {
      return text;
    }
    final trail = MissionTrail.fromMission(m);
    if (trail == null) return null;
    // A model cannot remove a dissenting branch from the reviewed export.
    return [
      text,
      '来源与分歧',
      trail.summary,
      for (final conflict in m.mergeConflicts) '需核对 · $conflict',
      for (final pick in m.resolution?.picks ?? const <MissionPick>[])
        '${pick.field} ← ${pick.slot} 第 ${pick.line} 行',
      for (final entry in trail.outputs.entries)
        '${trail.describe(entry.key)}\n${entry.value}',
    ].join('\n\n');
  }

  // The sheet authorizes one exact byte sequence. Never accept a path, a
  // replacement result or a new revision from the picker.
  static Future<FinalExport> save({
    required Mission shown,
    required String extension,
    required bool Function() current,
    required Future<Mission> Function() reload,
  }) async {
    final text = finalText(shown);
    return _saveText(
      text: text,
      extension: extension,
      current: current,
      verified: () async {
        final stored = await reload();
        return stored.id == shown.id &&
            stored.revision == shown.revision &&
            stored.resolution?.digest == shown.resolution?.digest &&
            finalText(stored) == text;
      },
    );
  }

  static String? _acceptedGoal(GoalCheckpoint g) {
    if (!g.accepted ||
        g.delivery?.issues.isNotEmpty == true ||
        g.pending != null ||
        g.steps.isEmpty ||
        g.outputs.length != g.steps.length ||
        !g.outputs.last.contains(g.criterion)) {
      return null;
    }
    return g.outputs.last;
  }

  static Future<FinalExport> saveGoal({
    required GoalCheckpoint shown,
    required String extension,
    required bool Function() current,
    required Future<GoalCheckpoint> Function() reload,
  }) {
    final text = _acceptedGoal(shown);
    return _saveText(
      text: text,
      extension: extension,
      current: current,
      verified: () async {
        final stored = await reload();
        return stored.id == shown.id &&
            stored.revision == shown.revision &&
            stored.origin == shown.origin &&
            _acceptedGoal(stored) == text;
      },
    );
  }

  /// The caller can only reload a committed answer for the selected job.
  /// Check the same immutable text both before and after the native sheet.
  static Future<FinalExport> saveServiceAnswer({
    required String shown,
    required String extension,
    required bool Function() current,
    required Future<String?> Function() reload,
  }) => _saveText(
    text: shown,
    extension: extension,
    current: current,
    verified: () async => await reload() == shown,
  );

  static Future<FinalExport> saveDocumentCopy({
    required String text,
    required String extension,
    required bool Function() current,
    required Future<bool> Function() verified,
  }) {
    if (!const ['docx', 'pdf'].contains(extension)) {
      throw const FormatException('请选择 Word 或 PDF。');
    }
    return _saveText(
      text: text,
      extension: extension,
      current: current,
      verified: verified,
      outline: true,
    );
  }

  static Future<FinalExport> _saveText({
    bool outline = false,
    required String? text,
    required String extension,
    required bool Function() current,
    required Future<bool> Function() verified,
  }) async {
    if (!formats.contains(extension) || text == null || !current()) {
      return stale;
    }
    final bytes = Uint8List.fromList(utf8.encode(text));
    if (text.trim().isEmpty ||
        bytes.length > 16384 ||
        RegExp(
          r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069\ufffe\uffff]',
        ).hasMatch(text)) {
      throw const FormatException('定稿为空、超过 16 KiB 或含不可安全显示的字符，请重新核对。');
    }
    if (!await verified() || !current()) return stale;
    final token = await _channel.invokeMethod<String>(
      'chooseMissionDestination',
      {
        'extension': extension,
        'sha256': sha256.convert(bytes).toString(),
        if (outline) 'outline': true,
      },
    );
    if (token == null) return cancelled;
    var submitted = false;
    try {
      if (!current() || !await verified() || !current()) return stale;
      submitted = true;
      final ok = await _channel.invokeMethod<bool>('savePersonalAttachment', {
        'token': token,
        'content': bytes,
      });
      return ok == true ? saved : unknown;
    } on PlatformException {
      if (submitted) return unknown;
      rethrow;
    } finally {
      if (!submitted) {
        await _channel.invokeMethod<void>(
          'discardPersonalAttachmentDestination',
          {'token': token},
        );
      }
    }
  }
}
