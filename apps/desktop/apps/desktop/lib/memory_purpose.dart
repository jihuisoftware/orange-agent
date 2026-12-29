import 'dart:convert';

// Values are an explicit choice for one project binding. No free-form
// preference content is retained in the project metadata.
const memoryPurposes = {
  'reference': '参考资料',
  'constraint': '长期约束',
  'decision': '已确认决定',
  'todo': '待办事项',
  'experience': '经验',
  'language': '偏好 · 语言',
  'style': '偏好 · 语气与详略',
  'format': '偏好 · 输出格式',
  'units': '偏好 · 计量单位',
  'coding': '偏好 · 编程规范',
};

bool isFact(String? label) =>
    const {'constraint', 'decision', 'todo'}.contains(label);

/// The subject is only used with the current, authorized excerpt. Never
/// persist this key in preferences or search history.
String? memoryBucket(String? label, String text) {
  if (!isFact(label)) return label;
  final separator = text.indexOf(RegExp('[:：=]'));
  if (separator < 1 ||
      utf8.encode(text).length > 200 ||
      text.substring(separator + 1).trim().isEmpty ||
      RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(text)) {
    return null;
  }
  final subject = text
      .substring(0, separator)
      .trim()
      .replaceAllMapped(RegExp('[A-Z]'), (m) => m[0]!.toLowerCase());
  if (subject.isEmpty || utf8.encode(subject).length > 48) return null;
  return '$label#$subject';
}

bool isPreference(String? value) =>
    value != null &&
    memoryPurposes.containsKey(value.split('#').first) &&
    value != 'reference' &&
    value != 'experience';

String memoryLabel(String? purpose) =>
    memoryPurposes[purpose ?? 'reference'] ?? '未知用途';

/// An explicit choice replaces a prior value for the same preference.
/// Notes and experience remain independently selectable.
bool chooseMemorySource<T>(Set<T> selected, T next, String? Function(T) kind) {
  final value = kind(next);
  final prior = selected.length;
  if (isPreference(value)) {
    selected.removeWhere((item) => item != next && kind(item) == value);
  }
  final replaced = prior > selected.length;
  selected.add(next);
  return replaced;
}
