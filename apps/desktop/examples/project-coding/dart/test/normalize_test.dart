import '../lib/label.dart';

void main() {
  assert(normalizeLabel('  ALPHA-9 ') == 'alpha-9');
  assert(normalizeLabel(' MiX Case ') == 'mix case');
  assert(normalizeLabel('服务 A ') == '服务 a');
}
