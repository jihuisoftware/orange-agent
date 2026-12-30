import 'dart:convert';
import 'dart:typed_data';

import 'src/rust/api/owned_node.dart' show OwnedDevice;
import 'src/rust/api/studio.dart' show StudioContext, StudioModelOption;
import 'studio_routing.dart';

/// Use the same eligibility and scoring rules as the composer. The daemon
/// independently resolves the opaque key before creating or consuming a ticket.
class DaemonModel {
  DaemonModel._(this.target, this.name, this.option);
  final String target, name;
  final StudioModelOption option;
  static final _digest = RegExp(r'^[0-9a-f]{64}$');

  static List<DaemonModel> directory(
    List entries, {
    required bool includeOwned,
  }) {
    final targets = <String>{};
    return entries
        .map((item) {
          final row = item as Map;
          final target = row['target'] as String;
          final name = row['name'] as String;
          final details = row['directory'] as Map;
          final sha = details['model_sha256'] as String;
          final raw = details['device'] as Map?;
          final device = raw == null
              ? null
              : OwnedDevice(
                  peer: raw['peer'] as String,
                  device: raw['device'] as String,
                  state: raw['state'] as String,
                  endpoint: raw['endpoint'] as String,
                  backend: raw['backend'] as String,
                  modelSha256: raw['model_sha256'] as String,
                );
          final state = details['availability'] as String;
          if (!targets.add(target) ||
              !_digest.hasMatch(sha) ||
              (device == null
                  ? target != 'local-$sha'
                  : !includeOwned ||
                        !target.startsWith('peer-') ||
                        !_digest.hasMatch(target.substring(5)) ||
                        device.modelSha256 != sha) ||
              (state == 'idle') != row['available']) {
            throw const FormatException('模型清单不一致');
          }
          return DaemonModel._(
            target,
            name,
            StudioModelOption(
              device: device,
              localModelId: device == null ? target : null,
              modelSha256: sha,
              contextTokens: details['context_tokens'] as int,
              availability: state,
              freeMib: details['free_mib'] as int?,
              latencyMs: details['latency_ms'] as int?,
              pathLabel: details['path_label'] as String?,
              networkReview: details['network_review'] as String?,
              recommended: details['recommended'] == true,
            ),
          );
        })
        .toList(growable: false);
  }

  String? restriction(ModelNeed need) =>
      need.restriction(option) ??
      switch (option.availability) {
        'idle' => null,
        'owner_wait' => '显卡忙碌，独立后台需等空闲后刷新',
        'unsupported' => '独立后台无法核对该设备状态',
        _ => availabilityLabel(option),
      };

  /// A directory refresh may keep the selection, never an old approval.
  /// A missing or changed target must be picked again.
  String? retainIn(List<DaemonModel> refreshed) {
    for (final model in refreshed) {
      final next = model.option;
      if (target == model.target &&
          next.device == option.device &&
          next.modelSha256 == option.modelSha256 &&
          next.networkReview == option.networkReview &&
          next.pathLabel == option.pathLabel) {
        return target;
      }
    }
    return null;
  }

  static ModelNeed need(String text, int limit) => ModelNeed.fromTurn(
    text,
    const [],
    StudioContext(
      ordinals: Uint32List(0),
      protocol: 'chat_completions',
      outputLimit: limit,
    ),
    utf8.encode(text.trim()).length,
    true,
  );

  /// Pairing identifiers belong to different profiles. Compare the
  /// underlying device, endpoint and weights for a recommendation only.
  static DaemonModel? forMission(
    List<DaemonModel> options,
    String objective,
    OwnedDevice? preferred,
  ) {
    final need = DaemonModel.need(objective, 256);
    final matches = options.where((row) {
      final device = row.option.device;
      return preferred != null &&
          device != null &&
          device.device == preferred.device &&
          device.endpoint == preferred.endpoint &&
          device.backend == preferred.backend &&
          device.modelSha256 == preferred.modelSha256;
    }).toList();
    if (preferred != null && matches.length != 1) return null;
    final best = need.suggest(
      (preferred == null ? options : matches).map((m) => m.option),
      RoutePreference.task,
      null,
      purpose: RoutePurpose.collaboration,
    );
    return options.where((m) => identical(m.option, best)).firstOrNull;
  }

  static DaemonModel? suggest(
    List<DaemonModel> models,
    ModelNeed need,
    RoutePreference preference,
  ) {
    final best = need.suggest(models.map((m) => m.option), preference, null);
    return models.where((m) => identical(m.option, best)).firstOrNull;
  }
}
