import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/model_controller.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

// Explicit transport substitute: verifies UI scheduling, not process cleanup.
class ExitApi implements RustLibApi {
  int advances = 0, reads = 0;
  final failure = const BridgeError(
    code: 'MODEL_SERVICE_UNAVAILABLE',
    correlationId: 'owned-failure',
  );
  @override
  Future<AgentRunView> crateApiHostAdvanceRun({
    required String handle,
    required String runId,
    required String expectedRevision,
  }) async {
    advances++;
    throw failure;
  }

  @override
  Future<ModelServiceView> crateApiHostInspectModelService({
    required String handle,
  }) async {
    reads++;
    return const ModelServiceView(
      phase: 'stopped',
      modelName: 'owned',
      modelBytes: '4',
      installed: true,
      instanceId: 'owned-instance',
      failure: 'MODEL_CONTROL_HEARTBEAT_LOST',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected command: ${invocation.memberName}');
}

class WorkspaceRecoveryApi implements RustLibApi {
  WorkspaceRecoveryApi(this.failureCode);
  final String failureCode;
  int configurations = 0;

  @override
  Future<ModelServiceView> crateApiHostConfigureModelService({
    required String handle,
    required String contentsDirectory,
    required String ipcDirectory,
    required String osVersion,
  }) async {
    configurations++;
    if (configurations == 1) {
      throw BridgeError(code: failureCode, correlationId: 'workspace-recovery');
    }
    return const ModelServiceView(
      phase: 'idle',
      modelName: 'owned',
      modelBytes: '491400032',
      installed: true,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected command: ${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final code in [
    'WORKSPACE_CONFLICT',
    'WORKSPACE_PRIVATE_ROOT',
    'WORKSPACE_RECOVERY_REQUIRED',
    'MODEL_HOST_EXITED',
  ]) {
    test(
      'workspace change only retries a configuration conflict · $code',
      () async {
        const channel = MethodChannel('orange_agent/platform');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'modelServiceEnvironment');
          return {
            'contentsDirectory': '/tmp/app/Contents',
            'ipcDirectory': '/tmp/om',
            'osVersion': '27.2.0',
          };
        });
        final api = WorkspaceRecoveryApi(code);
        RustLib.initMock(api: api);
        final model = ModelController(
          'host',
          beforeStop: () => fail('unexpected stop'),
        );
        try {
          await model.configure();
          expect(model.view, isNull);
          final initialError = model.error;
          expect(initialError, isNotNull);
          model.startUnconfirmed = true;
          await model.retryAfterWorkspaceChange();
          expect(api.configurations, 1);
          model.startUnconfirmed = false;
          await Future.wait([
            model.retryAfterWorkspaceChange(),
            model.retryAfterWorkspaceChange(),
          ]);
          await model.retryAfterWorkspaceChange();
          if (code == 'WORKSPACE_CONFLICT') {
            expect(initialError, contains('重新选择'));
            expect(api.configurations, 2);
            expect(model.view?.phase, 'idle');
            expect(model.error, isNull);
          } else {
            expect(api.configurations, 1);
            expect(model.error, initialError);
          }
        } finally {
          model.dispose();
          RustLib.dispose();
          messenger.setMockMethodCallHandler(channel, null);
        }
      },
    );
  }

  test('studio requires an installed, confirmed, healthy instance', () {
    final model = ModelController('host', beforeStop: () {});
    addTearDown(model.dispose);
    ModelServiceView status({
      String? instance,
      String? failure,
      bool installed = true,
    }) => ModelServiceView(
      phase: 'ready',
      modelName: 'local',
      modelBytes: '4',
      installed: installed,
      instanceId: instance,
      failure: failure,
    );
    for (final invalid in [
      status(),
      status(instance: ''),
      status(instance: 'old', installed: false),
      status(instance: 'old', failure: 'MODEL_CONTROL_HEARTBEAT_LOST'),
    ]) {
      model.view = invalid;
      expect(model.readyForStudio, isFalse);
    }
    model.view = status(instance: 'live');
    expect(model.readyForStudio, isTrue);
    model.startUnconfirmed = true;
    expect(model.readyForStudio, isFalse);
    model.startUnconfirmed = false;
    model.error = 'unavailable';
    expect(model.readyForStudio, isFalse);
    model.error = null;
    model.stopping = true;
    expect(model.readyForStudio, isFalse);
  });

  test('separates disk pressure, filesystem quota, cache policy and a missing model', () {
    expect(describeModelFailureCode('MODEL_DISK_FULL'), contains('磁盘已满'));
    expect(
      describeModelFailureCode('MODEL_FILESYSTEM_QUOTA'),
      contains('账户的磁盘配额'),
    );
    expect(describeModelFailureCode('MODEL_CACHE_QUOTA'), contains('应用缓存限额'));
    expect(describeModelFailureCode('MODEL_NOT_INSTALLED'), contains('导入'));
    expect(
      describeModelFailureCode('MODEL_PLATFORM_UNAVAILABLE'),
      contains('架构'),
    );
  });
  test(
    'unavailable model refreshes stale ready state without replay or restart',
    () async {
      final api = ExitApi();
      RustLib.initMock(api: api);
      int stopSignals = 0;
      final models = ModelController(
        'host',
        beforeStop: () {
          stopSignals++;
        },
      );
      models.view = const ModelServiceView(
        phase: 'ready',
        modelName: 'owned',
        modelBytes: '4',
        installed: true,
        instanceId: 'owned-instance',
      );
      final commands = ManagedAgentCommands('host', models);
      await expectLater(
        commands.advance('run', '1'),
        throwsA(same(api.failure)),
      );
      expect(api.advances, 1);
      expect(api.reads, 1);
      expect(stopSignals, 0);
      expect(models.view!.phase, 'stopped');
      expect(models.view!.failure, 'MODEL_CONTROL_HEARTBEAT_LOST');
      expect(describeModelFailureCode(models.view!.failure!), contains('重新启动'));
      models.dispose();
      RustLib.dispose();
    },
  );
}
