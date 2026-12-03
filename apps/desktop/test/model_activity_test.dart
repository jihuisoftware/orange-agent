import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/model_activity.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class ActivityPeer implements RustLibApi {
  bool refusals = false;
  ModelServiceView view(String phase) => ModelServiceView(
    phase: phase,
    modelName: 'test',
    modelBytes: '1',
    installed: true,
    instanceId: 'owner',
  );
  @override
  Future<ModelServiceView> crateApiHostStartModelService({
    required String handle,
    required String requestId,
  }) async {
    if (refusals) {
      throw const BridgeError(
        code: 'MODEL_NOT_INSTALLED',
        correlationId: 'fixture',
      );
    }
    return view('ready');
  }

  @override
  Future<ModelServiceView> crateApiHostStopModelService({
    required String handle,
    required String instanceId,
  }) async => view('stopped');
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected native call');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a macOS activity belongs to one ready instance and releases on stop and start refusal', () async {
    const channel = MethodChannel('orange_agent/model_activity');
    final active = <String>{};
    int issued = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'beginModelActivity') {
        final token = 'native-${++issued}';
        active.add(token);
        return token;
      }
      expect(call.method, 'endModelActivity');
      expect(active.remove(call.arguments['token']), isTrue);
      return null;
    });
    final peer = ActivityPeer();
    RustLib.initMock(api: peer);
    try {
      await startOwnedModel(handle: 'h', requestId: 'a');
      await startOwnedModel(handle: 'h', requestId: 'a');
      expect(active, {'native-1'});
      await stopOwnedModel(handle: 'h', instanceId: 'owner');
      expect(active, isEmpty);
      peer.refusals = true;
      await expectLater(
        startOwnedModel(handle: 'h', requestId: 'b'),
        throwsA(isA<BridgeError>()),
      );
      expect(active, isEmpty);
    } finally {
      await releaseHostActivities('h');
      messenger.setMockMethodCallHandler(channel, null);
      RustLib.dispose();
    }
  }, skip: !Platform.isMacOS);
}
