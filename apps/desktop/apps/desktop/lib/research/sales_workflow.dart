import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../src/rust/api/host.dart' show BridgeError;
import '../src/rust/api/studio.dart';
import '../studio_tools.dart' show toolScope;
import 'sales_brief.dart';
import 'reader.dart';
import 'sales_audit.dart';
import 'sales_table.dart';

class _AmountIssue implements Exception {
  const _AmountIssue(this.source, this.message);
  final int source;
  final String message;
}

class SalesCorrection {
  const SalesCorrection(this.table, this.net, this.proof);
  final SalesTable table;
  final String net, proof;
}

enum SalesPhase {
  empty,
  selecting,
  checking,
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
    this.reportOnly,
    this.assistantAttempt,
    this.historyOnly = false,
    this.brief = const SalesBrief(),
    this.channel = const MethodChannel('orange_agent/platform'),
  });

  final String handle;
  final StudioProject project;
  final SessionHead? head;
  final bool Function() current;
  final MethodChannel channel;
  final String? reportOnly, assistantAttempt;
  final bool historyOnly;
  bool get readOnly => historyOnly || reportOnly != null;
  SalesBrief brief;
  SalesReadback? readback;
  List<SalesTable> tables = const [];
  SalesPreview? preview;
  SalesCorrection? correction;
  Map<String, String>? receipt;
  List<SalesDelivery> history = const [];
  StudioToolScope get scope => toolScope(project, head);
  int get remainingNotes => (brief.requiredNotes - _notes.length).clamp(0, 2);
  bool get alreadyRecorded =>
      history.any((e) => e.output.report == preview?.digest);

  Future<void> open() async {
    if (_disposed || busy || finished || !current()) return;
    final n = ++_epoch;
    _state(SalesPhase.checking);
    try {
      final stored = await studioSalesDeliveries(handle: handle, scope: scope);
      if (!_live(n)) return;
      history = filter(stored);
      if (reportOnly != null && history.length != 1) {
        revoke();
        return;
      }
      if (historyOnly && history.isEmpty) {
        _state(SalesPhase.empty, '当前会话暂无可核对的报告。');
        return;
      }
      _state(SalesPhase.empty);
    } catch (_) {
      if (_live(n)) revoke();
    }
  }

  List<SalesDelivery> filter(List<SalesDelivery> rows) => reportOnly == null
      ? rows
      : rows.where((r) => r.output.report == reportOnly).toList();

  SalesPhase phase = SalesPhase.empty;
  String? problem;
  String? verification;
  String? _source;
  int _epoch = 0;
  bool _disposed = false;
  Timer? _expiry;

  bool get busy => const {
    SalesPhase.selecting,
    SalesPhase.checking,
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
    if (value != SalesPhase.mapping || issue == null) correction = null;
    problem = issue;
    if (value == SalesPhase.checking ||
        value == SalesPhase.revoked ||
        value == SalesPhase.selecting) {
      verification = null;
      readback = null;
    }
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

  ReadingPage? candidate;
  final _notes = <Map<String, Object>>[];
  Iterable<String> get cited =>
      _notes.map((n) => '${n["name"]} · 第 ${n["paragraph"]} 段');
  Future<void> chooseNote() async {
    if (readOnly ||
        finished ||
        busy ||
        tables.isEmpty ||
        _notes.length >= 2 ||
        !current() ||
        _disposed ||
        _source == null) {
      return;
    }
    final n = ++_epoch;
    final previous = phase;
    _state(SalesPhase.selecting);
    try {
      await validateStudioToolScope(handle: handle, scope: scope);
      if (!_live(n)) return;
      final data = await channel.invokeMapMethod<String, dynamic>(
        'selectResearchDocument',
        ['pdf', 'docx', 'md', 'txt'],
      );
      if (!_live(n)) return;
      if (data == null) {
        _state(previous);
        return;
      }
      final doc = ReadingPage.snapshot(
        name: data['name'] as String,
        text: data['text'] as String,
        digest: data['sha256'] as String,
      );
      if (_notes.any((v) => v['digest'] == doc.digest) ||
          tables.any((t) => t.meta['digest'] == doc.digest)) {
        throw const FormatException('这份资料已经选过。');
      }
      await validateStudioToolScope(handle: handle, scope: scope);
      if (!_live(n)) return;
      candidate = doc;
      _state(previous);
    } catch (e) {
      if (!_live(n)) return;
      if (e is BridgeError) {
        revoke();
        return;
      }
      _state(previous, _issue(e));
    }
  }

  void dismissNote() {
    if (busy || finished || _disposed) return;
    candidate = null;
    _state(phase);
  }

  Future<void> cite(ReadingPage doc, int index) async {
    if (!identical(candidate, doc) ||
        busy ||
        finished ||
        !current() ||
        _disposed ||
        _notes.length >= 2) {
      return;
    }
    final quote = doc.blocks[index];
    if (utf8.encode(quote).length > 384) {
      _state(phase, '请选择较短的资料段落。');
      return;
    }
    change(() {
      _notes.add({
        'name': doc.name,
        'digest': doc.digest,
        'paragraph': index + 1,
        'quote': quote,
      });
      candidate = null;
    });
    await calculate();
  }

  Future<void> removeNote(int index) async {
    if (busy || finished || !current() || _disposed || readOnly) return;
    change(() => _notes.removeAt(index));
    await calculate();
  }

  void _release() {
    candidate = null;
    _notes.clear();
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
    history = const [];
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
    if (e is _AmountIssue) return e.message;
    final code = e is PlatformException
        ? e.code
        : e is BridgeError
        ? e.code
        : '';
    return switch (code) {
      'STUDIO_CHANGED' ||
      'STUDIO_LOCKED' ||
      'STALE_HOST_HANDLE' => '来源会话、项目或权限已变化，请重新打开。',
      'SALES_MARKET' => '资料名称或选段过长、重复或含无效字符。请更换资料。',
      'SALES_MARKET_MISSING' => '原报告含市场资料，请重新选择相同数量的资料段落。',
      'SALES_AMBIGUOUS' => '存在同名表，无法确认对应关系。请改用新任务。',
      'SALES_BASE_MISSING' => '请选择原报告的全部文件和新增表。替换的表需保留原文件名和工作表名。',
      'SALES_UNCHANGED' => '资料未变化，可直接查看原报告。',
      'SALES_LIMIT' => '超过表格或文件大小限制，请减少行数或文件数量。',
      'SALES_STALE' || 'SALES_UNAVAILABLE' => '来源已变化、权限已失效或目标不可用，请重新选择。',
      'PICKER_BUSY' => '已有文件窗口打开，请先处理该窗口。',
      'SALES_DESTINATION_EXISTS' => '目标已存在或不可写。请另选位置，原文件不会被覆盖。',
      _ => '无法核对文件内容。请检查是否有重复文件、损坏表格或不支持的格式。',
    };
  }

  Future<void> select() async {
    if (readOnly) return;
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
      if (brief.group case final group?) {
        for (final table in tables) {
          final index = group.match(table.headers);
          if (index == null) {
            table.columns.remove(SalesColumn.group);
          } else {
            table.columns[SalesColumn.group] = index;
          }
        }
      }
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

  void reviseBrief(SalesBrief next) {
    if (readOnly || busy || finished || _disposed || !current()) return;
    if (tables.isNotEmpty || _source != null) return;
    brief = next;
    _state(SalesPhase.empty);
  }

  void backToBrief() {
    if (readOnly || busy || finished || _disposed || !current()) return;
    ++_epoch;
    _release();
    preview = null;
    tables = const [];
    readback = null;
    verification = null;
    _state(SalesPhase.empty);
  }

  Future<SalesPreview> _analyze({
    SalesOutput? reserve,
    List<SalesTable>? trial,
  }) async {
    final sources = trial ?? selected;
    if (sources.isEmpty) throw const FormatException('请至少选择一张表。');
    for (final source in sources) {
      if (source.issue != null) {
        throw FormatException('${source.title} 无法读取。请核对文件或明确取消选择该表。');
      }
      if (brief.monthly && source.columns[SalesColumn.date] == null) {
        throw FormatException('${source.title} 需要日期列才能计算月度趋势，请指定日期列或调整需求。');
      }
    }
    final data = sources.map((s) => s.project()).toList();
    final payload = jsonEncode(
      _notes.isEmpty && !brief.wordOnly
          ? data
          : {'tables': data, 'market': _notes, 'word_only': brief.wordOnly},
    );
    final result = assistantAttempt != null
        ? await analyzeAssistantSales(
            handle: handle,
            scope: scope,
            reserve: reserve,
            attempt: assistantAttempt!,
            tablesJson: payload,
          )
        : await analyzeStudioSales(
            handle: handle,
            scope: scope,
            reserve: reserve,
            tablesJson: payload,
          );
    if (result.report == null) {
      final i = result.source;
      final name = i == null ? '' : sources[i].title;
      final row = result.row == null ? '' : ' 第 ${result.row} 行';
      final detail = '$name$row  ${describeSalesIssue(result.issue)}'.trim();
      if (result.issue == 'amount' &&
          i != null &&
          reserve == null &&
          trial == null) {
        throw _AmountIssue(i, detail);
      }
      throw FormatException(detail);
    }
    final body = result.report!;
    if ((jsonDecode(body)['word_only'] == true) != brief.wordOnly) {
      throw const FormatException('报告格式已变化，请重新核对。');
    }
    return SalesPreview(
      body,
      sha256.convert(utf8.encode(body)).toString(),
      reusedSources: result.reusedSources,
    );
  }

  Future<void> adoptCorrection(SalesCorrection candidate) async {
    if (!identical(correction, candidate) ||
        busy ||
        finished ||
        !current() ||
        !selected.contains(candidate.table)) {
      return;
    }
    change(() => candidate.table.multiplied = true);
    await calculate(expected: candidate.proof);
  }

  Future<void> calculate({String? expected}) async {
    if (readOnly) return;
    if (busy || finished || _disposed || !current() || _source == null) return;
    final n = ++_epoch;
    preview = null;
    _state(SalesPhase.calculating);
    try {
      final result = await _analyze();
      if (!_live(n)) return;
      SalesAudit.verify(result, selected);
      if (expected != null && expected != result.digest) {
        throw const FormatException('核对时数据已变化，请重新选择资料。');
      }
      preview = result;
      _state(SalesPhase.review);
    } catch (e) {
      if (!_live(n)) return;
      if (e is BridgeError && e.code.startsWith('STUDIO_')) {
        revoke();
        return;
      }
      if (e is _AmountIssue && expected == null) {
        final copy = selected;
        final original = copy[e.source];
        final alternate = original.alternative();
        if (alternate != null) {
          try {
            copy[e.source] = alternate;
            final result = await _analyze(trial: copy);
            if (!_live(n)) return;
            SalesAudit.verify(result, copy);
            correction = SalesCorrection(
              original,
              result.totals['net'] as String,
              result.digest,
            );
          } on FormatException {
            // Neither mapping verified. Keep the original issue visible.
          } catch (problem) {
            if (!_live(n)) return;
            if (problem is BridgeError && problem.code.startsWith('STUDIO_')) {
              revoke();
              return;
            }
            _state(SalesPhase.mapping, _issue(problem));
            return;
          }
        }
      }
      if (_live(n)) _state(SalesPhase.mapping, _issue(e));
    }
  }

  SalesOutput _proof(Map<String, String> result, String report) {
    if (result['report'] != report ||
        result['directory'] != 'Orange-Sales-${report.substring(0, 12)}' ||
        !['xlsx', 'docx'].every(
          (key) => RegExp(r'^[0-9a-f]{64}$').hasMatch(result[key] ?? ''),
        )) {
      throw const FormatException('保存回执与报告不匹配。');
    }
    return SalesOutput(
      report: report,
      xlsx: result['xlsx']!,
      docx: result['docx']!,
    );
  }

  Future<void> _confirm(SalesOutput expected, Map<String, String> data) async {
    final observed = _proof(data, expected.report);
    if (observed != expected) throw const FormatException('文件内容已变化，未确认本次交付。');
    await confirmSalesDelivery(handle: handle, scope: scope, output: observed);
  }

  Future<void> verify(SalesDelivery item) async {
    if (reportOnly != null && item.output.report != reportOnly) return;
    if (_disposed ||
        busy ||
        !current() ||
        !history.contains(item) ||
        phase == SalesPhase.revoked) {
      return;
    }
    final n = ++_epoch;
    final previous = phase;
    _state(SalesPhase.checking);
    try {
      final data = await channel.invokeMapMethod<String, String>(
        'verifySalesBundle',
        {
          'report': item.output.report,
          'xlsx': item.output.xlsx,
          'docx': item.output.docx,
        },
      );
      if (!_live(n)) return;
      if (data == null) {
        _state(previous);
        return;
      }
      final summary = SalesReadback.parse(item.output.report, data['summary']);
      SalesAudit.verifyReadback(summary);
      await _confirm(item.output, data);
      final records = await studioSalesDeliveries(handle: handle, scope: scope);
      if (!_live(n)) return;
      history = filter(records);
      if (!history.any((row) => row.output == item.output && row.confirmed)) {
        revoke();
        return;
      }
      if (item.output.report == preview?.digest) {
        receipt = Map.unmodifiable(data);
        _release();
        _state(SalesPhase.saved);
      } else {
        readback = summary;
        verification = data['format'] == 'word'
            ? '已核对 Word 和内嵌工作簿。'
            : '已核对原目录里的 Excel 和 Word 文件，未重新生成。';
        _state(previous);
      }
    } catch (e) {
      if (!_live(n)) return;
      if (e is BridgeError) {
        revoke();
        return;
      }
      _state(previous, '未找到与记录完全匹配的报告。未改动现有文件。');
    }
  }

  Future<void> save() async {
    if (readOnly ||
        brief.previewOnly ||
        candidate != null ||
        remainingNotes > 0) {
      return;
    }
    final source = _source, approved = preview;
    if (phase != SalesPhase.review ||
        _disposed ||
        !current() ||
        approved == null ||
        source == null ||
        alreadyRecorded) {
      return;
    }
    final n = ++_epoch;
    bool live() =>
        _live(n) && _source == source && identical(preview, approved);
    bool sent = false, reserved = false;
    String? folder;
    _state(SalesPhase.choosing);
    try {
      SalesAudit.verify(approved, selected);
      final chosen = await channel.invokeMapMethod<String, String>(
        'chooseSalesDestination',
        {
          'source': source,
          'report': approved.digest,
          'content': Uint8List.fromList(utf8.encode(approved.json)),
        },
      );
      if (chosen == null) {
        if (live()) _state(SalesPhase.review);
        return;
      }
      folder = chosen['token'];
      if (!live()) return;
      if (folder == null || folder.isEmpty) {
        throw const FormatException('未获得保存许可。');
      }
      final expected = _proof(chosen, approved.digest);
      SalesAudit.verify(approved, selected);
      // One transaction pins both expected hashes to this foreground report.
      // The first file operation cannot happen before that commit.
      final checked = await _analyze(reserve: expected);
      if (!live()) return;
      reserved = true;
      if (checked.json != approved.json || checked.digest != approved.digest) {
        revoke();
        return;
      }
      _state(SalesPhase.committing);
      if (!live()) return;
      sent = true;
      final result = await channel.invokeMapMethod<String, String>(
        'saveSalesBundle',
        {'source': source, 'report': approved.digest, 'token': folder},
      );
      if (!live()) return;
      if (result == null) throw const FormatException('未收到保存回执。');
      await _confirm(expected, result);
      if (!live()) return;
      receipt = Map.unmodifiable(result);
      _release();
      _state(SalesPhase.saved);
    } catch (e) {
      if (!live()) return;
      if (reserved || e is BridgeError && e.code == 'SALES_EXISTS') {
        try {
          final records = await studioSalesDeliveries(
            handle: handle,
            scope: scope,
          );
          if (!live()) return;
          history = records;
          _release();
          _state(
            SalesPhase.unknown,
            reserved ? '保存结果未确认，请核对原文件。不会自动重试。' : '该报告已有保存记录，请核对原文件。',
          );
        } catch (_) {
          if (live()) revoke();
        }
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
