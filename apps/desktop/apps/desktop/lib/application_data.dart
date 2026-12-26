import 'dart:io';

import 'package:flutter/services.dart';

Future<String> applicationDataDirectory() async {
  if (Platform.isMacOS) {
    final path = await const MethodChannel('orange_agent/platform')
        .invokeMethod<String>('applicationSupportDirectory');
    if (path == null || path.isEmpty) {
      throw StateError('DATA_DIRECTORY_UNAVAILABLE');
    }
    return path;
  }
  final base = Platform.isWindows
      ? Platform.environment['LOCALAPPDATA']
      : Platform.environment['XDG_DATA_HOME'] ??
            (Platform.environment['HOME'] == null
                ? null
                : '${Platform.environment['HOME']}/.local/share');
  if (base == null || base.isEmpty) {
    throw StateError('DATA_DIRECTORY_UNAVAILABLE');
  }
  return '$base${Platform.pathSeparator}OrangeAgent';
}
