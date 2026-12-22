import 'dart:convert';

import 'src/rust/api/host.dart' as api;
import 'invocation_usage.dart';

abstract interface class ThreadCommands {
  Future<String> locateThread(api.HostWorkspaceRef scope, String run);
  Future<api.AgentRunView> startThreadRun(
    api.HostWorkspaceRef scope,
    String? thread,
    String run,
    String prompt,
  );
}

abstract interface class QuotationCommands implements ThreadCommands {
  Future<api.AgentRunView> startQuotedRun(
    api.HostWorkspaceRef scope,
    String? thread,
    String run,
    String prompt,
    List<String> paths,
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
  Future<RunInputReceipt> inputStatus(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  );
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

const readToolNames = <String, String>{
  'list_directory': '列举目录',
  'read_file': '读取文件',
  'search_files': '搜索文件名',
  'search_text': '搜索文本',
};
typedef ModelToolView = ({String revision, Set<String> tools});
typedef PauseDecision = ({String id, String state, String? reason});
typedef RunLimits = ({
  int steps,
  int maxSteps,
  int calls,
  int maxCalls,
  String deadline,
});

abstract interface class RunControlCommands implements ThreadCommands {
  Future<PauseDecision?> activePause(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
  );
  Future<PauseDecision> pauseStatus(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  );
  Future<PauseDecision> pauseCommand(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id, {
    required bool resume,
  });
  Future<ModelToolView> toolView(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
  );
  Future<ModelToolView> setToolView(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
    String expected,
    Set<String> selected,
  );
  Future<RunLimits> runLimits(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
  );
}

mixin NativeThreadCommands
    implements
        RunInputCommands,
        RunControlCommands,
        QuotationCommands,
        InvocationUsageCommands {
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
  Future<InvocationPage> invocationPage(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    UsageCursor? cursor,
  ) async {
    final target = {'thread_id': thread, 'run_id': run};
    final result = await _command(scope, {
      'type': 'reconnect',
      'target': target,
      'limit': 24,
      'cursor': cursor == null
          ? null
          : {
              'target': target,
              'after': cursor.after,
              'through': cursor.through,
            },
    }, 'events');
    return decodeInvocationPage(result['page'], thread, run, cursor);
  }

  @override
  Future<InvocationUsage> invocationUsage(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  ) async {
    final result = await _command(scope, {
      'type': 'invocation_attribution',
      'target': {'thread_id': thread, 'run_id': run},
      'invocation_id': id,
    }, 'invocation_attribution');
    return decodeInvocationUsage(result, thread, run, id);
  }

  bool _target(dynamic row, String thread, String run) =>
      row is Map &&
      row['target'] is Map &&
      row['target']['thread_id'] == thread &&
      row['target']['run_id'] == run;
  PauseDecision _pause(dynamic row, String thread, String run) {
    if (!_target(row, thread, run) ||
        row['pause_id'] is! String ||
        !{'requested', 'paused', 'resumed', 'ended'}.contains(row['state']) ||
        ((row['state'] == 'ended') != (row['end_reason'] is String))) {
      throw const FormatException('暂停回执不匹配');
    }
    return (
      id: row['pause_id'] as String,
      state: row['state'] as String,
      reason: row['end_reason'] as String?,
    );
  }

  @override
  Future<PauseDecision?> activePause(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
  ) async {
    final r = await _command(scope, {
      'type': 'active_pause',
      'target': {'thread_id': thread, 'run_id': run},
    }, 'active_pause');
    if (!_target(r, thread, run)) {
      throw const FormatException('暂停记录不属于当前运行');
    }
    return r['receipt'] == null ? null : _pause(r['receipt'], thread, run);
  }

  @override
  Future<PauseDecision> pauseStatus(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  ) async {
    final r = await _command(scope, {
      'type': 'pause_status',
      'target': {'thread_id': thread, 'run_id': run},
      'pause_id': id,
    }, 'pause');
    final receipt = _pause(r['receipt'], thread, run);
    if (receipt.id != id) {
      throw const FormatException('操作回执编号不匹配');
    }
    return receipt;
  }

  @override
  Future<PauseDecision> pauseCommand(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id, {
    required bool resume,
  }) async {
    final r = await _command(scope, {
      'type': resume ? 'resume_run' : 'pause_run',
      'target': {'thread_id': thread, 'run_id': run},
      'pause_id': id,
    }, 'pause');
    final value = _pause(r['receipt'], thread, run);
    if (value.id != id) {
      throw const FormatException('收到不同暂停请求的回执');
    }
    return value;
  }

  ModelToolView _toolView(dynamic v, String thread, String run) {
    if (!_target(v, thread, run) ||
        v['revision'] is! String ||
        !RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(v['revision'] as String) ||
        v['tools'] is! List) {
      throw const FormatException('工具视图格式不匹配');
    }
    final raw = v['tools'] as List;
    if (raw.length > 4 ||
        !raw.every(readToolNames.containsKey) ||
        raw.toSet().length != raw.length) {
      throw const FormatException('工具视图包含未知工具');
    }
    return (
      revision: v['revision'] as String,
      tools: raw.cast<String>().toSet(),
    );
  }

  @override
  Future<ModelToolView> toolView(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
  ) async {
    final r = await _command(scope, {
      'type': 'read_tool_view',
      'target': {'thread_id': thread, 'run_id': run},
    }, 'tool_view');
    return _toolView(r['view'], thread, run);
  }

  @override
  Future<ModelToolView> setToolView(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
    String expected,
    Set<String> selected,
  ) async {
    final names = selected.toList()..sort();
    final r = await _command(scope, {
      'type': 'select_tool_view',
      'target': {'thread_id': thread, 'run_id': run},
      'change_id': id,
      'expected_revision': expected,
      'tools': names,
    }, 'tool_view');
    final v = _toolView(r['view'], thread, run);
    if (v.tools.length != selected.length ||
        !v.tools.containsAll(selected) ||
        BigInt.parse(v.revision) != BigInt.parse(expected) + BigInt.one) {
      throw const FormatException('已保存的工具修订不匹配');
    }
    return v;
  }

  @override
  Future<RunLimits> runLimits(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
  ) async {
    final result = await _command(scope, {
      'type': 'run_control',
      'target': {'thread_id': thread, 'run_id': run},
    }, 'control');
    final v = result['snapshot'];
    if (!_target(v, thread, run) ||
        [
          'steps',
          'max_steps',
          'model_invocations',
          'max_model_invocations',
        ].any((k) => v[k] is! int || (v[k] as int) < 0) ||
        v['deadline_unix'] is! String) {
      throw const FormatException('运行限额格式不匹配');
    }
    return (
      steps: v['steps'] as int,
      maxSteps: v['max_steps'] as int,
      calls: v['model_invocations'] as int,
      maxCalls: v['max_model_invocations'] as int,
      deadline: v['deadline_unix'] as String,
    );
  }

  @override
  Future<RunInputReceipt> inputStatus(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  ) async {
    final r = await _command(scope, {
      'type': 'input_status',
      'target': {'thread_id': thread, 'run_id': run},
      'input_id': id,
    }, 'input');
    final receipt = RunInputReceipt.fromWire(r['receipt'], thread, run);
    if (receipt.id != id) {
      throw const FormatException('操作回执编号不匹配');
    }
    return receipt;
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
    return _start(scope, thread, run, prompt, null);
  }

  @override
  Future<api.AgentRunView> startQuotedRun(
    api.HostWorkspaceRef scope,
    String? thread,
    String run,
    String prompt,
    List<String> paths,
  ) => _start(scope, thread, run, prompt, paths);

  Future<api.AgentRunView> _start(
    api.HostWorkspaceRef scope,
    String? thread,
    String run,
    String prompt,
    List<String>? paths,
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
      'type': paths == null ? 'start_run' : 'start_quoted_run',
      'paths': ?paths,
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
