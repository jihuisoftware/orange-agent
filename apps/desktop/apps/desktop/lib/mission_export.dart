import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'src/rust/api/collaboration.dart';

enum FinalExport {
  saved,
  cancelled,
  stale,
  unknown;

  static const formats = ['txt', 'docx', 'pdf'];
  static const _channel = MethodChannel('orange_agent/platform');

  static String? _finalText(Mission m) {
    if (m.state != 'accepted' ||
        m.progress.isEmpty ||
        m.progress.last.state != 'passed') {
      return null;
    }
    return m.resolution?.output ?? m.progress.last.output;
  }

  // The sheet authorizes one exact byte sequence. Never accept a path, a
  // replacement result or a new revision from the picker.
  static Future<FinalExport> save({
    required Mission shown,
    required String extension,
    required bool Function() current,
    required Future<Mission> Function() reload,
  }) async {
    final text = _finalText(shown);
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
    Future<bool> verified() async {
      if (!current()) return false;
      final stored = await reload();
      return current() &&
          stored.id == shown.id &&
          stored.revision == shown.revision &&
          stored.resolution?.digest == shown.resolution?.digest &&
          _finalText(stored) == text;
    }

    if (!await verified() || !current()) return stale;
    final token = await _channel.invokeMethod<String>(
      'chooseMissionDestination',
      {'extension': extension, 'sha256': sha256.convert(bytes).toString()},
    );
    if (token == null) return cancelled;
    var submitted = false;
    try {
      if (!await verified() || !current()) return stale;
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
