import 'owned_model.dart';
import 'studio_budget.dart';
import 'owned_path.dart';
import 'src/rust/api/owned_node.dart';
import 'src/rust/api/studio.dart';

/// Advice only. No HTTP client, order, API key, prompt, or fallback executor
/// is part of a routing decision. Only a fresh native snapshot is eligible.
enum RoutePreference {
  task('按任务推荐'),
  local('优先本机'),
  quality('优先较大模型'),
  latency('优先低延迟');

  const RoutePreference(this.title);
  final String title;
}

enum TextTask { simple, coding, reasoning }

class ModelNeed {
  const ModelNeed({
    this.task = TextTask.simple,
    this.localOnly = false,
    this.bytes = 0,
    this.output = 256,
    this.valid = true,
  });

  final TextTask task;
  final bool localOnly, valid;
  final int bytes, output;

  // The marker survives labels, quoted history and JSON excerpts. This is
  // a guard against accidental sharing, not a general secret detector.
  static const localMarker = '[仅本机] ';
  static const _markerPattern = r'[\[【［]\s*(?:仅本机|local[- ]only)\s*[\]】］]';
  static final _marker = RegExp(_markerPattern, caseSensitive: false);
  static final _header = RegExp(r'^\s*' + _markerPattern, caseSensitive: false);
  static final _private = RegExp(
    '$_markerPattern'
    r'''|-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----'''
    r'''|(?:api[ _-]?key|password|passphrase|(?:access|refresh|id|x-auth)[ _-]?token|client[ _-]?secret|secret[ _-]?access[ _-]?key|private[ _-]?key|密码|密钥|口令|私钥)(?:\\?["'])?\s*[:=：]\s*\S'''
    r'''|authorization(?:\\?["'])?\s*[:=：]\s*(?:\\?["'])?(?:bearer|basic|token)\s+\S'''
    r'''|(?:https?|postgres(?:ql)?|mysql|redis|mongodb(?:\+srv)?)://[^/\s<>:@]+:[^/\s<>@]+@''',
    caseSensitive: false,
  );
  static bool marked(String text) => _marker.hasMatch(text);
  static bool localHeader(String text) => _header.hasMatch(text);
  static bool requiresLocal(String text) => _private.hasMatch(text);
  static const privateNotice = '仅本机标记或疑似凭据，请使用内置本机模型或移除敏感内容。';

  /// Inspect only the dependency chain. Ancestors are never copied into the
  /// outgoing prompt. Independent turns in the same session stay selectable.
  static bool restrictedHistory(
    List<StudioTurn> turns,
    Iterable<int> ordinals, {
    bool requireLocalOrigin = false,
  }) {
    final pending = ordinals.toList();
    final seen = <int>{};
    while (pending.isNotEmpty) {
      final n = pending.removeLast();
      if (!seen.add(n)) continue;
      if (n < 1 || n > turns.length) return true;
      final turn = turns[n - 1];
      if (requiresLocal(turn.question) || requiresLocal(turn.answer)) {
        return true;
      }
      final inputs = turn.usage?.selection;
      if (inputs == null) {
        if (n != 1 || requireLocalOrigin) return true;
        continue;
      }
      if (requireLocalOrigin &&
          !const {'chat_completions', 'responses'}.contains(inputs.protocol)) {
        return true;
      }
      if (inputs.ordinals.length > 8) return true;
      var previous = 0;
      for (final ref in inputs.ordinals) {
        if (ref <= previous || ref >= n) return true;
        previous = ref;
        pending.add(ref);
      }
    }
    return false;
  }

  static final _code = RegExp(
    r'```|编程|代码|单元测试|调试|编译|修复.*错误|\b(?:rust|python|typescript|flutter|debug|cargo|refactor|stacktrace)\b',
    caseSensitive: false,
  );
  static final _complex = RegExp(
    r'推理|论证|架构|仔细分析|详细比较|逐步|\b(?:analyze|architecture|reasoning|compare)\b',
    caseSensitive: false,
  );

  factory ModelNeed.fromTurn(
    String text,
    List<StudioTurn> turns,
    StudioContext selection,
    int bytes,
    bool valid,
  ) {
    final localOnly =
        requiresLocal(text) || restrictedHistory(turns, selection.ordinals);
    return ModelNeed(
      task: _code.hasMatch(text)
          ? TextTask.coding
          : (_complex.hasMatch(text) || bytes >= 1500
                ? TextTask.reasoning
                : TextTask.simple),
      localOnly: localOnly,
      bytes: bytes,
      output: selection.outputLimit,
      valid: valid,
    );
  }

  bool fits(StudioModelOption option) =>
      valid &&
      bytes >= 0 &&
      StudioBudget.input(option.contextTokens, output) > 0 &&
      bytes <= StudioBudget.input(option.contextTokens, output);

  /// Only idle options are recommended. Manual waits are limited to the
  /// existing owner GPU path; an invalid model or network pin is never a wait.
  String? restriction(StudioModelOption entry) {
    final device = entry.device;
    if (device == null) {
      if (entry.localModelId?.isNotEmpty != true ||
          entry.networkReview != null) {
        return '本机模型连接已变化';
      }
    } else {
      if (localOnly) return privateNotice;
      if (!isOwnedTextDevice(device) ||
          device.modelSha256 != entry.modelSha256 ||
          entry.localModelId != null) {
        return '配对、模型或运行环境不匹配';
      }
      if (OwnedPath.fromOption(entry) == null) return '网络授权待核对';
      if (entry.availability == 'idle' &&
          entry.modelSha256 == LocalWeights.nine &&
          (entry.freeMib ?? 0) < 10500) {
        return '9B 需要确认至少 10500 MiB 空闲显存';
      }
    }
    if (!fits(entry)) return '请减少引用内容或降低输出上限';
    return switch (entry.availability) {
      'idle' => null,
      'owner_wait' when device?.backend == 'nvidia-llama.cpp' => null,
      'unsupported' when device != null => null,
      _ => availabilityLabel(entry),
    };
  }

  /// Byte count is a conservative hint. The model host checks exact capacity.
  StudioModelOption? suggest(
    Iterable<StudioModelOption> options,
    RoutePreference preference,
    OwnedDevice? preferred,
  ) {
    final usable = options
        .where(
          (entry) => entry.availability == 'idle' && restriction(entry) == null,
        )
        .toList();
    if (usable.isEmpty) return null;
    if (preference == RoutePreference.task && preferred != null && !localOnly) {
      final pinned = usable.where((v) => v.device == preferred).firstOrNull;
      if (pinned != null) return pinned;
    }
    int tier(StudioModelOption v) {
      if (localOnly) return 0;
      if (preference == RoutePreference.local ||
          preference == RoutePreference.latency ||
          (preference == RoutePreference.task && task == TextTask.simple)) {
        return v.device == null ? 0 : 1;
      }
      if (preference == RoutePreference.task &&
          task == TextTask.coding &&
          v.device == null &&
          v.modelSha256 == LocalWeights.coder) {
        return 0;
      }
      return switch (v.modelSha256) {
        LocalWeights.large => 1,
        LocalWeights.nine => 2,
        _ => v.device == null ? 3 : 4,
      };
    }

    usable.sort((a, b) {
      final weight = tier(a).compareTo(tier(b));
      if (weight != 0) return weight;
      if (preference != RoutePreference.latency) {
        final native = b.recommended == a.recommended
            ? 0
            : (a.recommended ? -1 : 1);
        if (native != 0) return native;
      }
      final speed = (a.latencyMs ?? 0x7fffffff).compareTo(
        b.latencyMs ?? 0x7fffffff,
      );
      if (speed != 0) return speed;
      return (a.device?.peer ?? '').compareTo(b.device?.peer ?? '');
    });
    return usable.first;
  }
}

String availabilityLabel(StudioModelOption option) =>
    switch (option.availability) {
      'idle' => option.latencyMs == null ? '可用' : '可用 · ${option.latencyMs} ms',
      'owner_wait' => '可等待显卡释放 · 最多 30 秒',
      'busy' || 'gpu_busy' => '设备忙碌',
      'paused' => '已暂停',
      'memory_low' => '可用显存不足',
      'quarantined' => '等待资源回收',
      'scheduled' => '计划任务优先',
      'unsupported' => '仅支持手动选择',
      'probe_unavailable' => '显卡状态待核对',
      'closing' => '正在关闭',
      'link_pending' => '请先完成网络授权或撤销',
      'unreachable' => '暂时无法连接',
      _ => '状态异常',
    };
