import '../lib/label.dart';
import '../lib/size.dart';

void main() {
  assert(normalizeLabel('  OrAnGe  ') == 'orange');
  assert(normalizeLabel('  A   B  ') == 'a   b');
  assert(labelSize('  Mango  ') == 5);
  assert(labelSize('  ') == 0);
}
