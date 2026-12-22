import 'package:orange_desktop/model_activity.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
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

Future<void> confirmedCleanup(
  String? handle,
  List<Directory> directories, {
  bool noHandleStopped = true,
  bool retainFixtures = false,
}) async {
  var confirmed = handle == null && noHandleStopped;
  try {
    if (handle != null) {
      try {
        var state = await inspectModelService(handle: handle);
        if (state.instanceId != null &&
            !{'idle', 'stopped'}.contains(state.phase)) {
          state = await stopOwnedModel(
            handle: handle,
            instanceId: state.instanceId!,
          );
        }
        confirmed = {'idle', 'stopped'}.contains(state.phase);
      } on BridgeError catch (error) {
        if (error.code == 'MODEL_SERVICE_NOT_CONFIGURED') {
          final record = File('${directories.first.path}/m/process.json');
          final history = File('${directories.first.path}/m/manager.json');
          final entries = await history.exists()
              ? (jsonDecode(await history.readAsString())
                        as Map<String, dynamic>)['entries']
                    as List<dynamic>
              : <dynamic>[];
          confirmed =
              entries.every((entry) => entry['phase'] == 'stopped') &&
              (!await record.exists() ||
                  (jsonDecode(await record.readAsString())
                          as Map<String, dynamic>)['phase'] ==
                      'stopped');
        } else {
          rethrow;
        }
      }
    }
  } finally {
    if (handle != null) {
      try {
        await closeHost(handle: handle);
      } finally {
        await releaseHostActivities(handle);
      }
    }
    if (confirmed && !retainFixtures) {
      for (final directory in directories) {
        await directory.delete(recursive: true);
      }
    } else if (confirmed) {
      debugPrint(
        jsonEncode({
          'managedFailureFixtures': directories.map((d) => d.path).toList(),
          'modelStopped': true,
        }),
      );
    } else {
      debugPrint(
        jsonEncode({
          'managedFailureFixtures': directories.map((d) => d.path).toList(),
          'modelStopped': false,
        }),
      );
    }
  }
  expect(
    confirmed,
    isTrue,
    reason: 'temporary state is removed only after confirmed process cleanup',
  );
}
