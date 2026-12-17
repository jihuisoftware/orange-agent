import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';

typedef ImageText = ({String text, int uncertain, int count});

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
      final lines = reply['lines'];
      final uncertain = reply['uncertain'];
      if (lines is! List ||
          lines.length > 256 ||
          uncertain is! int ||
          uncertain < 0 ||
          uncertain > lines.length ||
          lines.any(
            (s) => s is! String || s.trim().isEmpty || s.contains('\x00'),
          )) {
        throw const FormatException('文字结果格式异常，已收起。');
      }
      final text = lines.join('\n');
      if (utf8.encode(text).length > 32768) {
        throw const FormatException('文字过多，请裁剪后分批提取。');
      }
      return (text: text, count: lines.length, uncertain: uncertain);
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
