import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';

typedef ImageTextLine = ({String text, Rect bounds, bool uncertain});
typedef LineMatch = ({int first, int last});

class ImageText {
  ImageText(Iterable<ImageTextLine> input) : lines = List.unmodifiable(input);

  final List<ImageTextLine> lines;
  int get count => lines.length;
  int get uncertain => lines.where((line) => line.uncertain).length;
  String get text => lines.map((line) => line.text).join('\n');

  /// Only whole, consecutive lines count. Preserve case, punctuation, signs,
  /// decimal points and word breaks. A match is not proof of correctness.
  LineMatch? match(String answer) {
    final spacing = RegExp(r'\s+');
    String normalize(String value) => value.trim().replaceAll(spacing, ' ');
    final target = normalize(answer);
    if (target.isEmpty) return null;
    final normalized = lines.map((line) => normalize(line.text)).toList();
    for (var first = 0; first < count; first++) {
      var offset = 0;
      for (var i = first; i < count; i++) {
        if (!target.startsWith(normalized[i], offset)) break;
        offset += normalized[i].length;
        if (offset == target.length) return (first: first, last: i);
        if (target[offset] != ' ') break;
        offset++;
      }
    }
    return null;
  }
}

ImageText _decode(Map<String, dynamic> reply) {
  const invalid = FormatException('文字和位置无法核对，已收起结果。');
  final lines = reply['lines'];
  final regions = reply['regions'];
  if (lines is! List ||
      regions is! List ||
      lines.length > 256 ||
      lines.length != regions.length) {
    throw invalid;
  }
  final result = <ImageTextLine>[];
  var bytes = 0;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final region = regions[i];
    if (line is! String ||
        line.trim().isEmpty ||
        line.contains(RegExp(r'[\x00\r\n\u2028\u2029]')) ||
        region is! List ||
        region.length != 5 ||
        region.any((v) => v is! num || !v.isFinite || v < 0 || v > 1)) {
      throw invalid;
    }
    bytes += utf8.encode(line).length + (i == 0 ? 0 : 1);
    if (bytes > 32768) throw const FormatException('文字过多，请裁剪后分批提取。');
    final v = region.cast<num>().map((n) => n.toDouble()).toList();
    final bounds = Rect.fromLTRB(v[0], v[1], v[2], v[3]);
    if (bounds.isEmpty) throw invalid;
    result.add((text: line, bounds: bounds, uncertain: v[4] < .75));
  }
  return ImageText(result);
}

/// Only the already inspected snapshot goes to Vision, never a file path,
/// question or session. A request belongs to a single visible preview.
class ImageTextRequest {
  static const _channel = MethodChannel('orange_agent/image_text');
  final String _id = _newId();
  bool _started = false;
  bool _cancelled = false;

  static String _newId() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  Future<void> cancel() async {
    if (_cancelled) return;
    _cancelled = true;
    if (!_started) return;
    try {
      await _channel.invokeMethod<bool>('cancel', {'id': _id});
    } on PlatformException {
      // A closing engine may not acknowledge cancellation. Late output is
      // rejected locally even if the system request finishes in the meantime.
    } on MissingPluginException {
      // There is no native channel after the window closes.
    }
  }

  Future<ImageText> read(Uint8List bytes, String digest) async {
    if (_started || _cancelled) throw StateError('Consumed image request');
    _started = true;
    try {
      final reply = await _channel
          .invokeMapMethod<String, dynamic>('recognize', {
            'id': _id,
            'sha256': digest,
            'content': bytes,
          })
          .timeout(const Duration(seconds: 90));
      if (_cancelled) throw const FormatException('本次提取已取消。');
      if (reply == null || reply['id'] != _id || reply['sha256'] != digest) {
        throw const FormatException('无法核对提取结果，请重新选择图片。');
      }
      return _decode(reply);
    } on TimeoutException {
      unawaited(cancel());
      throw const FormatException('文字提取超时，已停止等待。');
    } on MissingPluginException {
      throw const FormatException('此版本缺少本机文字识别组件。');
    } on PlatformException catch (e) {
      throw FormatException(switch (e.code) {
        'OCR_BUSY' => '上一次文字识别仍在收尾，请稍后再试。',
        'OCR_IMAGE' => '无法核对图片快照，请重新选择。',
        'OCR_LIMIT' => '文字过多，请裁剪后分批提取。',
        'OCR_CANCELLED' => '已取消提取。',
        _ => '本机文字识别暂时不可用，请稍后重试。',
      });
    }
  }
}
