import 'dart:convert';

import 'package:flutter/material.dart';

import 'daemon_missions.dart';
import 'personal_task.dart';
import 'mission_checklist.dart';
import 'src/rust/api/owned_node.dart' show OwnedDevice;
import 'src/rust/api/host.dart' show agentdRequest;
import 'src/rust/api/studio.dart';

/// Route-scoped access to one mission. The directory grant belongs to
/// openIndependentService. Only Rust can bind a ticket to a saved draft.
class StudioDelegation {
  StudioDelegation({
    required this.handle,
    required this.profile,
    required this.current,
    this.draft,
    this.source,
    this.memory,
    this.preferredDevice,
    StudioServiceLink? focus,
  }) : _tag = focus?.tag {
    if (focus != null
        ? !focus.isDelegation || source != null || draft != null
        : source == null || source!.ordinals.isNotEmpty || draft == null) {
      throw StateError('Invalid mission handoff');
    }
  }

  final String handle, profile;
  final bool Function() current;
  final StudioServiceSource? source;
  final MissionMemory? memory;
  final OwnedDevice? preferredDevice;
  final String? draft;
  String? _tag;

  Future<String> send(
    String directory,
    String? instance,
    String raw, [
    StudioMissionCheck? check,
  ]) async {
    if (!current() || directory != profile) throw StateError('Source changed');
    final op = (jsonDecode(raw) as Map)['op'];
    if (op == 'discard' || (op == 'models' && source != null)) {
      return agentdRequest(
        profile: profile,
        instance: instance,
        commandJson: raw,
      );
    }
    final creating =
        op == 'preview_mission' ||
        op == 'preview_device_mission' ||
        op == 'delegate_mission';
    if (creating && source == null ||
        !creating && op != 'status' && _tag == null) {
      throw StateError('Missing source');
    }
    final result = await studioServiceRequestV2(
      handle: handle,
      profile: profile,
      instance: instance,
      commandJson: raw,
      source: creating ? source : null,
      focus: creating ? null : _tag,
      missionCheck: check,
    );
    if (!current()) throw StateError('Source changed');
    if (op == 'preview_mission' || op == 'preview_device_mission') {
      final reply = jsonDecode(result) as Map;
      if (reply['error'] == null && reply['instance'] == instance) {
        _tag = reply['value']['studio_tag'] as String;
      }
    }
    return result;
  }

  Future<Widget> connect() async {
    final status = jsonDecode(
      await send(profile, null, jsonEncode({'op': 'status'})),
    ) as Map;
    if (status['version'] != 1 ||
        status['error'] != null ||
        status['value']['missions'] != true) {
      throw const FormatException('请连接已启用 --missions 的独立服务。');
    }
    final instance = status['instance'] as String;
    String? original;
    if (_tag != null) {
      final list = jsonDecode(
        await send(profile, instance, jsonEncode({'op': 'delegated_missions'})),
      ) as Map;
      if (list['version'] != 1 ||
          list['instance'] != instance ||
          list['error'] != null ||
          list['value'] is! List ||
          (list['value'] as List).length != 1) {
        throw const FormatException('未能核对原协作记录。请检查原后台服务，未重新提交。');
      }
      original = list['value'][0]['id'] as String;
    }
    return DaemonMissions(
      profile: profile,
      instance: instance,
      send: send,
      sendChecked: send,
      memory: memory,
      preferredDevice: preferredDevice,
      owned: status['value']['owned'] == true,
      local: const {
        'attached',
        'ready',
      }.contains(status['value']['local']?['state']),
      initialObjective: draft,
      original: original,
      current: current,
    );
  }
}
