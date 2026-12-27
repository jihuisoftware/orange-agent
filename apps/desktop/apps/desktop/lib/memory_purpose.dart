// Values are an explicit choice for one project binding. No free-form
// preference content is retained in the project metadata.
const memoryPurposes = {
  'reference': '参考资料',
  'experience': '经验',
  'language': '偏好 · 语言',
  'style': '偏好 · 语气与详略',
  'format': '偏好 · 输出格式',
  'units': '偏好 · 计量单位',
  'coding': '偏好 · 编程规范',
};

bool isPreference(String? value) =>
    value != null &&
    memoryPurposes.containsKey(value) &&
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
