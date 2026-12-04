import 'dart:convert';

import 'src/rust/api/host.dart' as api;

abstract interface class ThreadCommands {
  Future<String> locateThread(api.HostWorkspaceRef scope, String run);
  Future<api.AgentRunView> startThreadRun(
    api.HostWorkspaceRef scope,
    String? thread,
    String run,
    String prompt,
  );
}

mixin NativeThreadCommands implements ThreadCommands {
  String get handle;

  Future<Map<String, dynamic>> _command(
    api.HostWorkspaceRef? scope,
    Map<String, dynamic> command,
    String expected,
  ) async {
    final reply = jsonDecode(
      await api.hostRequestV1(
        handle: handle,
        workspace: scope,
        request: jsonEncode({'schema_version': 1, 'command': command}),
      ),
    );
    if (reply is! Map ||
        reply['schema_version'] != 1 ||
        reply['result'] is! Map<String, dynamic>) {
      throw const FormatException('Host 协议版本或回执格式不匹配');
    }
    final result = reply['result'] as Map<String, dynamic>;
    if (result['type'] == 'error') {
      throw api.BridgeError(
        code: 'HOST_${result['code']}'.toUpperCase(),
        correlationId: '',
      );
    }
    if (result['type'] != expected) throw const FormatException('Host 回执类型不匹配');
    return result;
  }

  @override
  Future<String> locateThread(api.HostWorkspaceRef scope, String run) async {
    final receipt = await _command(scope, {
      'type': 'locate_run',
      'run_id': run,
    }, 'run_receipt');
    final target = receipt['target'];
    if (target is! Map ||
        target['run_id'] != run ||
        target['thread_id'] is! String) {
      throw const FormatException('Host 返回了不同的运行');
    }
    return target['thread_id'] as String;
  }

  @override
  Future<api.AgentRunView> startThreadRun(
    api.HostWorkspaceRef scope,
    String? thread,
    String run,
    String prompt,
  ) async {
    final id = thread ?? 'thread:$run';
    if (thread == null) {
      final created = await _command(null, {
        'type': 'create_thread',
        'thread_id': id,
      }, 'thread_created');
      if (created['thread_id'] != id) {
        throw const FormatException('Host 返回了不同的线程');
      }
    }
    final receipt = await _command(scope, {
      'type': 'start_run',
      'target': {'thread_id': id, 'run_id': run},
      'instruction': prompt,
    }, 'run_receipt');
    final target = receipt['target'];
    if (target is! Map ||
        target['run_id'] != run ||
        target['thread_id'] != id) {
      throw const FormatException('Host 返回了不同的运行');
    }
    return api.inspectRun(handle: handle, runId: run);
  }
}
