import 'src/rust/api/extensions.dart';
import 'src/rust/api/host.dart';

/// Local comparison of pinned descriptors. Server hints never grant access.
List<String> extensionWarnings(ExtensionTool? from, ExtensionTool to) {
  if (from != null &&
      (from.name != to.name ||
          from.server != to.server ||
          from.port != to.port)) {
    throw const FormatException('不同来源的工具不能替换。');
  }
  if (from?.pin == to.pin) return const [];
  return [
    if (from?.version == to.version) '版本号相同，工具定义已改变',
    if (from != null && older(to.version, from.version)) '目标版本较旧，可能恢复旧行为',
    if (!to.readOnlyHint) '服务可能写入数据或发起外部操作',
    if (to.assetType != null && from?.assetType != to.assetType)
      '新增或更改文件输入类型 · ${to.assetType}',
    if (from != null && from.protocol != to.protocol) '通信协议变化',
    if (from != null && from.inputSchema != to.inputSchema) '可接收的参数发生变化',
    if (from != null && from.outputSchema != to.outputSchema) '返回内容的结构发生变化',
  ];
}

bool older(String candidate, String current) {
  final plain = RegExp(r'^\d+\.\d+\.\d+$');
  if (!plain.hasMatch(candidate) || !plain.hasMatch(current)) return false;
  final a = candidate.split('.'), b = current.split('.');
  for (var i = 0; i < 3; i++) {
    final cmp = BigInt.parse(a[i]).compareTo(BigInt.parse(b[i]));
    if (cmp != 0) return cmp < 0;
  }
  return false;
}

List<String> skillChanges(LocalSkillChoice? from, LocalPackageReview next) {
  if (from != null && from.skillId != next.skillId) {
    throw const FormatException('模板标识已变化。');
  }
  final old = from?.tools.toSet() ?? <String>{}, proposed = next.tools.toSet();
  final added = proposed.difference(old), removed = old.difference(proposed);
  return [
    if (from != null && older(next.version, from.version)) '候选版本较旧',
    if (from != null && from.instruction != next.instruction) '模板指令已修改',
    if (from != null && from.scenario != next.scenario)
      '场景变更 · ${from.scenario} → ${next.scenario}',
    if (added.isNotEmpty) '新增工具申请 · ${added.join("、")}',
    if (removed.isNotEmpty) '移除工具申请 · ${removed.join("、")}',
  ];
}
