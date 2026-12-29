import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'owned_model.dart';
import 'studio_routing.dart';

/// Ephemeral payload for exactly one remote branch. The daemon binds the
/// ticket to the original endpoint, model and mission revision.
class DaemonDeviceStep {
  DaemonDeviceStep._(
    this.ticket,
    this.expires,
    this.question,
    this.limit,
    this.destination,
  );
  final String ticket, question, destination;
  final int expires, limit;

  factory DaemonDeviceStep.review(Map reply, Map mission) {
    final ticket = reply['ticket'],
        question = reply['question'],
        limit = reply['limit'];
    final endpoint = reply['endpoint'],
        path = reply['path'],
        expires = reply['expires'];
    final next = (mission['steps'] as List)
        .cast<Map>()
        .where((s) => s['state'] == 'ready' || s['state'] == 'repair')
        .firstOrNull;
    if (mission['device'] != true ||
        mission['state'] != 'active' ||
        reply['id'] != mission['id'] ||
        reply['revision'] != mission['revision'] ||
        reply['model_sha256'] != LocalWeights.nine ||
        reply['backend'] != 'nvidia-llama.cpp' ||
        endpoint is! String ||
        endpoint.isEmpty ||
        path is! String ||
        path.isEmpty ||
        ticket is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(ticket) ||
        question is! String ||
        question.trim().isEmpty ||
        utf8.encode(question).length > 3000 ||
        ModelNeed.requiresLocal(question) ||
        limit is! int ||
        limit != next?['limit'] ||
        expires is! String ||
        !ChatGateway.validUntil(expires)) {
      throw const FormatException('无法核对这一步的设备、内容或任务版本。未发送。');
    }
    return DaemonDeviceStep._(
      ticket,
      int.parse(expires),
      question,
      limit,
      '$path · $endpoint',
    );
  }

  Duration get remaining =>
      DateTime.fromMillisecondsSinceEpoch(expires * 1000)
          .difference(DateTime.now());
}

class DeviceStepReview extends StatelessWidget {
  const DeviceStepReview({
    super.key,
    required this.step,
    required this.cancel,
    required this.send,
  });
  final DaemonDeviceStep step;
  final VoidCallback? cancel, send;
  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Qwen3.5 9B · ${step.destination}'),
          Text('仅发送以下文本 · 本步最多 ${step.limit} 输出 token'),
          const Divider(),
          SelectableText(
            step.question,
            key: const ValueKey('daemon-device-payload'),
          ),
          Wrap(
            spacing: 10,
            children: [
              OutlinedButton(onPressed: cancel, child: const Text('放弃本次发送')),
              FilledButton(
                key: const ValueKey('daemon-device-send'),
                onPressed: send,
                child: const Text('仅发送这一步'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
