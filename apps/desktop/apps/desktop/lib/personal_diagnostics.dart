import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'src/rust/api/host.dart' show HostView, ModelServiceView;

/// Only typed service transitions are kept. No prompt, account or filesystem
/// event is retained, even temporarily, by the diagnostic recorder.
class PersonalDiagnostics {
  static const _phases = {
    'idle',
    'starting',
    'ready',
    'stopping',
    'stopped',
    'failed',
    'recovering',
  };
  static const _errors = {
    'MODEL_CONTROL_HEARTBEAT_LOST',
    'MODEL_CONTROL_SEND_FAILED',
    'MODEL_HOST_EXITED',
    'MODEL_BACKEND_EXITED',
    'MODEL_CONTROL_AUTH_FAILED',
    'MODEL_DIAGNOSTIC_UNAVAILABLE',
    'MODEL_SERVICE_NOT_PACKAGED',
    'MODEL_RECOVERY_REQUIRED',
    'MODEL_CLEANUP_UNCONFIRMED',
    'MODEL_INSTANCE_CHANGED',
    'MODEL_COMMAND_LIMIT',
  };
  final _events = <({String phase, String? error, bool installed})>[];

  void observe(ModelServiceView? view) {
    if (view == null) return;
    final event = (
      phase: _phases.contains(view.phase) ? view.phase : 'unknown',
      error: view.failure == null
          ? null
          : _errors.contains(view.failure)
          ? view.failure
          : 'unknown',
      installed: view.installed,
    );
    if (_events.lastOrNull == event) return;
    if (_events.length == 20) _events.removeAt(0);
    _events.add(event);
  }

  String snapshot(HostView host, {Map<String, String>? versions}) {
    final version = RegExp(r'^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$');
    final revision = RegExp(r'^[a-f0-9]{40}$');
    final os = Platform.operatingSystem;
    String releasedVersion(String field) {
      final value = versions?[field];
      return value != null && version.hasMatch(value) ? value : 'unknown';
    }

    return const JsonEncoder.withIndent('  ').convert({
      'schema': 'orange.personal-diagnostics.v1',
      'system': const {'macos', 'linux', 'windows'}.contains(os)
          ? os
          : 'unknown',
      'os_version': releasedVersion('os_version'),
      'desktop_version': releasedVersion('desktop_version'),
      'logical_processors': Platform.numberOfProcessors,
      'host_contract': host.contractVersion == 'desktop-host.v1'
          ? host.contractVersion
          : 'unknown',
      'runtime_version': version.hasMatch(host.runtimeVersion)
          ? host.runtimeVersion
          : 'unknown',
      'runtime_revision': revision.hasMatch(host.runtimeSourceCommit)
          ? host.runtimeSourceCommit
          : 'unknown',
      'read_tools': host.availableReadTools.length,
      'edit_tools': host.availableEditTools.length,
      'model_events': [
        for (final e in _events)
          {
            'phase': e.phase,
            'installed': e.installed,
            if (e.error != null) 'failure': e.error,
          },
      ],
    });
  }
}

class DiagnosticPreviewButton extends StatefulWidget {
  const DiagnosticPreviewButton({
    super.key,
    required this.host,
    required this.diagnostics,
  });
  final HostView host;
  final PersonalDiagnostics diagnostics;
  @override
  State<DiagnosticPreviewButton> createState() =>
      _DiagnosticPreviewButtonState();
}

class _DiagnosticPreviewButtonState extends State<DiagnosticPreviewButton> {
  bool busy = false;
  Future<void> showPreview() async {
    if (busy) return;
    final handle = widget.host.handle;
    setState(() => busy = true);
    try {
      Map<String, String>? versions;
      if (Platform.isMacOS) {
        try {
          versions = await const MethodChannel('orange_agent/platform')
              .invokeMapMethod<String, String>('diagnosticVersions');
        } on MissingPluginException {
          versions = null;
        } on PlatformException {
          versions = null;
        }
      }
      if (!mounted || widget.host.handle != handle) return;
      final text = widget.diagnostics.snapshot(widget.host, versions: versions);
      final save = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('本机诊断预览'),
          content: SingleChildScrollView(child: SelectableText(text)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('关闭'),
            ),
            if (Platform.isMacOS)
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('另存为 JSON'),
              ),
          ],
        ),
      );
      if (save != true || !mounted || widget.host.handle != handle) return;
      final exported = await const MethodChannel('orange_agent/platform')
          .invokeMethod<bool>('savePersonalDiagnostics', text);
      if (exported == true && mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('本机诊断已保存')));
      }
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('诊断保存失败，请检查保存位置后重试。')));
      }
    } on MissingPluginException {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('此版本仅支持预览，请手动复制诊断内容。')));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton.icon(
      onPressed: busy ? null : showPreview,
      icon: const Icon(Icons.troubleshoot_outlined),
      label: const Text('预览本机诊断'),
    ),
  );
}
