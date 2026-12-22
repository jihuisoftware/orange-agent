import 'src/rust/api/host.dart' as api;

typedef UsageCursor = ({String after, String through});
typedef InvocationPage = ({
  List<String> ids,
  UsageCursor? next,
  int historical,
});
typedef InvocationUsage = ({
  String id,
  String purpose,
  String root,
  String attempt,
  String segment,
  String? factId,
  String basis,
  String? input,
  String? output,
});

abstract interface class InvocationUsageCommands {
  Future<String> locateThread(api.HostWorkspaceRef scope, String run);
  Future<InvocationPage> invocationPage(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    UsageCursor? cursor,
  );
  Future<InvocationUsage> invocationUsage(
    api.HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  );
}

const purposeLabels = {
  'primary': '主调用',
  'continuation': '续段',
  'summary': '摘要',
  'memory': '记忆',
  'title': '标题',
  'embedding': '嵌入',
  'image': '图像',
  'transcription': '转写',
};
final _id = RegExp(r'^[a-zA-Z0-9_.:-]{1,128}$');
final _decimal = RegExp(r'^(0|[1-9][0-9]{0,19})$');
bool _number(dynamic value) =>
    value is String &&
    _decimal.hasMatch(value) &&
    BigInt.parse(value) <= ((BigInt.one << 64) - BigInt.one);
bool _scope(dynamic v, String thread, String run) =>
    v is Map && v['thread_id'] == thread && v['run_id'] == run;

InvocationPage decodeInvocationPage(
  dynamic page,
  String thread,
  String run,
  UsageCursor? previous,
) {
  if (page is! Map ||
      !_scope(page['target'], thread, run) ||
      page['events'] is! List ||
      (page['events'] as List).length > 24) {
    throw const FormatException('调用事件页无效');
  }
  final ids = <String>{};
  var historical = 0;
  var last = BigInt.parse(previous?.after ?? '0');
  for (final event in page['events']) {
    if (event is! Map ||
        !_number(event['seq']) ||
        BigInt.parse(event['seq']) <= last ||
        (previous != null &&
            BigInt.parse(event['seq']) > BigInt.parse(previous.through)) ||
        event['event_name'] is! String) {
      throw const FormatException('调用事件顺序无效');
    }
    last = BigInt.parse(event['seq']);
    if (event['event_name'] != 'model.dispatched') continue;
    final id = event['invocation_id'];
    if (id == null) {
      historical++;
      continue;
    }
    if (id is! String || !_id.hasMatch(id) || !ids.add(id)) {
      throw const FormatException('调用编号无效');
    }
  }
  final n = page['next_page'];
  UsageCursor? next;
  if (n != null) {
    if (n is! Map ||
        !_scope(n['target'], thread, run) ||
        !_number(n['after']) ||
        !_number(n['through']) ||
        n['after'] != last.toString() ||
        last <= BigInt.parse(previous?.after ?? '0') ||
        BigInt.parse(n['through']) <= last ||
        (previous != null && previous.through != n['through'])) {
      throw const FormatException('调用事件游标无效');
    }
    next = (after: n['after'] as String, through: n['through'] as String);
  }
  return (ids: ids.toList(), next: next, historical: historical);
}

InvocationUsage decodeInvocationUsage(
  dynamic reply,
  String thread,
  String run,
  String id,
) {
  final r = reply is Map ? reply['receipt'] : null;
  if (reply is! Map ||
      !_scope(reply['target'], thread, run) ||
      r is! Map ||
      r['owner'] != 'desktop-local-profile-v1' ||
      r['run_id'] != run ||
      r['invocation_id'] != id ||
      r['root_run'] is! String ||
      !_id.hasMatch(r['root_run']) ||
      !{
        'intended',
        'dispatched',
        'committed',
        'failed',
        'unknown',
      }.contains(r['state']) ||
      !purposeLabels.containsKey(r['purpose']) ||
      !_number(r['attempt']) ||
      !_number(r['segment']) ||
      r['price_version'] != null ||
      !{'private_local', 'unpriced_by_runtime'}.contains(r['billing_basis'])) {
    throw const FormatException('调用计量归属无效');
  }
  final u = r['usage'];
  if (u != null &&
      (u is! Map ||
          r['state'] != 'committed' ||
          u['sequence'] != '0' ||
          u['aggregation'] != 'final_cumulative' ||
          u['fact_id'] is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(u['fact_id']) ||
          !_number(u['input_tokens']) ||
          !_number(u['output_tokens']))) {
    throw const FormatException('用量事实无效');
  }
  return (
    id: id,
    purpose: r['purpose'] as String,
    root: r['root_run'] as String,
    attempt: r['attempt'] as String,
    segment: r['segment'] as String,
    factId: u?['fact_id'] as String?,
    basis: r['billing_basis'] as String,
    input: u?['input_tokens'] as String?,
    output: u?['output_tokens'] as String?,
  );
}
