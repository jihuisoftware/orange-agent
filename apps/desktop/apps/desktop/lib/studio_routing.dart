import 'dart:convert';

import 'package:crypto/crypto.dart';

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

/// Distinguish a renewed network grant even when it points to the same GPU.
/// Never store addresses, credentials, user text or discovery metadata.
String routeIdentity(StudioModelOption option) {
  final d = option.device;
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'task-model-v1',
            option.modelSha256,
            d == null ? 'local' : 'owned',
            if (d != null) ...[
              d.device,
              d.peer,
              d.backend,
              d.endpoint,
              option.pathLabel,
              option.networkReview,
            ],
          ]),
        ),
      )
      .toString();
}

String routeCategory(RoutePurpose purpose, TextTask task) =>
    purpose == RoutePurpose.chat ? task.name : purpose.name;

String routeCategoryName(String category) => switch (category) {
  'simple' => '日常问答',
  'coding' => '代码问答',
  'reasoning' => '分析写作',
  'project' => '工程开发',
  'reading' => '资料阅读',
  'collaboration' => '协作',
  'tools' => '工具摘要',
  'sales' => '销售问答',
  _ => '此类任务',
};

/// Task entry points have narrower capabilities than ordinary chat. A
/// suggestion never grants a tool permission or changes the active device.
enum RoutePurpose {
  chat,
  reading,
  collaboration,
  project,
  sales,
  tools;

  String? get guidance => switch (this) {
    chat => null,
    reading => '网页查找无需模型。分析选段可用本机通用模型或自有 9B，发送前另行预览。',
    collaboration => '协作分工可用本机通用模型或自有 9B。任务页仍需核对设备和预算。',
    project => '编译和隔离复测在本机执行。设备修复需在工程页另选自有 9B。',
    sales => '销售统计与报告在本机完成，无需模型。下方选择只用于对话。',
    tools => '插件在本机执行，结果摘要仅用本机模型。下方选择不会转发插件结果。',
  };

  String? mismatch(StudioModelOption option) {
    final device = option.device;
    return switch (this) {
      reading || collaboration when device != null && !isOwnedNine(device) =>
        '可用于聊天，当前任务的设备分析需自有 9B',
      reading || collaboration
          when device == null && option.modelSha256 != LocalWeights.small =>
        '可用于聊天，当前任务需本机通用模型',
      project when device != null && !isOwnedNine(device) =>
        '可用于代码问答，设备修复需自有 9B',
      tools when device != null => '可用于聊天，插件摘要仅限本机',
      _ => null,
    };
  }
}

int? gpuFloor(StudioModelOption option, {int output = 256}) =>
    option.device?.backend != 'nvidia-llama.cpp'
    ? null
    : switch (option.modelSha256) {
        LocalWeights.small => 1024,
        LocalWeights.nine when output > 4096 => 12288,
        LocalWeights.nine when output > 2048 => 11264,
        LocalWeights.nine => 10500,
        LocalWeights.large when output > 2048 => 15360,
        LocalWeights.large => 13500,
        _ => null,
      };

String? memoryLabel(StudioModelOption option, {int output = 256}) {
  final floor = gpuFloor(option, output: output);
  final free = option.freeMib;
  if (floor == null) return null;
  if (free == null) return '至少需 $floor MiB 显存';
  if (free < floor) return '空闲显存 $free MiB，还差 ${floor - free} MiB';
  return '空闲显存 $free MiB · 最低 $floor MiB';
}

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
      if (inputs.ordinals.length >
          (inputs.protocol.startsWith('https:')
              ? StudioBudget.maxExternalTurns
              : StudioBudget.maxTurns)) {
        return true;
      }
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
    r'```|编程|代码|单元测试|调试|编译|重构|修复.*(?:错误|报错|故障)|\b(?:rust|python|typescript|dart|flutter|debug|cargo|refactor|stacktrace)\b',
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
    bool valid, {
    TextTask? selectedTask,
  }) {
    final localOnly =
        requiresLocal(text) || restrictedHistory(turns, selection.ordinals);
    return ModelNeed(
      task:
          selectedTask ??
          (_code.hasMatch(text)
              ? TextTask.coding
              : (_complex.hasMatch(text) || bytes >= 1500
                    ? TextTask.reasoning
                    : TextTask.simple)),
      localOnly: localOnly,
      bytes: bytes,
      output: selection.outputLimit,
      valid: valid,
    );
  }

  // The directory advertises the base context. The host separately checks
  // extension support and live memory before reserving the requested size.
  int contextFor(StudioModelOption option) =>
      option.device != null &&
          option.contextTokens == StudioBudget.pairedContext &&
          option.networkReview == null &&
          output <= LocalWeights.chatLimit(option.modelSha256)
      ? StudioBudget.privateContext(output)
      : option.contextTokens;

  bool fits(StudioModelOption option) {
    final allowance = StudioBudget.input(contextFor(option), output);
    return valid && bytes >= 0 && allowance > 0 && bytes <= allowance;
  }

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
      final floor = gpuFloor(entry, output: output);
      if (entry.availability == 'idle' && floor != null) {
        if (entry.freeMib == null) return '未取得显存读数，请刷新';
        if (entry.freeMib! < floor) return '可用显存不足';
      }
    }
    if (entry.availability == 'owner_wait' &&
        device?.backend != 'nvidia-llama.cpp') {
      return '当前设备不支持等待显卡';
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
    OwnedDevice? preferred, {
    RoutePurpose purpose = RoutePurpose.chat,
    String? pinnedIdentity,
  }) {
    final usable = options
        .where(
          (entry) =>
              entry.availability == 'idle' &&
              restriction(entry) == null &&
              purpose.mismatch(entry) == null,
        )
        .toList();
    if (usable.isEmpty) return null;
    if (preference == RoutePreference.task && pinnedIdentity != null) {
      return usable
          .where((v) => routeIdentity(v) == pinnedIdentity)
          .firstOrNull;
    }
    if (preference == RoutePreference.task && preferred != null && !localOnly) {
      final pinned = usable.where((v) => v.device == preferred).firstOrNull;
      if (pinned != null) return pinned;
    }
    int tier(StudioModelOption v) {
      if (localOnly) return 0;
      if (preference == RoutePreference.task &&
          purpose == RoutePurpose.collaboration) {
        return v.device == null ? 1 : 0;
      }
      if (preference == RoutePreference.latency) {
        return v.device == null ? 0 : 1;
      }
      if (preference == RoutePreference.local ||
          (preference == RoutePreference.task && task == TextTask.simple)) {
        if (v.device == null) return 0;
        return switch (v.modelSha256) {
          LocalWeights.nine => 1,
          LocalWeights.large => 2,
          _ => 3,
        };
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
        final spare = (b.freeMib ?? 0).compareTo(a.freeMib ?? 0);
        if (spare != 0) return spare;
      }
      final speed = (a.latencyMs ?? 0x7fffffff).compareTo(
        b.latencyMs ?? 0x7fffffff,
      );
      if (speed != 0) return speed;
      final peer = (a.device?.peer ?? '').compareTo(b.device?.peer ?? '');
      return peer != 0 ? peer : a.modelSha256.compareTo(b.modelSha256);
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
      'denied' => '设备拒绝访问，请核对配对授权',
      'invalid' => '设备状态不一致，请刷新',
      'unreachable' => '暂时无法连接',
      _ => '状态异常',
    };
