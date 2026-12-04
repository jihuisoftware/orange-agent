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

class RunInputReceipt {
  const RunInputReceipt(this.id, this.state);
  final String id;
  final String state;
  factory RunInputReceipt.fromWire(dynamic row, String thread, String run) {
    if (row is! Map ||
        row['target'] is! Map ||
        row['target']['thread_id'] != thread ||
        row['target']['run_id'] != run ||
        row['input_id'] is! String ||
        !{'queued', 'applied', 'discarded'}.contains(row['state']) ||
        ((row['state'] == 'applied') != (row['invocation_id'] is String)) ||
        ((row['state'] == 'discarded') != (row['terminal_phase'] is String))) {
      throw const FormatException('指令回执格式不匹配');
    }
    return RunInputReceipt(row['input_id'] as String, row['state'] as String);
  }
}

class RunInputPage {
  const RunInputPage(this.receipts, this.before);
  final List<RunInputReceipt> receipts;
  final String? before;
}

abstract interface class RunInputCommands implements ThreadCommands {
  Future<RunInputReceipt> queueInput(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
    String text,
  );
  Future<RunInputPage> inputHistory(
    api.HostWorkspaceRef scope,
    String thread,
    String run, {
    String? before,
  });
}

mixin NativeThreadCommands implements RunInputCommands {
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
  Future<RunInputReceipt> queueInput(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
    String text,
  ) async {
    final reply = await _command(scope, {
      'type': 'queue_input',
      'target': {'thread_id': thread, 'run_id': run},
      'input_id': id,
      'text': text,
    }, 'input');
    final receipt = RunInputReceipt.fromWire(reply['receipt'], thread, run);
    if (receipt.id != id) {
      throw const FormatException('收到不同指令的回执');
    }
    return receipt;
  }

  @override
  Future<RunInputPage> inputHistory(
    api.HostWorkspaceRef scope,
    String thread,
    String run, {
    String? before,
  }) async {
    final target = {'thread_id': thread, 'run_id': run};
    final reply = await _command(scope, {
      'type': 'input_history',
      'target': target,
      if (before != null) 'cursor': {'target': target, 'before': before},
      'limit': 8,
    }, 'input_history');
    final page = reply['page'];
    if (page is! Map ||
        page['target'] is! Map ||
        page['target']['thread_id'] != thread ||
        page['target']['run_id'] != run ||
        page['receipts'] is! List ||
        (page['receipts'] as List).length > 8) {
      throw const FormatException('指令历史格式不匹配');
    }
    final receipts = (page['receipts'] as List)
        .map((r) => RunInputReceipt.fromWire(r, thread, run))
        .toList();
    final next = page['next'];
    if (next != null &&
        (next is! Map ||
            next['target'] is! Map ||
            next['target']['thread_id'] != thread ||
            next['target']['run_id'] != run ||
            receipts.isEmpty ||
            next['before'] != receipts.last.id ||
            next['before'] == before)) {
      throw const FormatException('指令历史游标不匹配');
    }
    return RunInputPage(
      receipts,
      next == null ? null : next['before'] as String,
    );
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
