import 'package:flutter/services.dart';

/// Only transient native grants are returned to the picker. Never send
/// a pathname, file extension, or unreviewed replacement bytes.
class DocumentCopies {
  DocumentCopies._(this.token, this.directory, this.review, this.count);
  final String token, directory;
  final List<String> review;
  final int count;
  bool _closed = false;
  static const _channel = MethodChannel('orange_agent/platform');

  factory DocumentCopies.reviewed(List<Map> rows) {
    if (rows.isEmpty || rows.length > 8) throw const FormatException('缺少所选文件。');
    final token = rows.first['copyToken'] as String;
    final folder = rows.first['directory'] as String;
    final review = <String>[];
    final unique = <String>{};
    for (final (i, row) in rows.indexed) {
      final name = row['copyName'] as String;
      final first = int.tryParse(row['original'] as String);
      if (token.isEmpty ||
          row['copyToken'] != token ||
          row['directory'] != folder ||
          !RegExp(r'^Orange-Files-[a-f0-9]{12}$').hasMatch(folder) ||
          !RegExp(
            r'^(文稿|阅读|表格|演示)-0[1-8]-[a-f0-9]{8}\.(txt|md|docx|pdf|csv|xlsx|pptx)$',
          ).hasMatch(name) ||
          !name.endsWith(
            '-${(row["sha256"] as String).substring(0, 8)}.${row["extension"]}',
          ) ||
          first == null ||
          first < 1 ||
          first > i + 1 ||
          rows[first - 1]['copyName'] != name ||
          rows[first - 1]['sha256'] != row['sha256'] ||
          unique.add(name) != (first == i + 1)) {
        throw const FormatException('无法核对整理方案，请重新选择文件。');
      }
      review.add(
        '${i + 1}. ${row["name"]} → ${first == i + 1 ? name : "与第 $first 份相同，跳过"}',
      );
    }
    return DocumentCopies._(
      token,
      folder,
      List.unmodifiable(review),
      unique.length,
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _channel.invokeMethod<void>('discardDocumentCopies', {
        'token': token,
      });
    } on PlatformException {
      // Expired, superseded, or already consumed. Native grants expire even
      // if a system sheet is still active and cannot be dismissed here.
    }
  }

  Future<String> publish(Future<bool> Function() authorized) async {
    if (_closed || !await authorized() || _closed) return '授权已失效，未提交。';
    final destination = await _channel.invokeMethod<String>(
      'chooseDocumentCopies',
      {'token': token},
    );
    if (destination == null) return '已取消，未复制文件。';
    if (_closed || !await authorized() || _closed) {
      await close();
      return '来源或授权已变化，未提交。';
    }
    _closed = true;
    try {
      final saved = await _channel.invokeMethod<int>('commitDocumentCopies', {
        'token': token,
        'destination': destination,
      });
      if (saved == count) return '已核验 $count 份副本，保存到 $directory。原文件未改动。';
    } on PlatformException {
      // Never send another write after a missing or ambiguous response.
    }
    return '未确认保存结果，请核对 $directory 中的副本和原文件。未重新提交。';
  }
}
