// The macOS window owns each Foundation activity. It does not prevent the machine from sleeping.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'src/rust/api/host.dart' as api;

class _ModelActivity {
  _ModelActivity(this.token);
  final String token;
  Timer? monitor;
  bool inspecting = false;
  final lastConfirmation = Stopwatch()..start();
  Future<void>? ending;
  Future<void> release() =>
      ending ??= finish().whenComplete(() => ending = null);
  Future<void> finish() async {
    await _channel.invokeMethod<void>('endModelActivity', {'token': token});
    monitor?.cancel();
  }
}

const _channel = MethodChannel('orange_agent/model_activity');
final _owned = <({String handle, String instance}), _ModelActivity>{};

Future<void> _retire(
  ({String handle, String instance}) key,
  _ModelActivity activity,
) async {
  if (!identical(_owned[key], activity)) return;
  await activity.release();
  if (identical(_owned[key], activity)) _owned.remove(key);
}

Future<api.ModelServiceView> startOwnedModel({
  required String handle,
  required String requestId,
}) async {
  if (!Platform.isMacOS) {
    return api.startModelService(handle: handle, requestId: requestId);
  }
  final token = await _channel.invokeMethod<String>('beginModelActivity');
  if (token == null || token.isEmpty) {
    throw StateError('Missing native model activity');
  }
  final hold = _ModelActivity(token);
  bool adopted = false;
  Object? firstFailure;
  try {
    final view = await api.startModelService(
      handle: handle,
      requestId: requestId,
    );
    final instance = view.instanceId;
    if (view.phase == 'ready' && instance != null) {
      final key = (handle: handle, instance: instance);
      if (!_owned.containsKey(key)) {
        _owned[key] = hold;
        adopted = true;
        hold.monitor = Timer.periodic(const Duration(seconds: 5), (_) async {
          if (hold.inspecting || !identical(_owned[key], hold)) return;
          hold.inspecting = true;
          try {
            bool done;
            try {
              final actual = await api.inspectModelService(handle: handle);
              done =
                  actual.instanceId != instance ||
                  !{'ready', 'starting', 'stopping'}.contains(actual.phase);
              if (!done) hold.lastConfirmation.reset();
            } on api.BridgeError catch (error) {
              done =
                  {
                    'STALE_HOST_HANDLE',
                    'HOST_UNAVAILABLE',
                    'MODEL_SERVICE_NOT_CONFIGURED',
                  }.contains(error.code) ||
                  hold.lastConfirmation.elapsed >= const Duration(seconds: 30);
            }
            if (done) await _retire(key, hold);
          } on PlatformException catch (error, stack) {
            FlutterError.reportError(
              FlutterErrorDetails(
                exception: error,
                stack: stack,
                library: 'model activity reconciliation',
              ),
            );
          } finally {
            hold.inspecting = false;
          }
        });
      }
    }
    return view;
  } catch (error) {
    firstFailure = error;
    rethrow;
  } finally {
    if (!adopted) {
      try {
        await hold.release();
      } catch (error, stack) {
        if (firstFailure == null) rethrow;
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stack,
            library: 'model activity cleanup',
          ),
        );
      }
    }
  }
}

Future<api.ModelServiceView> stopOwnedModel({
  required String handle,
  required String instanceId,
}) async {
  final view = await api.stopModelService(
    handle: handle,
    instanceId: instanceId,
  );
  if (view.phase == 'stopped') {
    final key = (handle: handle, instance: instanceId);
    final hold = _owned[key];
    if (hold != null) await _retire(key, hold);
  }
  return view;
}

Future<void> releaseHostActivities(String handle) async {
  for (final item
      in _owned.entries.where((e) => e.key.handle == handle).toList()) {
    await _retire(item.key, item.value);
  }
}
