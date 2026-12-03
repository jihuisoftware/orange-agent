import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

Future<Directory> managedFixtureState() async {
  const platform = MethodChannel('orange_agent/platform');
  final root = await platform.invokeMethod<String>(
    'applicationSupportDirectory',
  );
  if (root == null ||
      !root.startsWith('/') ||
      root.split('/').last != 'OrangeAgent') {
    throw StateError('Native private application support location unavailable');
  }
  // The product directory is never created or modified by this fixture.
  final parent = await Directory(root).parent.create(recursive: true);
  return parent.createTemp('OrangeAgent-managed-test-');
}

Map<String, Object?> failureFacts(Object error) => {
  'type': error.runtimeType.toString(),
  if (error is BridgeError) 'code': error.code,
};

Future<void> cleanupAfter(
  Object? primary,
  Future<void> Function() cleanup,
) async {
  try {
    await cleanup();
  } catch (error) {
    debugPrint(
      jsonEncode({
        'managedCleanupFailure': failureFacts(error),
        if (primary != null) 'primaryFailure': failureFacts(primary),
      }),
    );
    if (primary == null) rethrow;
  }
}
