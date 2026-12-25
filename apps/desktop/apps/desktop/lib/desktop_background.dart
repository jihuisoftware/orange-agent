// Native menu receives counters only. Host commands are bound to the current
// handle; no prompt, account ID, project name or model output is sent to AppKit.
import 'dart:async';

import 'package:flutter/services.dart';

import 'model_controller.dart';
import 'src/rust/api/host.dart';

class DesktopBackground {
  DesktopBackground(this.handle, this.model, this.save);
  final String handle;
  final ModelController? model;
  final Future<bool> Function() save;
  static const channel = MethodChannel('orange_agent/background');
  bool _closed = false;
  bool _hidden = false;
  int _generation = 0;
  void start() {
    channel.setMethodCallHandler(_action);
  }

  void dispose() {
    _closed = true;
    ++_generation;
    channel.setMethodCallHandler(null);
  }

  Future<bool> _action(MethodCall call) async {
    if (_closed) return false;
    try {
      switch (call.method) {
        case 'hidden':
          _hidden = true;
          unawaited(_listen(++_generation));
          return true;
        case 'visible':
          _hidden = false;
          _generation++;
          return true;
        case 'prepareQuit':
          if (!await save() || _closed) return false;
          await controlHostDispatch(handle: handle, action: 'suspend');
          if (_closed) return false;
          await closeHost(handle: handle);
          return true;
        case 'suspend':
        case 'resume':
          if (!_hidden) return false;
          await controlHostDispatch(handle: handle, action: call.method);
          return !_closed;
        case 'release':
        case 'idle':
          if (!_hidden || model == null) return false;
          return await model!.releaseUnused(automatic: call.method == 'idle');
        default:
          return false;
      }
    } catch (_) {
      return false;
    }
  }

  Future<void> _listen(int generation) async {
    var cursor = '0';
    var completed = 0;
    bool current() => !_closed && _hidden && generation == _generation;
    try {
      while (current()) {
        final frame = await watchHostActivity(
          handle: handle,
          after: cursor,
          waitMs: cursor == '0' ? 0 : 20000,
        );
        if (!current()) return;
        cursor = frame.sequence;
        if (!frame.reset) {
          completed += frame.events
              .where(
                (e) => e.kind == 'job_settled' || e.kind == 'mission_settled',
              )
              .length;
        }
        await channel.invokeMethod<void>('status', {
          'active': frame.activeJobs + (frame.runningId == null ? 0 : 1),
          'paused': frame.suspended,
          'updates': completed,
          'issue': frame.issue != null || frame.blocked.isNotEmpty,
          'model': model?.view?.phase == 'ready',
        });
        if (cursor == '0') {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      }
    } catch (_) {
      if (current()) {
        try {
          await channel.invokeMethod<void>('unavailable');
        } on PlatformException {
          return;
        } on MissingPluginException {
          return;
        }
      }
    }
  }
}
