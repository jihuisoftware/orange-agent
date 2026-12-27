import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../src/rust/api/host.dart' show BridgeError;
import '../src/rust/api/studio.dart';
import 'sales_table.dart';

enum SalesPhase {
  empty,
  selecting,
  mapping,
  calculating,
  review,
  choosing,
  committing,
  saved,
  unknown,
  revoked,
}

/// A single foreground tool invocation. Only the native picker can grant access
/// to files. The calculation receives a projection and cannot address paths.
class SalesWorkflow extends ChangeNotifier {
  SalesWorkflow({
    required this.handle,
    required this.project,
    required this.head,
    required this.current,
    this.channel = const MethodChannel('orange_agent/platform'),
  });

  final String handle;
  final StudioProject project;
  final SessionHead? head;
  final bool Function() current;
  final MethodChannel channel;
  List<SalesTable> tables = const [];
  SalesPreview? preview;
  Map<String, String>? receipt;
  SalesPhase phase = SalesPhase.empty;
  String? problem;
  String? _source;
  int _epoch = 0;
  bool _disposed = false;
  Timer? _expiry;

  bool get busy => const {
    SalesPhase.selecting,
    SalesPhase.calculating,
    SalesPhase.choosing,
    SalesPhase.committing,
  }.contains(phase);
  bool get finished => const {
    SalesPhase.saved,
    SalesPhase.unknown,
    SalesPhase.revoked,
  }.contains(phase);
  List<SalesTable> get selected => tables.where((t) => t.selected).toList();
  bool _live(int n) =>
      !_disposed && _epoch == n && current() && phase != SalesPhase.revoked;

  void _state(SalesPhase value, [String? issue]) {
    phase = value;
    problem = issue;
    if (!_disposed) notifyListeners();
  }

  Future<void> _discard(String token, {String? folder, String? hash}) async {
    try {
      await channel.invokeMethod<void>(
        folder == null ? 'discardSalesFiles' : 'discardSalesDestination',
        {'source': token, 'token': ?folder, 'report': ?hash},
      );
    } on PlatformException {
      // The native lease may have already expired. It cannot be used again.
    }
  }

  void _release() {
    _expiry?.cancel();
    final token = _source;
    _source = null;
    if (token != null) unawaited(_discard(token));
  }

  void revoke() {
    if (_disposed || phase == SalesPhase.revoked) return;
    ++_epoch;
    _release();
    tables = const [];
    preview = null;
    receipt = null;
    _state(
      SalesPhase.revoked,
      phase == SalesPhase.committing
          ? '保存结果未确认，请核对目标文件夹。不会自动重试。'
          : '本次读取已结束，临时资料已清除。请关闭后重新选择。',
    );
  }

  @override
  void dispose() {
    _disposed = true;
    ++_epoch;
    _release();
    tables = const [];
    preview = null;
    super.dispose();
  }

  String _issue(Object e) {
    if (e is FormatException) return e.message;
    final code = e is PlatformException
        ? e.code
        : e is BridgeError
        ? e.code
        : '';
    return switch (code) {
      'STUDIO_CHANGED' ||
      'STUDIO_LOCKED' ||
      'STALE_HOST_HANDLE' => '来源会话、项目或权限已变化，请重新打开。',
      'SALES_LIMIT' => '超过表格或文件大小限制，请减少行数或文件数量。',
      'SALES_STALE' || 'SALES_UNAVAILABLE' => '来源已变化、权限已失效或目标不可用，请重新选择。',
      'PICKER_BUSY' => '已有文件窗口打开，请先处理该窗口。',
      _ => '无法核对文件内容。请检查是否有重复文件、损坏表格或不支持的格式。',
    };
  }

  Future<void> select() async {
    if (busy || finished || _disposed || !current()) return;
    final n = ++_epoch;
    _release();
    tables = const [];
    preview = null;
    _state(SalesPhase.selecting);
    try {
      final selection = await channel.invokeMapMethod<String, dynamic>(
        'selectSalesFiles',
      );
      if (selection == null) {
        if (_live(n)) _state(SalesPhase.empty);
        return;
      }
      final token = selection['token'] as String;
      if (!_live(n)) {
        await _discard(token);
        return;
      }
      _source = token;
      _expiry = Timer(const Duration(minutes: 15), revoke);
      final data = selection['tables'] as Uint8List;
      final parsed = await Isolate.run(() => SalesTable.parse(data));
      if (!_live(n)) return;
      tables = parsed;
      _state(SalesPhase.mapping);
      await calculate();
    } catch (e) {
      if (!_live(n)) return;
      _release();
      _state(SalesPhase.empty, _issue(e));
    }
  }

  void change(VoidCallback edit) {
    if (busy || finished || !current() || _disposed) return;
    edit();
    ++_epoch;
    preview = null;
    _state(SalesPhase.mapping);
  }

  Future<SalesPreview> _analyze() async {
    final sources = selected;
    if (sources.isEmpty) throw const FormatException('请至少选择一张表。');
    for (final source in sources) {
      if (source.issue != null) {
        throw FormatException('${source.title} 无法读取。请核对文件或明确取消选择该表。');
      }
    }
    final payload = jsonEncode(sources.map((s) => s.project()).toList());
    final result = await analyzeStudioSales(
      handle: handle,
      projectId: project.id,
      projectRevision: project.revision,
      sessionId: head?.id,
      sessionRevision: head?.revision,
      tablesJson: payload,
    );
    if (result.report == null) {
      final i = result.source;
      final name = i == null ? '' : sources[i].title;
      final row = result.row == null ? '' : ' 第 ${result.row} 行';
      throw FormatException(
        '$name$row  ${describeSalesIssue(result.issue)}'.trim(),
      );
    }
    final body = result.report!;
    return SalesPreview(body, sha256.convert(utf8.encode(body)).toString());
  }

  Future<void> calculate() async {
    if (busy || finished || _disposed || !current() || _source == null) return;
    final n = ++_epoch;
    preview = null;
    _state(SalesPhase.calculating);
    try {
      final result = await _analyze();
      if (!_live(n)) return;
      preview = result;
      _state(SalesPhase.review);
    } catch (e) {
      if (!_live(n)) return;
      if (e is BridgeError && e.code.startsWith('STUDIO_')) {
        revoke();
        return;
      }
      _state(SalesPhase.mapping, _issue(e));
    }
  }

  Future<void> save() async {
    final source = _source, approved = preview;
    if (phase != SalesPhase.review ||
        _disposed ||
        !current() ||
        approved == null ||
        source == null) {
      return;
    }
    final n = ++_epoch;
    bool valid() =>
        _live(n) && _source == source && identical(preview, approved);
    bool sent = false;
    String? folder;
    _state(SalesPhase.choosing);
    try {
      final token = await channel.invokeMethod<String>(
        'chooseSalesDestination',
        {
          'source': source,
          'report': approved.digest,
          'content': Uint8List.fromList(utf8.encode(approved.json)),
        },
      );
      if (token == null) {
        if (valid()) _state(SalesPhase.review);
        return;
      }
      folder = token;
      if (!valid()) return;
      // Re-run the pure calculation against the original host revision after
      // the sheet closes. Native code then re-reads the selected file digests.
      final checked = await _analyze();
      if (!valid()) return;
      if (checked.digest != approved.digest || checked.json != approved.json) {
        revoke();
        return;
      }
      _state(SalesPhase.committing);
      if (!valid()) return;
      sent = true;
      final saved = await channel.invokeMapMethod<String, String>(
        'saveSalesBundle',
        {'source': source, 'report': approved.digest, 'token': token},
      );
      if (!valid()) return;
      if (saved == null ||
          saved['report'] != approved.digest ||
          saved['directory'] != approved.directory ||
          ![
            'xlsx',
            'docx',
          ].every((k) => RegExp(r'^[0-9a-f]{64}$').hasMatch(saved[k] ?? ''))) {
        throw const FormatException('无法核实保存回执。');
      }
      receipt = Map.unmodifiable(saved);
      _release();
      _state(SalesPhase.saved);
    } catch (e) {
      if (!valid()) return;
      if (sent) {
        _release();
        _state(SalesPhase.unknown, '保存结果未确认。请检查 ${approved.directory}，不会自动重试。');
      } else if (e is BridgeError ||
          e is PlatformException && e.code == 'SALES_STALE') {
        revoke();
      } else {
        _state(SalesPhase.review, _issue(e));
      }
    } finally {
      if (!sent && folder != null) {
        await _discard(source, folder: folder, hash: approved.digest);
      }
    }
  }
}
